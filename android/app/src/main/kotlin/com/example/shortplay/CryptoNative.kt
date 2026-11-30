// NB: package must stay com.example.shortplay — libshortplay_crypto.so exports
// JNI symbols bound to that package name (Java_com_example_shortplay_...).
package com.example.shortplay

import android.content.Context
import android.net.ConnectivityManager
import android.os.Build
import android.os.Environment
import android.util.Log
import androidx.annotation.Keep
import java.io.EOFException
import java.io.File
import java.io.IOException
import java.io.InputStream
import java.net.ConnectException
import java.net.Proxy
import java.net.ProxySelector
import java.net.SocketAddress
import java.net.SocketTimeoutException
import java.net.URI
import java.net.UnknownHostException
import java.nio.file.NoSuchFileException
import java.security.MessageDigest
import java.util.Collections
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledExecutorService
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicReference
import javax.net.ssl.SSLHandshakeException
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull

/**
 * Bridge to the shortplay C crypto core (libshortplay_crypto.so).
 *
 * The C core decrypts CENC-encrypted MP4 on the fly; all network I/O funnels
 * back through [HttpBridge.httpSize] / [HttpBridge.streamPrepare]. ExoPlayer
 * reads decrypted plaintext through the nativePlayerStream* ABI.
 */
@Keep
object CryptoNative {
    @Volatile private var initialized = false

    init {
        System.loadLibrary("shortplay_crypto")
    }

    /** Cache the HttpBridge class on the native side. Idempotent. */
    @Synchronized
    fun ensureInit() {
        if (initialized) return
        if (!nativeInit(HttpBridge::class.java)) {
            throw IOException("Failed to initialize the native crypto bridge")
        }
        initialized = true
    }

    fun prewarm(cdnUrl: String, keyHex: String): Int {
        ensureInit()
        return nativePrewarm(cdnUrl, keyHex)
    }

    fun prewarmHeaderOnly(cdnUrl: String, keyHex: String): Int {
        ensureInit()
        return nativePrewarmHeaderOnly(cdnUrl, keyHex)
    }

    private external fun nativeInit(bridge: Class<*>): Boolean
    private external fun nativePrewarm(cdnUrl: String, keyHex: String): Int
    private external fun nativePrewarmHeaderOnly(cdnUrl: String, keyHex: String): Int

    // ExoPlayer DataSource stream methods
    @JvmStatic external fun nativePlayerStreamOpen(url: String, keyHex: String): Long

    @JvmStatic external fun nativePlayerStreamRead(handle: Long, buf: ByteArray, len: Int): Int

    @JvmStatic external fun nativePlayerStreamSeek(handle: Long, offset: Long): Long

    @JvmStatic external fun nativePlayerStreamSize(handle: Long): Long

    @JvmStatic external fun nativePlayerStreamClose(handle: Long)
}

/** Route chosen for one range request. */
private enum class NetRoute { DIRECT, PROXY }

/**
 * Stable "real" UA used by Rust when it fetches video bytes (`UA_WINDOWS_BROWSER`
 * in rust/src/endpoints/base.rs, used by video.rs's streaming download). The
 * Kotlin range client must not look like the bare "fqapp" identity or send no
 * UA at all: a number of CDNs reject those. Callers can override it through
 * [HttpRangeClient]'s header provider.
 */
private const val RANGE_USER_AGENT =
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36"

private fun defaultRangeHeaders(): Map<String, String> =
    mapOf("User-Agent" to RANGE_USER_AGENT)

/**
 * Per-network route memory shared by the bridge's ProxySelector and the range
 * client's header-phase racing. Keyed by active Network handle + host: a route
 * that works on WiFi says nothing about the route that works on cellular.
 *
 * Nothing here is ever written to a log — host names are in-memory keys only,
 * and the diagnostics keep using host fingerprints.
 */
private object HttpRouteMemory {
    private const val ROUTE_TTL_MS = 10L * 60_000L

    private val proxyFailedAt = ConcurrentHashMap<String, Long>()
    private val lastRouteByHost = ConcurrentHashMap<String, Boolean>()
    private data class Success(val route: NetRoute, val atMs: Long)
    private val successByKey = ConcurrentHashMap<String, Success>()

    /** Provided by HttpBridge.configure; 0 on JVM tests / before attach. */
    @Volatile
    var networkIdProvider: () -> Long = { 0L }

    private fun nowMs(): Long = System.nanoTime() / 1_000_000L
    private fun key(host: String): String = "${networkIdProvider()}|$host"

    fun isProxyFailed(host: String?): Boolean {
        if (host == null) return false
        val at = proxyFailedAt[host] ?: return false
        if (nowMs() - at > ROUTE_TTL_MS) {
            proxyFailedAt.remove(host)
            return false
        }
        return true
    }

    fun markProxyFailed(host: String?) {
        if (host != null) proxyFailedAt[host] = nowMs()
    }

    fun clearProxyFailed(host: String?) {
        if (host != null) proxyFailedAt.remove(host)
    }

    fun lastWasProxy(host: String?): Boolean? = host?.let { lastRouteByHost[it] }

    fun setLastWasProxy(host: String?, proxy: Boolean) {
        if (host != null) lastRouteByHost[host] = proxy
    }

    fun remember(host: String?, route: NetRoute) {
        if (host != null) successByKey[key(host)] = Success(route, nowMs())
    }

    /** Recently successful route for this host on the current Network. */
    fun hint(host: String?): NetRoute? {
        if (host == null) return null
        val k = key(host)
        val success = successByKey[k] ?: return null
        if (nowMs() - success.atMs > ROUTE_TTL_MS) {
            successByKey.remove(k)
            return null
        }
        return success.route
    }

    /** Drop a stale success and, for a bad proxy, keep the old proxy-fail mark. */
    fun forget(host: String?, route: NetRoute?) {
        if (host == null || route == null) return
        successByKey.remove(key(host))
        if (route == NetRoute.PROXY) markProxyFailed(host)
    }
}

/**
 * OkHttp-backed HTTP range fetcher invoked from native code. Kept as a
 * top-level object with a single static-style entry point so the JNI layer
 * can resolve it via GetStaticMethodID without holding an instance.
 *
 * The size probe requires byte ranges. Stream reads return a bounded positive
 * count, zero at EOF, or -1 on failure; native code turns failures into IOException.
 */
@Keep
object HttpBridge {
    // One id space for both bridges: the native side treats stream ids as
    // opaque jlongs, but they must never collide across the two maps.
    private val streamIds = AtomicLong(1L)
    private val playbackHttpStatus = ConcurrentHashMap<String, Int>()
    @Volatile private var connectivityManager: ConnectivityManager? = null

    // Hosts whose PROXY route recently failed, plus the last successful route
    // per active Network, now live in HttpRouteMemory so the ProxySelector and
    // the range client's racing share one view. Behaviour is unchanged: a dead
    // proxy is demoted behind DIRECT for the TTL, and a proxy that answers
    // 403/407/5xx is marked dead from onHttpStatus below.
    private fun markProxyFailed(host: String?) = HttpRouteMemory.markProxyFailed(host)

    private fun proxyFailed(host: String?) = HttpRouteMemory.isProxyFailed(host)

    private fun proxyCandidates(uri: URI?): List<Proxy> {
        val system = ProxySelector.getDefault()?.select(uri ?: return emptyList())
        // Instance comparison instead of Proxy.Type: NO_PROXY is the only
        // instance ever returned for a DIRECT selection.
        return system?.filter { it !== Proxy.NO_PROXY } ?: emptyList()
    }

    // Route diagnostics: which route (direct / proxy) actually serves the CDN
    // fetches and how long the connect took. Hosts are fingerprinted, never
    // logged verbatim. Read on firstFrame / error to separate "the proxy list
    // was empty" from "the proxy route is slow" in the app log.
    @Volatile
    var lastRouteInfo: String? = null
        private set

