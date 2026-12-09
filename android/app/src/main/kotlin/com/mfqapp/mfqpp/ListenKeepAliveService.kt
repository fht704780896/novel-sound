package com.mfqapp.mfqpp

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.support.v4.media.MediaMetadataCompat
import android.support.v4.media.session.MediaSessionCompat
import android.support.v4.media.session.PlaybackStateCompat
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat
import androidx.media.app.NotificationCompat.MediaStyle
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL
import java.util.concurrent.Executors

// androidx.media:media 1.7.0 把这三个类只发在 android.support.v4.media 下
// （androidx/media/session/ 里只有 MediaButtonReceiver）。写成 androidx.media.session
// 会直接编译不过——别照直觉"修正"回 androidx。
// 它们留在 import 块里会被 ktlint 的 import-ordering 判违规（注释阻住自动修复），
// 所以把说明放在导入之后，导入本身按字典序排：android.* → androidx.* → java.*。

/**
 * 听书 / 听视频（listen mode）的前台保活服务：
 * 1. 提高进程优先级，防 MIUI / HyperOS / ColorOS 等厂商系统冻结后台进程导致音频中断。
 * 2. 常驻媒体通知卡片：展示当前书名/剧名与章节名，提供「上一章/集」、「播放/暂停」、
 *    「下一章/集」、「关闭」控制。
 * 3. 点击通知主体或系统媒体卡片快速拉起应用回到播放页。
 *
 * Note: 通知走 MediaStyle + MediaSessionCompat，不是普通通知——普通通知在 Android 12+
 * 折叠态不显示动作按钮，也不会进系统媒体卡片 / 锁屏媒体控制 / 耳机按键路由。
 *
 * 通知大图与媒体卡封面用当前作品封面（issue #123），对齐官方 `dn2/i.java`
 * （`PlayNotificationImpl`）：官方把 `bookInfo.thumbUrl` 交给
 * `ImageLoaderUtils.fetchBitmap` 下载解码，然后同一张 Bitmap 既写进通知的
 * `setLargeIcon`，也写进媒体会话的 `METADATA_KEY_ALBUM_ART`；拿不到或下载失败
 * 时回退成应用图标。
 */
class ListenKeepAliveService : Service() {

    private var currentTitle: String = ""
    private var currentCoverUrl: String = ""

    /** 通知大图的缓存（同一张封面只下载 + 解码一次）。 */
    private val coverCache = CoverBitmapCache<Bitmap>()

    /** 只是取封面，不阻塞 `onStartCommand`：网络请求不能跑在主线程。 */
    private val coverLoader = Executors.newSingleThreadExecutor { runnable ->
        Thread(runnable, "fqapp-listen-cover").apply { isDaemon = true }
    }

    /** 服务已销毁：销毁后仍可能回来的封面回调据此放弃，避免复活孤儿通知。 */
    @Volatile
    private var destroyed = false

    private var currentEpisode: String = ""
    /** 媒体通知/媒体卡片展示的真实出声状态（缓冲时可能为 false）。 */
    private var isPlaying: Boolean = true
    /** 用户是否想继续听：切章、缓冲、预加载期间仍为 true。WakeLock 只看这个值。 */
    private var playIntent: Boolean = true
    private var hasPrev: Boolean = true
    private var hasNext: Boolean = true
    private var mediaSession: MediaSessionCompat? = null
    private var positionMs: Long = 0L
    private var durationMs: Long = 0L
    private var speed: Float = 1f

    /**
     * 播放期间的 PARTIAL_WAKE_LOCK。
     *
     * [playIntent] 代表用户意图，不是 ExoPlayer 此刻是否真的在出声：缓冲、切章取源、
     * 预加载下一章时 `playing` 都会短暂变 false，但恰恰是这些窗口最需要 CPU 与网络。
     * 按 [isPlaying] 持有锁会在长缓冲时提前交还 CPU，Dart 定时器与取源协程被 Doze
     * 冻结后，30s×3 的取源重试或 75s 的下载兜底就会失败，用户看到「播放出错」。
     *
     * 服务级锁因此在 [playIntent] 为 true 时持续持有，只有真正暂停/停止/关闭才走
     * 宽限释放。宽限窗口只作为 Dart 关闭服务时的防泄漏兜底，不再承担切章覆盖职责。
     */
    private var wakeLock: PowerManager.WakeLock? = null

