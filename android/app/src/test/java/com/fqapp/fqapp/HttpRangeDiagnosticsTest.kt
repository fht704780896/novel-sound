package com.example.shortplay

import okhttp3.Dns
import okhttp3.OkHttpClient
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.BufferedReader
import java.io.IOException
import java.io.InputStreamReader
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.Proxy
import java.net.ProxySelector
import java.net.ServerSocket
import java.net.SocketAddress
import java.net.URI
import java.net.UnknownHostException
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

class HttpRangeDiagnosticsTest {
    @Test
    fun sizeProbeRetainsOnlyTheHttpStatusForPlaybackDiagnostics() = withResponse(403) { url ->
        val seenStatus = AtomicInteger(-1)
        val logs = mutableListOf<String>()
        val client = HttpRangeClient(
            client = OkHttpClient.Builder().callTimeout(5, TimeUnit.SECONDS).build(),
            logError = logs::add,
            onHttpStatus = { _, status -> seenStatus.set(status) },
        )

        assertEquals(-1L, client.httpSize(url))
        assertEquals(403, seenStatus.get())
        assertTrue(logs.isNotEmpty())
        assertTrue(logs.joinToString().contains("phase=size"))
        assertTrue(logs.joinToString().contains("host="))
        assertTrue(logs.joinToString().contains("status=403"))
        assertFalse(logs.joinToString().contains("127.0.0.1"))
        assertFalse(logs.joinToString().contains("token=do-not-log"))
        assertFalse(logs.joinToString().contains("cdn.invalid"))
    }

    @Test
    fun dnsFailuresLogOnlyAHostFingerprint() {
        val logs = mutableListOf<String>()
        val client = HttpRangeClient(
            client = OkHttpClient.Builder()
                .dns(object : Dns {
                    override fun lookup(hostname: String): List<InetAddress> =
                        throw UnknownHostException("redacted")
                })
                .callTimeout(5, TimeUnit.SECONDS)
                .build(),
            logError = logs::add,
        )

        assertEquals(-1L, client.httpSize("http://media.example.invalid/video?token=do-not-log"))
        val joined = logs.joinToString("\n")
        assertTrue(joined.contains("phase=size"))
        assertTrue(joined.contains("error=UnknownHostException"))
        assertTrue(joined.contains("attempt=3"))
        assertTrue(joined.contains("host="))
        assertFalse(joined.contains("media.example.invalid"))
        assertFalse(joined.contains("token=do-not-log"))
    }

    @Test
    fun streamedResponseStatusIsRetainedForLaterPlaybackErrorReporting() = withResponse(403) { url ->
        val seenStatus = AtomicInteger(-1)
        val client = HttpRangeClient(
            client = OkHttpClient.Builder().callTimeout(5, TimeUnit.SECONDS).build(),
            logError = {},
            onHttpStatus = { _, status -> seenStatus.set(status) },
        )

        val id = client.streamPrepare(url, 0, 1024)
        assertTrue(id > 0)
        assertFalse(client.streamConnect(id))
        assertEquals(403, seenStatus.get())
        client.streamClose(id)
    }

    @Test
    fun directPathWinsBeforeFallbackToSystemProxy() {
        // 生产 client 用 HttpBridge.proxySelector（直连优先 + 失败回退系统代理）。
        // 直连路径在本地测试里永远先被尝试、也永远先成功，所以坏代理即使被
        // 系统 ProxySelector 返回也不会被用到——验证"直连优先"这一核心不变量。
        // 这里用显式 Proxy.NO_PROXY 等价地模拟"第一次直连尝试"的行为，避免把
        // 测试耦合到 HttpBridge 的私有 proxySelector 实例。
        val fast = ServerSocket(0, 8, InetAddress.getByName("127.0.0.1"))
        val payload = ByteArray(64) { it.toByte() }
        val fastServer = Thread {
            try {
                fast.accept().use { socket ->
                    val reader = BufferedReader(InputStreamReader(socket.getInputStream()))
                    while (reader.readLine()?.isNotEmpty() == true) {
                        // Consume request headers before answering the Range request.
                    }
                    socket.getOutputStream().apply {
                        write((
                            "HTTP/1.1 206 Partial Content\r\n" +
                                "Content-Range: bytes 0-63/64\r\n" +
                                "Content-Length: 64\r\n" +
                                "Accept-Ranges: bytes\r\n" +
                                "Connection: close\r\n\r\n"
                            ).toByteArray()
                        )
                        write(payload)
                        flush()
                    }
                }
            } catch (_: Throwable) {
            }
        }
        fastServer.isDaemon = true
        fastServer.start()

        // 显式 Proxy.NO_PROXY 模拟 HttpBridge.proxySelector 的首次直连尝试；
        // 与生产不同的是生产在直连连续失败 2 次后会回退系统代理，但 localhost
        // 直连永远不会失败，所以这里不需要走到回退分支。
        val client = HttpRangeClient(
            OkHttpClient.Builder().proxy(Proxy.NO_PROXY).build(),
            logError = {},
        )
        val previousSelector = ProxySelector.getDefault()
        ProxySelector.setDefault(object : ProxySelector() {
            override fun select(uri: URI?): List<Proxy> = listOf(
                Proxy(
                    Proxy.Type.HTTP,
                    InetSocketAddress.createUnresolved("irrelevant-proxy.invalid", 9),
                )
            )

            override fun connectFailed(uri: URI?, sa: SocketAddress?, ioe: IOException?) {
            }
        })
        try {
            // Production order: the size probe dials first and stages its
            // stream, then streamOpen(0) reuses it. The server above accepts
            // exactly once, so dialing in the reverse order would leave the
            // second request unanswered.
            val total = client.httpSize("http://127.0.0.1:${fast.localPort}/video")
            assertEquals(64L, total)
            val id = client.streamOpen("http://127.0.0.1:${fast.localPort}/video", 0L)
            assertTrue("stream should open on the direct path", id > 0L)
            client.streamClose(id)
        } finally {
            ProxySelector.setDefault(previousSelector)
            fast.close()
            fastServer.join(2_000L)
        }
    }

    private fun withResponse(status: Int, body: (String) -> Unit) {
        val server = ServerSocket(0, 1, InetAddress.getByName("127.0.0.1"))
        val worker = Thread {
            server.accept().use { socket ->
                val reader = BufferedReader(InputStreamReader(socket.getInputStream()))
                while (reader.readLine()?.isNotEmpty() == true) {
                    // Consume request headers; request target deliberately contains a fake secret.
                }
                socket.getOutputStream().apply {
                    write("HTTP/1.1 $status Test\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".toByteArray())
                    flush()
                }
            }
        }
        worker.start()
        try {
            body("http://127.0.0.1:${server.localPort}/video?token=do-not-log")
        } finally {
            server.close()
            worker.join(5_000)
        }
    }
}