    // Once a header race has a usable winner, the cancelled loser's later
    // connectFailed must not overwrite the route that actually served the
    // playback — otherwise a successful first frame is reported as a failure.
    @Volatile
    private var routeInfoFrozen = false

    internal fun freezeRouteDiagnostics() {
        routeInfoFrozen = true
    }

    private val connectStartedAt = ConcurrentHashMap<okhttp3.Call, Long>()

    private fun routeOf(proxy: Proxy): String =
        if (proxy === Proxy.NO_PROXY) "direct" else "proxy"

    private fun hostFingerprint(host: String?): String {
        if (host == null) return "?"
        val digest = java.security.MessageDigest.getInstance("SHA-256")
            .digest(host.toByteArray(Charsets.UTF_8))
        return digest.take(8).joinToString("") { "%02x".format(it.toInt() and 0xff) }
    }

    private val bridge = HttpRangeClient(
        okhttp3.OkHttpClient.Builder()
            .connectTimeout(15, TimeUnit.SECONDS)
            .readTimeout(30, TimeUnit.SECONDS)
            // NO callTimeout here — deliberately. A call timeout is enforced by
            // cancelling the whole call, which throws InterruptedIOException
            // and ENDS the request without walking the remaining routes: the
            // surviving route never got a turn and every probe died with
            // InterruptedIOException until the player gave up (~3 minutes of
            // retries). connect+read timeouts below are what actually kill a
            // hung connection AND still let retryOnConnectionFailure move to
            // the next route.
            .retryOnConnectionFailure(true)
            // Proxy first, direct connection as the fallback. The system
            // per-network proxy is usually the ONLY egress on the WiFi networks
            // this app plays behind (firewalls DROP the direct CDN route — a
            // hang, not a refusal), so proxy-first opens playback instantly
            // there; on mobile networks the selector returns no proxies and
            // the order collapses to plain DIRECT. The dead-proxy case — the
            // one the old hard NO_PROXY was written for — is covered by the
            // proxyFailedAt memory: its connect failure flips the order to
            // direct-first instead of costing 15s on every request forever.
            // retryOnConnectionFailure walks the remaining routes on failure
            // either way.
            .proxySelector(object : ProxySelector() {
                private val direct = listOf(Proxy.NO_PROXY)
                override fun select(uri: URI?): List<Proxy> {
                    val host = uri?.host
                    val proxies = proxyCandidates(uri)
                    if (proxies.isEmpty()) return direct
                    // A recent success on this Network wins over the old
                    // proxy-first default; a dead proxy still keeps DIRECT first.
                    return when (HttpRouteMemory.hint(host)) {
                        NetRoute.DIRECT -> direct + proxies
                        NetRoute.PROXY -> proxies + direct
                        null -> if (proxyFailed(host)) direct + proxies else proxies + direct
                    }
                }
                override fun connectFailed(uri: URI?, sa: SocketAddress?, ioe: IOException?) {
                    uri?.let { ProxySelector.getDefault()?.connectFailed(it, sa, ioe) }
                }
            })
            .eventListener(object : okhttp3.EventListener() {
                override fun connectStart(
                    call: okhttp3.Call,
                    inetSocketAddress: java.net.InetSocketAddress,
                    proxy: Proxy,
                ) {
                    connectStartedAt[call] = System.currentTimeMillis()
                }

                override fun connectFailed(
                    call: okhttp3.Call,
                    inetSocketAddress: java.net.InetSocketAddress,
                    proxy: Proxy,
                    protocol: okhttp3.Protocol?,
                    cause: IOException,
                ) {
                    val startedAt = connectStartedAt.remove(call)
                    val elapsed = startedAt?.let { "${System.currentTimeMillis() - it}ms" } ?: "?"
                    // Only a proxy-route failure marks the host; a dead direct
                    // route is the expected state on proxy-only WiFi.
                    if (proxy !== Proxy.NO_PROXY) {
                        call.request().url.host?.let { host ->
                            HttpRouteMemory.setLastWasProxy(host, false)
                            markProxyFailed(host)
                        }
                    }
                    if (!routeInfoFrozen) {
                        lastRouteInfo = "connectFailed host=${hostFingerprint(call.request().url.host)} " +
                            "via=${routeOf(proxy)} in=$elapsed err=${cause.javaClass.simpleName}"
                    }
                }

                override fun connectEnd(
                    call: okhttp3.Call,
                    inetSocketAddress: java.net.InetSocketAddress,
                    proxy: Proxy,
                    protocol: okhttp3.Protocol?,
                ) {
                    val startedAt = connectStartedAt.remove(call)
                    val elapsed = startedAt?.let { "${System.currentTimeMillis() - it}ms" } ?: "?"
                    val host = call.request().url.host
                    val viaProxy = proxy !== Proxy.NO_PROXY
                    HttpRouteMemory.setLastWasProxy(host, viaProxy)
                    // Also remember TCP-connect successes here so the plain
                    // OkHttpDataSource path (which bypasses our openRange)
                    // benefits from the same per-network route memory. A
                    // later 403/407/5xx invalidates it in onHttpStatus.
                    HttpRouteMemory.remember(
                        host,
                        if (viaProxy) NetRoute.PROXY else NetRoute.DIRECT,
                    )
                    if (!routeInfoFrozen) {
                        lastRouteInfo = "connected host=${hostFingerprint(host)} " +
                            "via=${routeOf(proxy)} proto=$protocol in=$elapsed"
                    }
                    // A successful PROXY TCP connect clears the mark; an HTTP
                    // 403/407/5xx from that proxy re-marks it in onHttpStatus.
                    if (viaProxy && host != null) HttpRouteMemory.clearProxyFailed(host)
                }
            })
            .build(),
        nextId = streamIds,
        onHttpStatus = { url, status ->
            playbackHttpStatus[url] = status
            // A proxy that reaches the CDN but gets an auth/upstream error is
            // unusable for playback; OkHttp's retryOnConnectionFailure will
            // not reroute an HTTP response, so remember the bad route here and
            // let the next range request go direct.
            if (status == 403 || status == 407 || status in 502..504) {
                val host = url.toHttpUrlOrNull()?.host
                if (host != null && HttpRouteMemory.lastWasProxy(host) == true) {
                    HttpRouteMemory.setLastWasProxy(host, false)
                    HttpRouteMemory.forget(host, NetRoute.PROXY)
                    Log.w("sp_crypto", "proxy http failure host=${hostFingerprint(host)} status=$status")
                }
            }
        }
    )

    private val fileBridge = OfflineFileBridge(streamIds)

    /**
     * Call factory for Media3's OkHttpDataSource (unencrypted playback URLs).
     * Shares the encrypted path's routing — direct first, per-network proxy
     * fallback — and its no-whole-call-deadline variant, so both paths behave
     * identically on proxy-only or broken-proxy WiFi.
     */
    fun playbackCallFactory(): okhttp3.Call.Factory = bridge.streamClient

    /**
     * Latest media fetch failure diagnostic recorded by [HttpRangeClient.logMediaFailure]
     * (host fingerprint + exception class + status, never a URL), or null.
     */
    fun lastPullFailure(): String? = bridge.lastMediaFailure

    /**
     * A player start/reopen begins a new diagnostic generation. Clear the
     * process-wide route and pull-failure snapshots so a stale failure from a
     * superseded player cannot be attached to this player's error event.
     */
    fun clearPlaybackDiagnostics() {
        bridge.clearMediaFailure()
        lastRouteInfo = null
        routeInfoFrozen = false
        playbackHttpStatus.clear()
    }