    private val mainHandler = Handler(Looper.getMainLooper())
    private var releasePending: Runnable? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        createNotificationChannel()
    }

    /**
     * 用户从「最近任务」划掉 Activity 不再停服：听书会话由缓存的 FlutterEngine 持有，
     * 前台服务负责保活，只有通知的「关闭」或 Dart 侧 `stopListenForeground` 才结束会话。
     * 这样清后台后仍可继续听，进度/MediaSession 控制也留在同一个引擎里。
     */
    override fun onTaskRemoved(rootIntent: Intent?) {
        super.onTaskRemoved(rootIntent)
    }

    /** 播放意图为真时持有、真正暂停/停止才走宽限释放（见 [wakeLock] 注释）。 */
    private fun syncWakeLock(playing: Boolean) {
        if (playing) {
            releasePending?.let { mainHandler.removeCallbacks(it) }
            releasePending = null
            wakeLock?.let { held ->
                if (held.isHeld) {
                    // 非引用计数锁重复 acquire(timeout) 只延长到期时间。
                    runCatching { held.acquire(WAKE_LOCK_TIMEOUT_MS) }
                    return
                }
            }
            val manager = getSystemService(Context.POWER_SERVICE) as PowerManager
            val lock = manager.newWakeLock(
                PowerManager.PARTIAL_WAKE_LOCK,
                WAKE_LOCK_TAG
            )
            lock.setReferenceCounted(false)
            try {
                lock.acquire(WAKE_LOCK_TIMEOUT_MS)
                wakeLock = lock
            } catch (error: Throwable) {
                Log.w(TAG, "listen wake lock failed", error)
                runCatching { lock.release() }
            }
        } else {
            scheduleWakeLockRelease()
        }
    }

    /**
     * 宽限释放：等 [WAKE_LOCK_RELEASE_GRACE_MS] 后复查，用户又表达了播放意图
     * （宽限期内恢复播放会再推 playIntent=true 并取消本回调）就不释放；否则交还 CPU。
     * CPU 休眠只可能发生在锁已释放之后，所以这个回调要么准时执行、要么晚执行，
     * 晚执行的代价只是锁多持有片刻，不影响正确性。
     */
    private fun scheduleWakeLockRelease() {
        releasePending?.let { mainHandler.removeCallbacks(it) }
        val action = Runnable {
            releasePending = null
            if (playIntent) return@Runnable
            wakeLock?.let { runCatching { if (it.isHeld) it.release() } }
            wakeLock = null
        }
        releasePending = action
        mainHandler.postDelayed(action, WAKE_LOCK_RELEASE_GRACE_MS)
    }

    override fun onDestroy() {
        destroyed = true
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            stopForeground(STOP_FOREGROUND_REMOVE)
        } else {
            stopForeground(true)
        }
        releasePending?.let { mainHandler.removeCallbacks(it) }
        releasePending = null
        wakeLock?.let { runCatching { if (it.isHeld) it.release() } }
        wakeLock = null
        (getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager)
            .cancel(NOTIFICATION_ID)
        mediaSession?.release()
        mediaSession = null
        coverLoader.shutdownNow()
        super.onDestroy()
    }

    private fun createNotificationChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val manager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            if (manager.getNotificationChannel(CHANNEL_ID) == null) {
                val channel = NotificationChannel(
                    CHANNEL_ID,
                    getString(R.string.listen_channel_name),
                    NotificationManager.IMPORTANCE_LOW
                ).apply {
                    description = getString(R.string.listen_channel_name)
                    setShowBadge(false)
                    lockscreenVisibility = Notification.VISIBILITY_PUBLIC
                }
                manager.createNotificationChannel(channel)
            }
        }
    }

    /** 用当前缓存状态重建通知并重新置前台；普通 start 与 action 分支共用。 */
    private fun ensureForeground() {
        if (destroyed) return
        val title = currentTitle.takeIf { it.isNotBlank() }
            ?: getString(R.string.listen_notification_title)
        val notification = buildNotification(title, currentEpisode, isPlaying, hasPrev, hasNext)
        syncPlaybackState(isPlaying, positionMs, durationMs, speed, hasPrev, hasNext)
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                ServiceCompat.startForeground(
                    this,
                    NOTIFICATION_ID,
                    notification,
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK
                )
            } else {
                startForeground(NOTIFICATION_ID, notification)
            }
        } catch (error: Throwable) {
            // 服务已被系统回收、或后台启动前台服务被拒绝时 startForeground 会
            // 抛异常；此刻服务已无法合法承载前台通知，安全停掉自己，别留下
            // 一张没有服务支撑的孤儿通知。
            Log.w(TAG, "listen startForeground failed", error)
            runCatching { stopSelf() }
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val action = intent?.action
        if (action != null) {
            when (action) {
                ACTION_PLAY_PAUSE, ACTION_PREV, ACTION_NEXT -> {
                    val actionName = when (action) {
                        ACTION_PLAY_PAUSE -> ACTION_NAME_PLAY_PAUSE
                        ACTION_PREV -> ACTION_NAME_PREV
                        else -> ACTION_NAME_NEXT
                    }
                    if (!NativePlayerPlugin.dispatchNotificationAction(actionName)) {
                        // 引擎已 detach：按钮无人处理，别留一张点不动的通知。
                        stopSelf()
                        return START_NOT_STICKY
                    }
                    // 服务若已被系统回收，action PendingIntent 会重新拉起它：
                    // 先恢复前台状态，再让 Dart 执行动作。
                    ensureForeground()
                    return START_NOT_STICKY
                }

                ACTION_STOP -> {
                    NativePlayerPlugin.dispatchNotificationAction(ACTION_NAME_STOP)
                    stopSelf()
                    return START_NOT_STICKY
                }
            }
        }

        val title = intent?.getStringExtra(EXTRA_TITLE)?.takeIf { it.isNotBlank() }
            ?: currentTitle.takeIf { it.isNotBlank() }
            ?: getString(R.string.listen_notification_title)
        val episode = intent?.getStringExtra(EXTRA_EPISODE)
            ?: currentEpisode
        val coverUrl = intent?.getStringExtra(EXTRA_COVER_URL) ?: currentCoverUrl
        val playing = intent?.getBooleanExtra(EXTRA_PLAYING, isPlaying) ?: isPlaying
        // 播放意图与真实出声分开：缓冲/切章时 playing=false，但用户仍在听，不能释放 CPU。
        val intentPlaying = intent?.getBooleanExtra(EXTRA_PLAYING_INTENT, playIntent) ?: playIntent
        val prev = intent?.getBooleanExtra(EXTRA_HAS_PREV, hasPrev) ?: hasPrev
        val next = intent?.getBooleanExtra(EXTRA_HAS_NEXT, hasNext) ?: hasNext
        val position = intent?.getLongExtra(EXTRA_POSITION_MS, positionMs) ?: positionMs
        val duration = intent?.getLongExtra(EXTRA_DURATION_MS, durationMs) ?: durationMs
        val rate = intent?.getFloatExtra(EXTRA_SPEED, speed) ?: speed

        currentTitle = title
        currentEpisode = episode
        currentCoverUrl = coverUrl
        isPlaying = playing
        playIntent = intentPlaying
        hasPrev = prev
        hasNext = next
        positionMs = position
        durationMs = duration
        speed = rate
        syncWakeLock(intentPlaying)

        // 封面是异步的：当前这一张还在路上时先用应用图标顶上，取到之后再刷一遍
        // 通知（官方 `dn2/i.java` 的 `FMPlayerSDK.updateNotification` 是同一做法）。
        ensureCover(coverUrl)
        ensureForeground()
        return START_NOT_STICKY
    }

    private fun buildNotification(title: String, episode: String, playing: Boolean, hasPrev: Boolean, hasNext: Boolean): Notification {
        val text = episode.ifBlank { getString(R.string.listen_notification_text) }

        val contentPendingIntent = contentIntent()

        val flags = PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE

        val builder = NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(R.mipmap.ic_launcher)
            .setContentTitle(title)
            .setContentText(text)
            .setContentIntent(contentPendingIntent)
            // 会话存续期间（含暂停）保持常驻：暂停卡片若可被划掉，部分 ROM 会连带
            // 停掉前台服务，恢复播放时通知与控制卡片就丢了。结束只走「关闭」动作。
            .setOngoing(true)
            .setSilent(true)
            .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
            .setCategory(NotificationCompat.CATEGORY_TRANSPORT)
            .setPriority(NotificationCompat.PRIORITY_LOW)

        // 大图 = 当前作品封面。没封面（或还没下载完）时不设，系统会用应用
        // 图标补位——这正是 issue #123 里「一大一小两个应用图标」的现状。
        coverCache.value?.let { builder.setLargeIcon(it) }

        val compactActions = mutableListOf<Int>()
        var actionIndex = 0
        fun addNotificationAction(action: NotificationCompat.Action, compact: Boolean) {
            val index = actionIndex++
            builder.addAction(action)
            if (compact) compactActions.add(index)
        }

        // 首章/末章不展示无效跳章按钮；Dart 侧的边界检查仍在，这里只收敛 UI。
        if (hasPrev) {
            val prevIntent = PendingIntent.getService(
                this,
                REQUEST_PREV,
                Intent(this, ListenKeepAliveService::class.java).apply { action = ACTION_PREV },
                flags
            )
            addNotificationAction(
                NotificationCompat.Action.Builder(
                    android.R.drawable.ic_media_previous,
                    getString(R.string.listen_prev),
                    prevIntent
                ).build(),
                compact = true,
            )
        }

        // 播放 / 暂停
        val playPauseIcon = if (playing) android.R.drawable.ic_media_pause else android.R.drawable.ic_media_play
        val playPauseText = if (playing) getString(R.string.listen_pause) else getString(R.string.listen_play)
        val playPauseIntent = PendingIntent.getService(
            this,
            REQUEST_PLAY_PAUSE,
            Intent(this, ListenKeepAliveService::class.java).apply { action = ACTION_PLAY_PAUSE },
            flags
        )
        addNotificationAction(
            NotificationCompat.Action.Builder(
                playPauseIcon,
                playPauseText,
                playPauseIntent
            ).build(),
            compact = true,
        )

        if (hasNext) {
            val nextIntent = PendingIntent.getService(
                this,
                REQUEST_NEXT,
                Intent(this, ListenKeepAliveService::class.java).apply { action = ACTION_NEXT },
                flags
            )
            addNotificationAction(
                NotificationCompat.Action.Builder(
                    android.R.drawable.ic_media_next,
                    getString(R.string.listen_next),
                    nextIntent
                ).build(),
                compact = true,
            )
        }

        // 关闭：暂停并撤掉常驻通知。播放中通知是 ongoing，没有这个按钮用户划不掉它。
        val stopIntent = PendingIntent.getService(
            this,
            REQUEST_STOP,
            Intent(this, ListenKeepAliveService::class.java).apply { action = ACTION_STOP },
            flags
        )
        addNotificationAction(
            NotificationCompat.Action.Builder(
                android.R.drawable.ic_menu_close_clear_cancel,
                getString(R.string.listen_stop),
                stopIntent
            ).build(),
            compact = false,
        )

        // 媒体通知样式：折叠态直接露出实际存在的控制，并进系统媒体卡片/锁屏媒体控制。
        builder.setStyle(
            MediaStyle()
                .setMediaSession(ensureMediaSession()?.sessionToken)
                .setShowActionsInCompactView(*compactActions.toIntArray())
        )

        return builder.build()
    }

    /**
     * 取当前封面的 Bitmap。只在 URL 变了的时候真的去下载；同一个 URL 只解码一次。
     *
     * 取到之后刷一次通知与媒体元数据——系统把大图缓存在通知对象里，只 setLargeIcon
     * 而不重新 notify 是不会更新的（官方 `dn2/i.java` 的 `FMPlayerSDK.updateNotification`
     * 就是这一步）。
     */
    private fun ensureCover(url: String) {
        if (!coverCache.select(url)) return
        // 没有封面：`select` 已经把缓存清空了，下一次 buildNotification 自然不
        // 带大图，不会把上一本的封面留在通知上；此刻也不需要提前 notify。
        if (url.isBlank()) return
        coverLoader.execute {
            val bitmap = downloadCover(url)
            // 回到主线程再动通知 / 媒体会话。
            Handler(Looper.getMainLooper()).post {
                // 下载期间又换了书：丢掉这份结果（官方用 URL 比较做同一件事）。
                if (!coverCache.accept(url, bitmap)) return@post
                refreshNotification()
            }
        }
    }

    /** 用当前状态重建并重发通知（通知栏与媒体会话一起刷）。 */
    private fun refreshNotification() {
        // 封面回调在服务销毁后仍可能回到主线程，这里据此放弃，避免复活孤儿通知。
        if (destroyed) return
        val manager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        manager.notify(
            NOTIFICATION_ID,
            buildNotification(currentTitle, currentEpisode, isPlaying, hasPrev, hasNext)
        )
        syncPlaybackState(isPlaying, positionMs, durationMs, speed, hasPrev, hasNext)
    }

    /** 下载 + 解码封面。失败一律返回 null，调用方按「没有封面」处理。 */
    private fun downloadCover(url: String): Bitmap? {
        coverCache.value?.let { return it }
        return try {
            val connection = URL(url).openConnection() as HttpURLConnection
            connection.connectTimeout = COVER_TIMEOUT_MS
            connection.readTimeout = COVER_TIMEOUT_MS
            connection.instanceFollowRedirects = true
            connection.setRequestProperty("User-Agent", "fqapp")
            try {
                // 通知大图最大也就 256dp@3x 上下，按 512px 采样解码，别把整张
                // 原图读进内存。
                val options = BitmapFactory.Options().apply { inSampleSize = 2 }
                connection.inputStream.use { BitmapFactory.decodeStream(it, null, options) }
            } finally {
                connection.disconnect()
            }
        } catch (error: IOException) {
            Log.w(TAG, "listen cover download failed", error)
            null
        } catch (error: SecurityException) {
            // 缺少 INTERNET 权限或明文 HTTP 被禁：当作没有封面处理。
            Log.w(TAG, "listen cover blocked", error)
            null
        }
    }

    /** 点击通知卡片 / 系统媒体卡片都拉起主界面。 */
    private fun contentIntent(): PendingIntent? {
        val launchIntent = packageManager.getLaunchIntentForPackage(packageName)?.apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        } ?: return null
        return PendingIntent.getActivity(
            this,
            0,
            launchIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
    }

    /**
     * 通知用的媒体会话：系统媒体卡片、锁屏控制与耳机/蓝牙按键都靠它路由。
     * 回调与通知按钮共用 [NativePlayerPlugin.dispatchNotificationAction] 这一条通路，
     * 不另起一套控制逻辑。
     */
    private fun ensureMediaSession(): MediaSessionCompat? {
        // 销毁后不再新建会话：onDestroy 已 release 并置空，重建只会漏一个无人回收的会话。
        if (destroyed) return null
        mediaSession?.let { return it }
        val session = MediaSessionCompat(this, MEDIA_SESSION_TAG)
        session.setCallback(object : MediaSessionCompat.Callback() {
            // 系统媒体卡片/耳机按键的 PLAY/PAUSE 是绝对语义，不能用 toggle：
            // 正在播放时收到 PLAY 再 toggle 会变成暂停。通知按钮仍走 playPause。
            override fun onPlay() {
                NativePlayerPlugin.dispatchNotificationAction(ACTION_NAME_PLAY)
            }

            override fun onPause() {
                NativePlayerPlugin.dispatchNotificationAction(ACTION_NAME_PAUSE)
            }

            override fun onSkipToPrevious() {
                NativePlayerPlugin.dispatchNotificationAction(ACTION_NAME_PREV)
            }

            override fun onSkipToNext() {
                NativePlayerPlugin.dispatchNotificationAction(ACTION_NAME_NEXT)
            }

            override fun onStop() {
                NativePlayerPlugin.dispatchNotificationAction(ACTION_NAME_STOP)
            }
        })
        session.setSessionActivity(contentIntent())
        session.isActive = true
        mediaSession = session
        return session
    }

    /**
     * 把播放状态与时长告诉系统：系统媒体卡片的进度条与两侧时间就来自这里。
     *
     * [positionMs] + [speed] 交给 `setState` 后由系统**自行外推**（位置 = position +
     * 经过时间 × speed），所以不必按帧刷新，只在播放/暂停、切章、拖动、倍速变化时同步即可。
     * 总时长必须放进 [MediaMetadataCompat]，否则卡片两侧都是 00:00。
     */
    private fun syncPlaybackState(
        playing: Boolean,
        positionMs: Long,
        durationMs: Long,
        speed: Float,
        hasPrev: Boolean,
        hasNext: Boolean,
    ) {
        val session = ensureMediaSession() ?: return
        val metadata = MediaMetadataCompat.Builder()
            .putString(MediaMetadataCompat.METADATA_KEY_TITLE, currentTitle)
            .putString(MediaMetadataCompat.METADATA_KEY_ARTIST, currentEpisode)
            .putLong(
                MediaMetadataCompat.METADATA_KEY_DURATION,
                durationMs.coerceAtLeast(0L)
            )
        // 系统媒体卡片 / 锁屏的封面来自这里（官方 `w06/a.java` 的
        // `METADATA_KEY_ALBUM_ART`）。通知的 setLargeIcon 与它是同一张 Bitmap。
        coverCache.value?.let {
            metadata.putBitmap(MediaMetadataCompat.METADATA_KEY_ALBUM_ART, it)
        }
        session.setMetadata(metadata.build())
        // NOTE: ACTION_SEEK_TO is deliberately NOT advertised. The session
        // previously claimed it without an onSeekTo override, so the system
        // media card offered a seek bar whose drags went nowhere. Real seek
        // forwarding needs a Dart-side receiver first: the method channel
        // only carries a String action and no handler has a 'seek' case, so
        // a Kotlin-side onSeekTo today would be silently dropped. Re-add
        // the flag together with onSeekTo + a Dart seek handler, not alone.
        var actions = PlaybackStateCompat.ACTION_PLAY or
            PlaybackStateCompat.ACTION_PAUSE or
            PlaybackStateCompat.ACTION_PLAY_PAUSE or
            PlaybackStateCompat.ACTION_STOP
        if (hasPrev) actions = actions or PlaybackStateCompat.ACTION_SKIP_TO_PREVIOUS
        if (hasNext) actions = actions or PlaybackStateCompat.ACTION_SKIP_TO_NEXT
        val state = if (playing) {
            PlaybackStateCompat.STATE_PLAYING
        } else {
            PlaybackStateCompat.STATE_PAUSED
        }
        session.setPlaybackState(
            PlaybackStateCompat.Builder()
                .setActions(actions)
                .setState(
                    state,
                    positionMs.coerceAtLeast(0L),
                    if (speed > 0f) speed else 1f
                )
                .build()
        )
    }

    companion object {
        const val CHANNEL_ID = "listen_playback"
        const val NOTIFICATION_ID = 47

        const val EXTRA_TITLE = "title"
        const val EXTRA_EPISODE = "episode"
        const val EXTRA_PLAYING = "playing"
        /** 用户播放意图：缓冲/切章期间仍为 true，WakeLock 依据此值。 */
        const val EXTRA_PLAYING_INTENT = "playingIntent"
        const val EXTRA_HAS_PREV = "hasPrev"
        const val EXTRA_HAS_NEXT = "hasNext"
        const val EXTRA_POSITION_MS = "positionMs"
        const val EXTRA_DURATION_MS = "durationMs"
        const val EXTRA_SPEED = "speed"
        const val EXTRA_COVER_URL = "coverUrl"

        const val ACTION_PLAY_PAUSE = "com.mfqapp.mfqpp.ACTION_PLAY_PAUSE"
        const val ACTION_PREV = "com.mfqapp.mfqpp.ACTION_PREV"
        const val ACTION_NEXT = "com.mfqapp.mfqpp.ACTION_NEXT"
        const val ACTION_STOP = "com.mfqapp.mfqpp.ACTION_STOP"

        private const val REQUEST_PREV = 101
        private const val REQUEST_PLAY_PAUSE = 102
        private const val REQUEST_NEXT = 103

        private const val REQUEST_STOP = 104

        private const val MEDIA_SESSION_TAG = "fqapp-listen"

        private const val WAKE_LOCK_TAG = "fqapp::listen-playback"

        /**
         * 真正暂停后的宽限释放窗口：只用于兜住 Dart 侧关闭服务时迟到的 stop 调用。
         * 切章/缓冲不再依赖这个窗口——那些场景 [playIntent] 一直为 true，锁不会释放。
         */
        private const val WAKE_LOCK_RELEASE_GRACE_MS = 60_000L

        /**
         * 即使 Dart 侧失联，锁也必须在有限时间内自动到期；播放器正常播放时
         * 每次 startForeground 心跳都会重新 acquire 续期。
         */
        private const val WAKE_LOCK_TIMEOUT_MS = 10 * 60 * 1_000L

        private const val TAG = "fqapp-listen"

        /** 封面下载的建连 / 读超时：后台服务里不能挂住太久。 */
        private const val COVER_TIMEOUT_MS = 8_000

        /** Dart 侧 `_handleRemoteAction` 认识的动作名。通知按钮用 playPause，媒体会话用绝对语义。 */
        private const val ACTION_NAME_PLAY_PAUSE = "playPause"
        private const val ACTION_NAME_PLAY = "play"
        private const val ACTION_NAME_PAUSE = "pause"
        private const val ACTION_NAME_PREV = "prev"
        private const val ACTION_NAME_NEXT = "next"
        private const val ACTION_NAME_STOP = "stop"
    }
}