    /**
     * Point the local-file bridge at the app's own download/cache trees.
     * Must be called from the plugin's onAttachedToEngine before any
     * playback: until then the bridge has no allowed roots and rejects
     * every file:// URL (fail-closed).
     */
    @JvmStatic
    fun configure(context: Context) {
        // Stable identity of the current active Network: the route that works
        // on WiFi says nothing about cellular. runCatching keeps JVM unit tests
        // (mockable android.jar) and pre-permission startup on the 0 fallback.
        connectivityManager = runCatching {
            context.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
        }.getOrNull()
        HttpRouteMemory.networkIdProvider = {
            runCatching {
                connectivityManager?.activeNetwork?.networkHandle ?: 0L
            }.getOrDefault(0L)
        }
        fileBridge.setAllowedRoots(appPrivateFileRoots(context))
    }

    /**
     * Optional extra headers (Referer / Cookie / a different UA) for the
     * bridge's own Range requests. Values are never logged. Passing null
     * restores the built-in Rust-matching User-Agent.
     */
    fun setRangeHeadersProvider(provider: ((String) -> Map<String, String>)?) {
        bridge.setRangeHeadersProvider(provider)
    }

    /** UA shared by the encrypted Range path and Media3's plaintext path. */
    fun rangeUserAgent(): String = RANGE_USER_AGENT

    /** Ephemeral diagnostic metadata only; callers clear it when the player is released. */
    fun lastHttpStatus(url: String): Int? = playbackHttpStatus[url]

    fun clearHttpStatus(url: String) {
        playbackHttpStatus.remove(url)
    }

    @JvmStatic
    fun httpRange(url: String, start: Long, end: Long): ByteArray? = if (url.startsWith("file://")) {
        fileBridge.httpRange(url, start, end)
    } else {
        bridge.httpRange(url, start, end)
    }

    @JvmStatic
    fun httpSize(url: String): Long = if (url.startsWith("file://")) {
        fileBridge.httpSize(url)
    } else {
        bridge.httpSize(url)
    }

    @JvmStatic
    fun streamPrepare(url: String, start: Long, expectedSize: Long): Long = if (url.startsWith("file://")) {
        fileBridge.streamPrepare(url, start, expectedSize)
    } else {
        bridge.streamPrepare(url, start, expectedSize)
    }

    @JvmStatic
    fun streamConnect(id: Long): Boolean = if (fileBridge.owns(id)) fileBridge.streamConnect(id) else bridge.streamConnect(id)

    @JvmStatic
    fun streamOpen(url: String, start: Long): Long = if (url.startsWith("file://")) {
        fileBridge.streamOpen(url, start)
    } else {
        bridge.streamOpen(url, start)
    }

    @JvmStatic
    fun streamRead(id: Long, buf: ByteArray): Int = streamRead(id, buf, buf.size)

    @JvmStatic
    fun streamRead(id: Long, buf: ByteArray, length: Int): Int = if (fileBridge.owns(id)) {
        fileBridge.streamRead(id, buf, length)
    } else {
        bridge.streamRead(id, buf, length)
    }

    @JvmStatic
    fun streamClose(id: Long) {
        if (fileBridge.owns(id)) fileBridge.streamClose(id) else bridge.streamClose(id)
    }
}

/**
 * Local-file twin of the HTTP range bridge, used for offline-cached episodes:
 * the download store keeps the original CENC-encrypted MP4 bytes plus the
 * per-episode key, and playback passes a file:// URL so the native crypto
 * core reads (and decrypts) from disk through the same sp_io contract. The
 * native layer treats URLs as opaque strings, so no JNI/C changes are needed.
 *
 * Mirrors HttpRangeClient's contract exactly: size > 0 or -1, stream ids > 0
 * (0 on prepare failure), read returns >0, 0 at EOF, -1 on error, and a
 * prepared stream must hit exactly [expectedSize] total or connect fails —
 * which is what surfaces a truncated/corrupted download to the player.
 *
 * A file:// URL is only honored when its canonical path falls inside the
 * allowed roots (see [resolveOfflineFile]): without that bound, any file://
 * URL — including `..` traversal or a symlink hop — could make the bridge
 * read arbitrary app-private files.
 */
@Keep
private class OfflineFileBridge(streamIds: AtomicLong) {
    private val nextId = streamIds

    /** Set once by [HttpBridge.configure]; empty until then (fail-closed). */
    @Volatile private var allowedRoots: List<File> = emptyList()

    fun setAllowedRoots(roots: List<File>) {
        allowedRoots = roots
    }

    private class OfflineStream(val file: java.io.File, val start: Long, var remaining: Long) {
        var raf: java.io.RandomAccessFile? = null
        var closed = false
        var connected = false
    }

    private val streams = java.util.concurrent.ConcurrentHashMap<Long, OfflineStream>()

    private fun fileOf(url: String): File? = resolveOfflineFile(url, allowedRoots)

    fun owns(id: Long): Boolean = streams.containsKey(id)

    fun httpSize(url: String): Long {
        val file = fileOf(url) ?: return -1L
        val length = file.length()
        return if (length > 0L) length else -1L
    }

    fun httpRange(url: String, start: Long, end: Long): ByteArray? {
        if (start < 0 || end < start || end - start >= Int.MAX_VALUE) return null
        val file = fileOf(url) ?: return null
        val length = (end - start + 1).toInt()
        return try {
            java.io.RandomAccessFile(file, "r").use { raf ->
                if (file.length() < end + 1) return null
                raf.seek(start)
                val buf = ByteArray(length)
                var read = 0
                while (read < length) {
                    val n = raf.read(buf, read, length - read)
                    if (n < 0) break
                    read += n
                }
                if (read != length) null else buf
            }
        } catch (t: Throwable) {
            android.util.Log.e("sp_crypto", "file httpRange threw: ${t.javaClass.simpleName}")
            null
        }
    }

    fun streamPrepare(url: String, start: Long, expectedSize: Long): Long {
        if (start < 0 || expectedSize < -1 ||
            (expectedSize >= 0 && start >= expectedSize)
        ) {
            return 0L
        }
        val file = fileOf(url) ?: return 0L
        val total = file.length()
        if (total <= 0L || (expectedSize >= 0 && total != expectedSize)) return 0L
        if (start >= total) return 0L
        val id = nextId.getAndIncrement()
        if (id <= 0L) return 0L
        streams[id] = OfflineStream(file, start, total - start)
        return id
    }

    fun streamConnect(id: Long): Boolean {
        val s = streams[id] ?: return false
        synchronized(s) {
            if (s.closed || s.connected) return s.connected && !s.closed
            val raf = try {
                java.io.RandomAccessFile(s.file, "r").apply { seek(s.start) }
            } catch (t: Throwable) {
                android.util.Log.e(
                    "sp_crypto",
                    "file streamConnect threw: ${t.javaClass.simpleName}"
                )
                return false
            }
            s.raf = raf
            s.connected = true
            return true
        }
    }

    fun streamOpen(url: String, start: Long): Long {
        val id = streamPrepare(url, start, -1)
        return if (id != 0L && streamConnect(id)) id else 0L
    }

    fun streamRead(id: Long, buf: ByteArray, length: Int): Int {
        if (length < 0 || length > buf.size) return -1
        val s = streams[id] ?: return -1
        if (length == 0) return 0
        synchronized(s) {
            if (s.closed) return -1
            val raf = s.raf ?: return -1
            return try {
                if (s.remaining == 0L) return 0
                val toRead = minOf(length.toLong(), s.remaining).toInt()
                val read = raf.read(buf, 0, toRead)
                when {
                    read < 0 -> if (s.remaining > 0L) -1 else 0

                    read == 0 -> -1

                    else -> {
                        s.remaining -= read
                        read
                    }
                }
            } catch (t: Throwable) {
                streamClose(id)
                android.util.Log.e(
                    "sp_crypto",
                    "file streamRead threw id=$id: ${t.javaClass.simpleName}"
                )
                -1
            }
        }
    }

    fun streamClose(id: Long) {
        val s = streams.remove(id) ?: return
        synchronized(s) {
            s.closed = true
            try {
                s.raf?.close()
            } catch (_: Throwable) {
            }
            s.raf = null
        }
    }
}

/**
 * Pure containment check: [file] must canonicalize to an allowed root
 * itself or to a descendant of one, and its *real* path must still be inside
 * that root. Canonicalization alone is not enough: it resolves `..` on every
 * platform, but only POSIX resolves symlinks — Windows
 * `File.getCanonicalPath()` maps to `GetFullPathName`, which keeps a reparse
 * point as-is, so a link inside the root pointing outside would pass. The
 * separator suffix keeps `/data/app-x` from matching root `/data/app`.
 */
internal fun isFileWithinRoots(file: File, roots: List<File>): Boolean {
    val canonical = runCatching { file.canonicalFile }.getOrNull() ?: return false
    return roots.any { root ->
        val canonicalRoot = runCatching { root.canonicalFile }.getOrNull() ?: return@any false
        val insideCanonical = canonical == canonicalRoot ||
            canonical.path.startsWith(canonicalRoot.path + File.separator)
        insideCanonical && realPathStaysInside(file, canonicalRoot)
    }
}

/**
 * Second gate behind [isFileWithinRoots]: `Path.toRealPath()` follows symlinks
 * and Windows reparse points on every platform, so a link that hops out of the
 * root is rejected even where canonicalization does not see through it.
 *
 * The gate is only *needed* where canonicalization does not resolve links —
 * Windows, where `File.getCanonicalPath()` is `GetFullPathName`; on
 * Android/Linux `getCanonicalPath` is already `realpath(3)`. That is also what
 * makes skipping it on API 24/25 safe: `java.nio.file` (and `File.toPath()`)
 * only exists from API 26 although `minSdk = 24`, and calling it there throws
 * `NoSuchMethodError` — a `Throwable`, so the fail-closed branch below would
 * reject **every** offline file on Android 7.x. `Build.VERSION.SDK_INT` is 0
 * under the JVM unit tests (AGP's mockable android.jar), i.e. exactly the
 * desktop environment this gate exists for, hence the range `1..25` instead of
 * `>= 26`.
 *
 * Fail-closed by design: only a file that genuinely does not exist yet stands
 * this gate down (there is no link to follow, the canonical comparison still
 * catches the hop, and callers require the file to exist). A symlink loop, an
 * access-denied or an unparsable path is exactly what an attacker wants waved
 * through, so anything else throws -> reject. When the *root* cannot be
 * resolved (external storage not mounted yet) the canonical verdict stands,
 * otherwise a transient mount issue would silently break offline playback.
 */
private fun realPathStaysInside(file: File, canonicalRoot: File): Boolean {
    if (Build.VERSION.SDK_INT in 1..25) return true
    val real = try {
        realPathOf(file) ?: return true
    } catch (_: Throwable) {
        return false
    }
    val realRoot = runCatching { realPathOf(canonicalRoot) }.getOrNull() ?: return true
    return real == realRoot || real.startsWith(realRoot + File.separator)
}

/**
 * Absolute path with every link resolved, or `null` when the file does not
 * exist yet. Deliberately a separate function so the `java.nio.file` references
 * it needs stay out of [realPathStaysInside]'s body: that package is absent on
 * API 24/25, and a verifier resolving those types inside a method that does run
 * on those devices is a risk with nothing to gain. The caller's SDK range check
 * is the guard this suppression relies on.
 */
@Suppress("NewApi")
private fun realPathOf(file: File): String? = try {
    file.toPath().toRealPath().normalize().toString()
} catch (_: NoSuchFileException) {
    null
}

/** Decode valid %XX sequences as raw bytes; leave malformed `%` literal. */
internal fun percentDecodePath(raw: String): String {
    if ('%' !in raw) return raw
    // Collect raw bytes (literal chars as UTF-8, %XX as the decoded byte)
    // and decode once at the end, so a multi-byte %XX sequence stays intact.
    val bytes = mutableListOf<Byte>()
    var i = 0
    while (i < raw.length) {
        val c = raw[i]
        if (c == '%' && i + 2 < raw.length) {
            val hi = raw[i + 1].digitToIntOrNull(16)
            val lo = raw[i + 2].digitToIntOrNull(16)
            if (hi != null && lo != null) {
                bytes.add(((hi shl 4) or lo).toByte())
                i += 3
                continue
            }
        }
        bytes.addAll(c.toString().toByteArray(Charsets.UTF_8).toList())
        i++
    }
    return bytes.toByteArray().toString(Charsets.UTF_8)
}

/**
 * Windows 的 JVM 单测会把 `file:///C:/...` 解析成 `/C:/...`；Java 的 [File]
 * 会把这个前导 `/` 当成「当前驱动器的根」，得到 `E:\C:\...`，于是根内文件也
 * 被判为越界。
 *
 * 注意它在生产路径上也是**无条件执行**的（`fileOf` 里就调）：措辞说"只影响本地
 * 单测"指的是实际效果——Android 只会下发 POSIX 路径，`/字母:斜杠` 这种形态不出现，
 * 于是这里等于原样返回。真要出现该形态，剥完变成相对路径，反而更容易被
 * [isFileWithinRoots] 拒绝，不会放宽边界。
 */
internal fun stripWindowsDriveSlash(path: String): String {
    if (path.length < 4 || path[0] != '/' || path[2] != ':') return path
    if (!path[1].isLetter()) return path
    if (path[3] != '/' && path[3] != '\\') return path
    return path.substring(1)
}

/**
 * Resolve a `file://` URL to a readable file inside [allowedRoots], or null.
 * Rejects non-file schemes, non-empty non-localhost hosts, and any path
 * whose canonical form escapes every root. Deliberately parses the URL by
 * hand instead of android.net.Uri so the rule stays unit-testable on the
 * JVM and a raw filesystem path (which may contain URI-special characters
 * like `#`) is not reinterpreted as a fragment/query.
 */
internal fun resolveOfflineFile(url: String, allowedRoots: List<File>): File? {
    if (!url.startsWith("file://")) return null
    val rest = url.removePrefix("file://")
    val slash = rest.indexOf('/')
    if (slash < 0) return null
    val host = rest.substring(0, slash)
    if (host.isNotEmpty() && host != "localhost") return null
    val rawPath = rest.substring(slash)
    if (rawPath.isEmpty()) return null
    val file = File(stripWindowsDriveSlash(percentDecodePath(rawPath)))
    if (!isFileWithinRoots(file, allowedRoots)) return null
    return if (file.isFile) file else null
}

/**
 * The directories offline playback may legitimately read from: the app's
 * private files/cache trees (where the Dart download store puts
 * `<support>/offline-video/<itemId>.mp4`), the app-specific external
 * trees, and the public Downloads directory.
 */
internal fun appPrivateFileRoots(context: Context): List<File> {
    val roots = mutableListOf<File>()
    roots += listOfNotNull(
        context.filesDir,
        context.cacheDir,
        runCatching { context.codeCacheDir }.getOrNull(),
        runCatching { context.noBackupFilesDir }.getOrNull(),
        context.externalCacheDir,
        context.getExternalFilesDir(null),
        context.getExternalFilesDir(Environment.DIRECTORY_DOWNLOADS)
    )
    roots += context.getExternalFilesDirs(null)?.filterNotNull().orEmpty()
    roots += context.externalCacheDirs?.filterNotNull().orEmpty()
    roots += listOfNotNull(
        runCatching {
            Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS)
        }.getOrNull()
    )
    return roots.distinct()
}

/** Network implementation kept independent of JNI so its HTTP contract can be tested. */
internal class HttpRangeClient(
    private val client: okhttp3.OkHttpClient,
    private val logError: (String) -> Unit = { Log.e("sp_crypto", it) },
    // Shared with OfflineFileBridge so both maps never hand out the same id.
    private val nextId: AtomicLong = AtomicLong(1L),
    private val onHttpStatus: (String, Int) -> Unit = { _, _ -> },
    // Optional extension point for Referer / Cookie / a different UA. The
    // built-in UA is the real one Rust uses to fetch media bytes. Header values
    // are never included in diagnostics.
    rangeHeadersProvider: (String) -> Map<String, String> = { defaultRangeHeaders() },
) {
    private data class ResponseRange(val length: Long, val total: Long?)
    private val contentRange = Regex("bytes\\s+(\\d+)-(\\d+)/(\\d+|\\*)", RegexOption.IGNORE_CASE)

    // 探长度记忆的容量与有效期：一集通常只有 1 个地址，一条剧也就十几集，
    // 16 条足够跨集复用；TTL 只覆盖「一次起播里的重复 open」，过期重探一次。
    private companion object {
        const val SIZE_CACHE_ENTRIES = 16
        const val SIZE_CACHE_TTL_MS = 60_000L
        // Android 的 DNS 在 Wi-Fi/蜂窝切换、代理重启或上游抖动时会短暂失败；
        // 建连超时 / TLS 握手失败 / 502..504 也会有同样的瞬时性。OkHttp 不会
        // 自动重试 UnknownHostException，一次失败就会让当前 ExoPlayer open
        // 直接结束；默认加载策略只留约 3 秒窗口。
        const val CONNECT_RETRY_ATTEMPTS = 3
        const val CONNECT_RETRY_DELAY_MS = 300L
        // 竞速只等响应头；赢家立刻取消输家并交出 body，绝不预下载媒体。
        const val RACE_TIMEOUT_MS = 45_000L
    }

    // A read timeout runs only while an actual read is blocked. Pausing the
    // native consumer does not need an infinite read timeout, which would also
    // leave response headers and stalled downloads waiting forever. Streaming
    // has no whole-call deadline because playback can legitimately take hours.
    internal val streamClient = client.newBuilder().callTimeout(0, TimeUnit.SECONDS).build()

    @Volatile private var headerProvider: (String) -> Map<String, String> = rangeHeadersProvider

    fun setRangeHeadersProvider(provider: ((String) -> Map<String, String>)?) {
        headerProvider = provider ?: { _: String -> defaultRangeHeaders() }
    }

    /**
     * Build every Range request the same way. Provider headers are merged over
     * the default UA, but Range/Accept-Encoding are owned by this class so a
     * provider cannot silently turn a range fetch into a whole-file download.
     */
    private fun rangeRequest(url: String, start: Long, end: Long?): okhttp3.Request {
        val builder = okhttp3.Request.Builder().url(url)
        val headers = LinkedHashMap<String, String>().apply {
            putAll(defaultRangeHeaders())
            try {
                headerProvider(url).forEach { (name, value) ->
                    if (!name.equals("Range", ignoreCase = true) &&
                        !name.equals("Accept-Encoding", ignoreCase = true)
                    ) {
                        put(name, value)
                    }
                }
            } catch (_: Throwable) {
                // A broken provider must not break playback.
            }
        }
        headers.forEach { (name, value) -> builder.header(name, value) }
        builder.header("Range", if (end == null) "bytes=$start-" else "bytes=$start-$end")
        builder.header("Accept-Encoding", "identity")
        return builder.build()
    }

    /**
     * Exception class + short message for the pull-failure diagnostic. The
     * class alone cannot tell OkHttp's watchdog timeout ("timeout") from a
     * thread interrupt ("interrupted") — both report InterruptedIOException.
     * Messages of network exceptions are short and carry no URLs; trim anyway.
     */
    private fun errorOf(t: Throwable): String =
        t.javaClass.simpleName +
            (t.message?.trim()?.take(120)?.let { ": $it" } ?: "")

    /**
     * Only header-phase failures are retried: DNS, connect/refused, TLS
     * handshake and connection/header timeout. A body read timeout is handled
     * by [streamRead] / [httpRange]'s read path and is deliberately NOT retried
     * here — replaying a half-read media body would duplicate a full download.
     */
    private fun isRetryableConnectFailure(t: Throwable): Boolean {
        var cause: Throwable? = t
        repeat(8) {
            when (cause) {
                is UnknownHostException -> return true
                is SocketTimeoutException -> return true
                is ConnectException -> return true
                is SSLHandshakeException -> return true
            }
            cause = cause?.cause ?: return false
        }
        return false
    }

    private fun backoff(attempt: Int): Boolean = try {
        Thread.sleep(CONNECT_RETRY_DELAY_MS * attempt)
        true
    } catch (_: InterruptedException) {
        Thread.currentThread().interrupt()
        false
    }

    private fun hostOf(url: String): String? = url.toHttpUrlOrNull()?.host

    // Keep playback diagnostics correlatable without persisting the signed URL.
    private fun hostFingerprint(url: String): String {
        val host = url.toHttpUrlOrNull()?.host ?: return "invalid"
        val digest = MessageDigest.getInstance("SHA-256").digest(host.toByteArray(Charsets.UTF_8))
        return digest.take(8).joinToString("") { "%02x".format(it.toInt() and 0xff) }
    }

    /**
     * Diagnostic of the most recent media fetch failure: phase, host
     * fingerprint, exception class (or invalid_status), attempt and HTTP
     * status. Host fingerprints only — no URL ever crosses the bridge. Read
     * when a PlaybackException surfaces so the app log can distinguish DNS
     * from connect timeout from TLS from a refused status.
     */
    @Volatile
    var lastMediaFailure: String? = null
        private set

    fun clearMediaFailure() {
        lastMediaFailure = null
    }

    private fun logMediaFailure(
        phase: String,
        url: String,
        error: String,
        attempt: Int? = null,
        status: Int? = null,
    ) {
        val details = mutableListOf(
            "phase=$phase",
            "host=${hostFingerprint(url)}",
            "error=$error",
        )
        if (attempt != null) details += "attempt=$attempt"
        if (status != null) details += "status=$status"
        // Distinguish an OkHttp watchdog timeout from a loader thread that was
        // interrupted by teardown/resource reclaim; both surface as
        // InterruptedIOException and the thread name says which owner died.
        val thread = Thread.currentThread()
        details += "thread=${thread.name}"
        if (thread.isInterrupted) details += "threadInterrupted=true"
        val summary = details.joinToString(" ")
        lastMediaFailure = summary
        logError("media failure $summary")
    }

    private fun responseRange(resp: okhttp3.Response, start: Long, end: Long?): ResponseRange? {
        val body = resp.body ?: return null
        val encoding = resp.header("Content-Encoding")
        if (encoding != null && !encoding.equals("identity", ignoreCase = true)) return null
        if (resp.code == 200) {
            // A server may ignore Range at the beginning of a file. A full
            // response at a nonzero offset would silently decrypt wrong bytes.
            return if (start == 0L) {
                val length = body.contentLength()
                ResponseRange(length, length.takeIf { it >= 0 })
            } else {
                null
            }
        }
        if (resp.code != 206) return null
        val match =
            contentRange.matchEntire(resp.header("Content-Range")?.trim() ?: "") ?: return null
        val first = match.groupValues[1].toLongOrNull() ?: return null
        val last = match.groupValues[2].toLongOrNull() ?: return null
        if (first != start || last < first || last - first == Long.MAX_VALUE) return null
        val totalText = match.groupValues[3]
        val total = if (totalText == "*") null else totalText.toLongOrNull() ?: return null
        if (total != null && total <= last) return null
        val expectedEnd = if (total == null) {
            end
        } else if (end == null) {
            total - 1
        } else {
            minOf(end, total - 1)
        }
        if (expectedEnd != null && last != expectedEnd) return null
        val length = last - first + 1
        if (body.contentLength() >= 0 && body.contentLength() != length) return null
        return ResponseRange(length, total)
    }

    // ── Route memory + header-phase racing ─────────────────────────────────
    // Only response headers are fetched here. The winning Response (and its
    // untouched Body) is handed to the caller; losers are cancelled and closed.

    private data class RouteOption(val route: NetRoute, val proxy: Proxy)

    private class RouteOutcome(
        val response: okhttp3.Response?,
        val failure: Throwable?,
        val route: NetRoute?,
        val call: okhttp3.Call?,
    )

    private class Opened(
        val response: okhttp3.Response,
        val range: ResponseRange,
        val route: NetRoute,
        val call: okhttp3.Call,
        val attempt: Int,
    )

    private fun closeResponse(resp: okhttp3.Response?) {
        try {
            resp?.close()
        } catch (_: Throwable) {
        }
    }

    private fun routeOptions(url: String): List<RouteOption> {
        val directOption = RouteOption(NetRoute.DIRECT, Proxy.NO_PROXY)
        val httpUrl = url.toHttpUrlOrNull() ?: return listOf(directOption)
        val proxies = try {
            ProxySelector.getDefault()?.select(URI(httpUrl.toString())).orEmpty()
                .filter { it !== Proxy.NO_PROXY }
        } catch (_: Throwable) {
            emptyList()
        }
        if (proxies.isEmpty()) return listOf(directOption)
        val proxyOption = RouteOption(NetRoute.PROXY, proxies.first())
        return when (HttpRouteMemory.hint(httpUrl.host)) {
            NetRoute.DIRECT -> listOf(directOption, proxyOption)
            NetRoute.PROXY -> listOf(proxyOption, directOption)
            // No memory: keep the old proxy-first default, but on a known-dead
            // proxy put DIRECT ahead. Both routes are still tried.
            null -> if (HttpRouteMemory.isProxyFailed(httpUrl.host)) {
                listOf(directOption, proxyOption)
            } else {
                listOf(proxyOption, directOption)
            }
        }
    }

    private fun executeOne(
        base: okhttp3.OkHttpClient,
        req: okhttp3.Request,
        option: RouteOption,
    ): RouteOutcome {
        // Per-route client: proxy() overrides the shared ProxySelector for this
        // call while keeping timeouts, event listener and retry policy.
        val call = base.newBuilder().proxy(option.proxy).build().newCall(req)
        return try {
            RouteOutcome(call.execute(), null, option.route, call)
        } catch (t: Throwable) {
            RouteOutcome(null, t, option.route, call)
        }
    }

    /** Memory hit: try the remembered route first, then the other one. */
    private fun executeSequentially(
        base: okhttp3.OkHttpClient,
        req: okhttp3.Request,
        options: List<RouteOption>,
    ): RouteOutcome {
        var last: RouteOutcome? = null
        for (option in options) {
            val outcome = executeOne(base, req, option)
            if (outcome.response != null) return outcome
            last = outcome
        }
        return last ?: RouteOutcome(null, IOException("no usable route"), null, null)
    }

    /** First usable response wins; the other call is cancelled immediately. */
    private fun raceOptions(
        base: okhttp3.OkHttpClient,
        req: okhttp3.Request,
        options: List<RouteOption>,
        usable: (okhttp3.Response) -> Boolean,
    ): RouteOutcome {
        if (options.size == 1) return executeOne(base, req, options.first())
        val calls = options.map { base.newBuilder().proxy(it.proxy).build().newCall(req) }
        val winner = AtomicReference<RouteOutcome?>()
        // A losing route can hang in DNS/connect where call.cancel() cannot
        // interrupt it (e.g. a dropped SYN on some WiFi). Waiting for every
        // worker here used to stall the first play for the whole race window
        // even after a usable response had arrived. Release the caller as soon
        // as the race is decided; losers are daemon threads and are cancelled.
        val decided = CountDownLatch(1)
        val done = CountDownLatch(calls.size)
        val fallbacks = Collections.synchronizedList(mutableListOf<RouteOutcome>())
        options.forEachIndexed { index, option ->
            val worker = Thread({
                val outcome = try {
                    RouteOutcome(calls[index].execute(), null, option.route, calls[index])
                } catch (t: Throwable) {
                    RouteOutcome(null, t, option.route, calls[index])
                }
                val isUsable = outcome.response?.let { candidate ->
                    try {
                        usable(candidate)
                    } catch (_: Throwable) {
                        false
                    }
                }
                if (isUsable == true && winner.compareAndSet(null, outcome)) {
                    calls.forEachIndexed { other, call ->
                        if (other != index) call.cancel()
                    }
                    // Keep the route that actually won for this generation;
                    // the cancelled loser may still report connectFailed.
                    HttpBridge.freezeRouteDiagnostics()
                    decided.countDown()
                } else {
                    synchronized(fallbacks) {
                        // A loser finishing after the winner was announced
                        // closes its own response instead of leaking it.
                        if (winner.get() != null) closeResponse(outcome.response)
                        else fallbacks.add(outcome)
                    }
                }
                done.countDown()
                if (done.count == 0L) decided.countDown()
            }, "sp-route-${option.route.name}")
            worker.isDaemon = true
            worker.start()
        }
        if (!decided.await(RACE_TIMEOUT_MS, TimeUnit.MILLISECONDS)) {
            for (call in calls) call.cancel()
            // A winner can be announced right at the deadline: never throw
            // away an already usable response and force another full retry.
            winner.get()?.let { return it }
            return RouteOutcome(
                null,
                SocketTimeoutException("route race timeout"),
                null,
                null,
            )
        }
        val won = winner.get()
        if (won != null) {
            synchronized(fallbacks) {
                fallbacks.forEach { closeResponse(it.response) }
                fallbacks.clear()
            }
            return won
        }
        val chosen = fallbacks.firstOrNull()
        return chosen ?: RouteOutcome(null, IOException("no usable route"), null, null)
    }

    /**
     * Header phase for probe / httpRange / streamConnect. Returns a response
     * whose Body has not been read [usable] is checked, but the caller owns the
     * body. All failures are logged with the caller's diagnostic phase.
     */
    private fun openRange(
        url: String,
        start: Long,
        end: Long?,
        phase: String,
        stream: Boolean,
        usable: (okhttp3.Response) -> Boolean,
        validator: (okhttp3.Response) -> ResponseRange?,
        shouldStop: () -> Boolean = { false },
    ): Opened? {
        val base = if (stream) streamClient else client
        var attempt = 0
        var avoid: NetRoute? = null
        while (true) {
            if (shouldStop()) return null
            val req = try {
                rangeRequest(url, start, end)
            } catch (t: Throwable) {
                logMediaFailure(phase, url, errorOf(t))
                return null
            }
            val all = routeOptions(url)
            val options = all.filter { it.route != avoid }.ifEmpty { all }
            // A remembered route makes racing pointless (and wastes a call):
            // follow the memory order. Only a cold host races direct vs proxy.
            val remembered = HttpRouteMemory.hint(hostOf(url)) != null
            val outcome = if (remembered && options.size > 1) {
                executeSequentially(base, req, options)
            } else {
                raceOptions(base, req, options, usable)
            }
            val response = outcome.response
            if (response != null) {
                onHttpStatus(url, response.code)
                val range = validator(response)
                if (range == null) {
                    val status = response.code
                    closeResponse(response)
                    if (status in 502..504 && attempt + 1 < CONNECT_RETRY_ATTEMPTS) {
                        HttpRouteMemory.forget(hostOf(url), outcome.route)
                        avoid = outcome.route
                        ++attempt
                        if (!backoff(attempt) || shouldStop()) return null
                        continue
                    }
                    logMediaFailure(
                        phase,
                        url,
                        "invalid_status",
                        attempt = attempt + 1,
                        status = status,
                    )
                    return null
                }
                outcome.route?.let { HttpRouteMemory.remember(hostOf(url), it) }
                return Opened(
                    response,
                    range,
                    outcome.route ?: NetRoute.DIRECT,
                    outcome.call!!,
                    attempt + 1,
                )
            }
            val error = outcome.failure ?: IOException("no usable route")
            if (isRetryableConnectFailure(error) && attempt + 1 < CONNECT_RETRY_ATTEMPTS) {
                HttpRouteMemory.forget(hostOf(url), outcome.route)
                avoid = outcome.route
                ++attempt
                if (!backoff(attempt) || shouldStop()) return null
                continue
            }
            logMediaFailure(phase, url, errorOf(error), attempt = attempt + 1)
            return null
        }
    }

    /**
     * 探长度结果的短时记忆：`CryptoDataSource.open` 每次都要先问总长，而每次
     * seek / 重开流都会重新 open。签名 CDN 地址指向的内容不可变，若不记就会
     * 每次多一条 `Range: bytes=0-0` 串行往返（一个 RTT 全花在起播上）。
     *
     * 失败（-1）永远不记：瞬时 403、断网、CDN 回源都可能自行恢复，必须能重试。
     */
    private data class CachedSize(val bytes: Long, val atMs: Long)

    private val sizeCache = object : LinkedHashMap<String, CachedSize>(8, 0.75f, true) {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, CachedSize>): Boolean =
            size > SIZE_CACHE_ENTRIES
    }

    // Cold size probes now reuse the real playback stream instead of firing an
    // extra `Range: bytes=0-0` request. The prepared stream is staged by URL
    // until native streamPrepare(0) claims it; a sweeper closes anything left
    // behind (e.g. sp_stream_open failing before the first read_at(0)).
    private data class StagedProbe(val id: Long, val total: Long, val atMs: Long)

    private val probeStreamByUrl = LinkedHashMap<String, StagedProbe>(8, 0.75f, true)
    private val probeLock = Any()
    private val probeSweeper: ScheduledExecutorService by lazy {
        Executors.newSingleThreadScheduledExecutor { runnable ->
            Thread(runnable, "sp-probe-sweep").apply { isDaemon = true }
        }
    }
    @Volatile private var probeSweeperStarted = false

    private fun nowMs(): Long = System.nanoTime() / 1_000_000L

    private fun pruneStaleProbesLocked(now: Long, stale: MutableList<Long>) {
        val iterator = probeStreamByUrl.entries.iterator()
        while (iterator.hasNext()) {
            val entry = iterator.next()
            if (now - entry.value.atMs >= SIZE_CACHE_TTL_MS) {
                iterator.remove()
                stale += entry.value.id
            }
        }
    }

    private fun closeStaleProbes(ids: List<Long>) {
        ids.distinct().forEach { streamClose(it) }
    }

    private fun startProbeSweeper() {
        if (probeSweeperStarted) return
        synchronized(probeLock) {
            if (probeSweeperStarted) return
            probeSweeperStarted = true
            try {
                probeSweeper.scheduleWithFixedDelay(
                    {
                        try {
                            val stale = mutableListOf<Long>()
                            synchronized(probeLock) { pruneStaleProbesLocked(nowMs(), stale) }
                            closeStaleProbes(stale)
                        } catch (_: Throwable) {
                        }
                    },
                    SIZE_CACHE_TTL_MS,
                    SIZE_CACHE_TTL_MS / 2,
                    TimeUnit.MILLISECONDS,
                )
            } catch (_: Throwable) {
            }
        }
    }

    private fun stageProbe(url: String, id: Long, total: Long, now: Long) {
        startProbeSweeper()
        val dropped = mutableListOf<Long>()
        synchronized(probeLock) {
            probeStreamByUrl[url]?.let { dropped += it.id }
            probeStreamByUrl[url] = StagedProbe(id, total, now)
            while (probeStreamByUrl.size > SIZE_CACHE_ENTRIES) {
                val eldest = probeStreamByUrl.entries.iterator().next()
                probeStreamByUrl.remove(eldest.key)
                dropped += eldest.value.id
            }
            pruneStaleProbesLocked(now, dropped)
        }
        closeStaleProbes(dropped.filter { it != id })
    }

    /** Read-only reuse: keep the staged stream for native streamPrepare(0). */
    private fun peekStaged(url: String, now: Long): Long? {
        val stale = mutableListOf<Long>()
        val total = synchronized(probeLock) {
            pruneStaleProbesLocked(now, stale)
            val staged = probeStreamByUrl[url]
            when {
                staged == null -> null
                now - staged.atMs >= SIZE_CACHE_TTL_MS -> null
                else -> {
                    val s = streams[staged.id]
                    if (s == null || s.closed || s.resp == null || (s.total ?: -1L) <= 0L) {
                        probeStreamByUrl.remove(url)
                        null
                    } else {
                        staged.total
                    }
                }
            }
        }
        closeStaleProbes(stale)
        return total
    }

    /** Hand the staged stream to native streamPrepare(0), once. */
    private fun takeStaged(url: String): StagedProbe? {
        val stale = mutableListOf<Long>()
        val taken = synchronized(probeLock) {
            pruneStaleProbesLocked(nowMs(), stale)
            probeStreamByUrl.remove(url)
        }
        closeStaleProbes(stale)
        return taken
    }

    private fun dropStaged(url: String) {
        val staged = synchronized(probeLock) { probeStreamByUrl.remove(url) }
        if (staged != null) streamClose(staged.id)
    }

    private fun dropStagedForId(id: Long) {
        synchronized(probeLock) {
            val iterator = probeStreamByUrl.entries.iterator()
            while (iterator.hasNext()) {
                if (iterator.next().value.id == id) iterator.remove()
            }
        }
    }

    /** Prove byte-range support and get the total size without downloading the movie. */
    fun httpSize(url: String): Long {
        val now = nowMs()
        synchronized(sizeCache) {
            val cached = sizeCache[url]
            if (cached != null) {
                if (now - cached.atMs < SIZE_CACHE_TTL_MS) return cached.bytes
                sizeCache.remove(url)
            }
        }
        // A live staged stream is just as good as the size cache and must not
        // be duplicated (that would leak its still-open response body).
        peekStaged(url, now)?.let { return it }

        val id = streamPrepare(url, 0L, -1L, "size")
        if (id == 0L) return -1L
        val connected = connect(id, "size")
        val stream = streams[id]
        val total = stream?.total
        val code = stream?.resp?.code
        // Old probe semantics: only 206 proves byte ranges. responseRange also
        // accepts 200 at offset 0, which would silently degrade this path.
        if (!connected || code != 206 || total == null || total <= 0L) {
            if (connected && (code != 206 || total == null || total <= 0L)) {
                logMediaFailure("size", url, "invalid_status", attempt = 1, status = code)
            }
            streamClose(id)
            dropStagedForId(id)
            return -1L
        }
        stageProbe(url, id, total, now)
        synchronized(sizeCache) { sizeCache[url] = CachedSize(total, now) }
        return total
    }

    /**
     * Kept for callers that explicitly need a one-byte range probe. httpSize
     * deliberately no longer uses it: the real stream connect supersedes it.
     */
    @Suppress("unused")
    private fun probeSize(url: String): Long {
        val opened = openRange(
            url,
            0L,
            0L,
            "size",
            false,
            { true },
            { resp ->
                val range = responseRange(resp, 0L, 0L)
                if (resp.code == 206 && range != null && range.length == 1L &&
                    range.total != null && range.total > 0L
                ) range else null
            },
        ) ?: return -1L
        return opened.response.use { resp ->
            try {
                // A Content-Range header alone is not proof of an actual byte.
                resp.body!!.source().readByte()
                opened.range.total ?: -1L
            } catch (t: Throwable) {
                logMediaFailure("size", url, errorOf(t), attempt = opened.attempt)
                -1L
            }
        }
    }

    /**
     * Blocking GET of [url] with an inclusive Range header bytes=[start]-[end].
     */
    fun httpRange(url: String, start: Long, end: Long): ByteArray? {
        if (start < 0 || end < start || end - start >= Int.MAX_VALUE) return null
        val requestedLength = end - start + 1
        // Retrying happens only in openRange (connect / response headers). Once
        // the body is being consumed we report the failure instead of replaying
        // a potentially large media download.
        val opened = openRange(
            url,
            start,
            end,
            "range",
            false,
            { resp -> responseRange(resp, start, end) != null },
            { resp -> responseRange(resp, start, end) },
        ) ?: return null
        return opened.response.use { resp ->
            try {
                // Bound the allocation even when a server ignores Range and
                // returns the complete movie with HTTP 200.
                val length =
                    if (opened.range.length < 0) requestedLength
                    else minOf(requestedLength, opened.range.length)
                resp.body!!.source().readByteArray(length)
            } catch (t: Throwable) {
                logMediaFailure("range", url, errorOf(t), attempt = opened.attempt)
                null
            }
        }
    }

    // ── Streaming GET (used for the mdat region) ────────────────────────────
    // An open-ended `Range: bytes=start-` request whose body is read chunk by
    // chunk, so the native producer can hand each arriving TCP segment to the
    // player immediately.
    private class Stream(
        val request: okhttp3.Request,
        val start: Long,
        val expectedSize: Long,
    ) {
        val url: String = request.url.toString()
        // Close only takes the short state monitor. It never waits for the
        // readLock, so it can interrupt a thread blocked in read/execute.
        val readLock = Any()
        var connecting = false
        var closed = false
        var call: okhttp3.Call? = null
        var resp: okhttp3.Response? = null
        var input: InputStream? = null
        var remaining = -1L
        // Parsed from the 206/200 response during connect; httpSize reads it
        // without issuing the old extra bytes=0-0 request.
        var total: Long? = null
        var route: NetRoute? = null
    }

    private val streams = ConcurrentHashMap<Long, Stream>()

    /** Register the request before execute so native close can cancel response headers too. */
    fun streamPrepare(url: String, start: Long, expectedSize: Long): Long =
        streamPrepare(url, start, expectedSize, "prepare")

    private fun streamPrepare(url: String, start: Long, expectedSize: Long, phase: String): Long {
        if (start < 0 || expectedSize < -1 ||
            (expectedSize >= 0 && start >= expectedSize)
        ) {
            return 0L
        }
        if (start == 0L) {
            takeStaged(url)?.let { staged ->
                val stagedStream = streams[staged.id]
                if (stagedStream != null && !stagedStream.closed &&
                    stagedStream.resp != null && (stagedStream.total ?: -1L) > 0L &&
                    (expectedSize < 0L || expectedSize == stagedStream.total)
                ) {
                    // Native streamConnect(id) hits the resp != null idempotent
                    // branch and reads the body from this very response.
                    return staged.id
                }
                streamClose(staged.id)
            }
        } else {
            // A seek elsewhere makes the staged bytes=0- stream useless; do
            // not wait for the sweeper to release its response body.
            dropStaged(url)
        }
        return try {
            val req = rangeRequest(url, start, null)
            val id = nextId.getAndIncrement()
            if (id <= 0L) return 0L
            streams[id] = Stream(req, start, expectedSize)
            id
        } catch (t: Throwable) {
            logMediaFailure(phase, url, errorOf(t))
            0L
        }
    }

    /** Complete a prepared request; a concurrent streamClose interrupts execute. */
    fun streamConnect(id: Long): Boolean = connect(id, "connect")

    private fun connect(id: Long, phase: String): Boolean {
        val s = streams[id] ?: return false
        synchronized(s) {
            if (s.closed) return false
            if (s.resp != null) return true
            if (s.connecting) return false
            s.connecting = true
        }
        var opened: Opened? = null
        var retained = false
        try {
            opened = openRange(
                s.url,
                s.start,
                null,
                phase,
                true,
                { resp -> validateStreamResponse(s, resp) != null },
                { resp -> validateStreamResponse(s, resp) },
                { synchronized(s) { s.closed } },
            ) ?: return false
            val result = opened ?: return false
            synchronized(s) {
                s.call = result.call
                if (s.closed) return false
                s.resp = result.response
                s.input = result.response.body!!.byteStream()
                s.remaining = result.range.length
                s.total = result.range.total
                s.route = result.route
                retained = true
            }
            return true
        } catch (t: Throwable) {
            logMediaFailure(phase, s.url, errorOf(t))
            return false
        } finally {
            synchronized(s) { s.connecting = false }
            if (!retained) {
                closeResponse(opened?.response)
                streamClose(id)
            }
        }
    }

    private fun validateStreamResponse(s: Stream, resp: okhttp3.Response): ResponseRange? {
        val range = responseRange(resp, s.start, null) ?: return null
        if (s.expectedSize >= 0 && range.total != s.expectedSize) return null
        return range
    }

    /** Open a streamed GET at [start]. Returns a stream id, or 0 on failure. */
    fun streamOpen(url: String, start: Long): Long {
        val id = streamPrepare(url, start, -1)
        return if (id != 0L && streamConnect(id)) id else 0L
    }

    /**
     * Read the next chunk into [buf]. Returns bytes read (>0), 0 on clean EOF,
     * or -1 on error.
     */
    fun streamRead(id: Long, buf: ByteArray): Int = streamRead(id, buf, buf.size)

    fun streamRead(id: Long, buf: ByteArray, length: Int): Int {
        if (length < 0 || length > buf.size) return -1
        val s = streams[id] ?: return -1
        return synchronized(s.readLock) {
            try {
                val input: InputStream
                val available: Long
                synchronized(s) {
                    if (s.closed) return -1
                    input = s.input ?: return -1
                    available = s.remaining
                }
                if (length == 0 || available == 0L) return 0
                val toRead = if (available <
                    0
                ) {
                    length
                } else {
                    minOf(length.toLong(), available).toInt()
                }
                val read = input.read(buf, 0, toRead)
                synchronized(s) {
                    if (s.closed) return -1
                    if (read < 0) {
                        if (s.remaining >
                            0
                        ) {
                            throw EOFException("HTTP stream ended before its declared range")
                        }
                        0
                    } else {
                        if (s.remaining >= 0) s.remaining -= read
                        read
                    }
                }
            } catch (t: Throwable) {
                streamClose(id)
                logMediaFailure("read", s.url, errorOf(t))
                -1
            }
        }
    }

    /** Close and release a stream opened by [streamOpen]. */
    fun streamClose(id: Long) {
        val s = streams.remove(id) ?: return
        // A staged size-probe stream must not stay in the table after native
        // close; otherwise a later streamPrepare(0) would hand out a dead id.
        dropStagedForId(id)
        val (call, response) = synchronized(s) {
            s.closed = true
            s.call to s.resp
        }
        call?.cancel() // Interrupt an in-flight read before closing its body.
        try {
            response?.close() // also closes the body / underlying stream
        } catch (_: Throwable) {
        }
    }
}
