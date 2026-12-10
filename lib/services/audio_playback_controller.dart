part of '../pages/audio_page.dart';

// Note: 会话持有播放器，页面只订阅；见
// .agents/notes/implemented/architecture/2026-10-15-persistent-audio-session.md.
class _AudioPlaybackController extends ChangeNotifier
    with WidgetsBindingObserver {
  _AudioPlaybackController(this.request);
  final AudioPage request;
  bool _closed = false;
  Future<void>? _closing;
  VoidCallback? onStop;

  void _update(VoidCallback action) {
    if (_closed) return;
    action();
    notifyListeners();
  }

  /// 听书语速范围。滑条按 0.1 一档。
  ///
  /// 上限之所以能到 3.0：变速走的是 native/audio_tempo 里移植的 YAE atempo，
  /// 其接受范围是 0.5–100（`sp_atempo.c` 的 YAE_ATEMPO_MIN/MAX），不是 ffmpeg
  /// 原版那种单级 0.5–2。
  static const minRate = 0.5;
  static const maxRate = 3.0;

  /// 偏好里存的、路由里传的倍速是否可用。
  ///
  /// 以前是拿一张固定档位表 `contains` 比对；滑条改成 0.1 步进后，1.1 / 1.6
  /// 这种值不在表里，会被判为非法而回落到 1.0 —— 所以改成范围判断。
  static bool isSupportedRate(double rate) =>
      rate.isFinite && rate >= minRate && rate <= maxRate;

  static const _defaultVoice = AudioVoice(id: '0', label: '默认音色');

  late String _bookId;
  late String _title;
  late String _cover;
  late List<Chapter> _chapters;
  late int _index;
  late final AudioHistory _history;
  int _settingsGeneration = 0;
  Future<void> _settingsReady = Future<void>.value();
  final _subscriptions = <StreamSubscription<dynamic>>[];
  final _listenTime = Stopwatch();
  Future<void> _releases = Future<void>.value();
  NativePlayer? _player;
  int? _activeIndex;
  bool _hasPlayed = false;
  int _generation = 0;
  int _seekGeneration = 0;
  Completer<void>? _trackCancellation;
  static const _trackRetryAttempts = 3;
  static const _trackRetryDelay = Duration(milliseconds: 200);
  static const _trackRequestTimeout = Duration(seconds: 8);
  static const _trackRecoveryDelay = Duration(seconds: 30);
  Timer? _trackRecoveryTimer;
  Completer<void>? _trackRecoveryCancellation;
  bool _subtitlesRecoveryPending = false;
  bool _timeTrackRecoveryPending = false;
  Timer? _saveTimer;

  /// 上次定时持久化时的播放位置；位置没显著前进就跳过写盘，减少 IO。
  Duration _lastPersistedPosition = Duration.zero;
  // 小米公平运行内存 KILL 广播的刷盘注销函数，见 reader_page.dart。
  VoidCallback? _unregisterFairMemoryFlush;
  bool _appActive = true;
  bool _loading = true;
  bool _wantPlay = true;
  bool _completed = false;
  bool _autoAdvance = true;
  String? _error;
  String _toneId = '0';
  String _requestedToneId = '0';
  double _rate = 1;
  // Position ticks (~5Hz) rebuild progress/read-along listeners, not the page.
  final ValueNotifier<Duration> _position = ValueNotifier(Duration.zero);
  final ValueNotifier<double?> _seekPreview = ValueNotifier(null);
  Duration _duration = Duration.zero;
  List<AudioVoice> _voices = const [_defaultVoice];
  AudioVoice? _restoredLocalVoice;
  AudioExtras _extras = const AudioExtras();
  // A selected version's family is known before its decorations arrive.
  bool? _versionHasFixedTone;
  SubtitleTrack _subtitles = SubtitleTrack.empty;

  /// 当前字幕轨是否由本地估算生成（服务端没有文稿时的兜底）。
  bool _subtitlesEstimated = false;

  /// 听书 → 正文的同步映射（官方 AudioTimePoint）。驱动阅读页的朗读高亮。
  ///
  /// 没有映射时是空的，此时高亮退回字幕插值那套；两者都没有就不高亮——
  /// 猜一个位置比不高亮更糟。
  AudioTimeTrack _timeTrack = AudioTimeTrack.empty;

  /// 本章的时间点请求是否已经有终态（成功、明确空轨或有限重试耗尽）。
  ///
  /// 页面要区分「还在拉取」和「拉完了但没有时间轴」：前者不该闪烁地露出
  /// 入口，后者该把入口永久藏掉。空轨本身分不出这两种状态，所以单独记。
  bool _timeTrackReady = false;

  // Modal routes rebuild independently of the player page. See
  // .agents/notes/implemented/bug-fix/2026-09-16-cross-review-boundaries.md.
  final _readAlong = ValueNotifier<_ReadAlongSnapshot>((
    chapterTitle: '',
    track: SubtitleTrack.empty,
    position: Duration.zero,
    duration: Duration.zero,
    timeTrackReady: false,
    textItemId: '',
    novelItemId: '',
    novelChapterTitle: '',
  ));
  final _moreState = ValueNotifier<_MoreSnapshot>((
    loading: true,
    autoAdvance: true,
    sleepMinutes: null,
    sleepAtChapterEnd: false,
  ));
  Timer? _sleepTimer;
  Duration? _sleepRemaining;

  /// 睡眠定时选的是「听完本章」而不是分钟档（官方 `cip`）。
  bool _sleepAtChapterEnd = false;

  /// 跳过片头/片尾（按书，打开章节时读入）。
  AudioSkipPoints _skipPoints = AudioSkipPoints.none;

  /// 片尾跳过的重入闸：一次播放只允许触发一次完成。
  bool _skipOutroFired = false;

  /// 本章「完成」事件的一次性闸：片尾跳过与原生 completed 两个事件源可能
  /// 在同一章各触发一次，连播分支又不设 `_completed`，用独立标志挡住第二次。
  bool _completionHandled = false;

  /// 本章是否因为 NO_THIS_TONE 换过音色（决定错误文案是否带「已为你换用」）。
  bool _toneSwitchedForChapter = false;
  bool _inShelf = false;
  bool _switchingVersion = false;
  _NextAudioChapter? _nextAudio;

  /// 章节 source 缓存：同一章+音色只打一次网络，pending 请求自动合并。
  /// 见 [AudioSourceCache]。
  late final AudioSourceCache _sourceCache;

  /// 当前章已解析的 source 与正在使用的候选地址。传输失败时先在候选之间
  /// 轮换，候选耗尽后才刷新元数据，避免问题 WiFi 下反复拿到同一个坏地址。
  AudioSource? _activeAudioSource;
  int _activeCandidateIndex = 0;
  String? _lastForegroundSignature;
  DateTime? _lastForegroundSyncAt;
  bool _foregroundStopped = false;
  static const _foregroundProgressSyncInterval = Duration(seconds: 10);
  Timer? _bufferingWatchdog;
  DateTime? _lastBufferingRecoveryAt;
  static const _bufferingWatchdogDelay = Duration(seconds: 15);
  static const _bufferingRecoveryCooldown = Duration(minutes: 1);
  static const _bufferingDownloadTimeout = Duration(seconds: 75);
  static const _bufferingDownloadPollInterval = Duration(seconds: 2);
  static const _bufferingNetworkProbeTimeout = Duration(seconds: 5);
  static const _bufferingDownloadEnqueueTimeout = Duration(seconds: 10);
  Completer<void>? _bufferingRecoveryCancellation;
  final Set<String> _bufferingDownloadAttempted = <String>{};

  /// 网络切换/传输失败的重建状态。和短剧播放页同口径：只在链路签名
  /// 真变化时重置原生路由；重建期间只吞掉发起那一代及其之前的迟到错误。
  StreamSubscription<List<ConnectivityResult>>? _connectivitySub;
  List<ConnectivityResult>? _lastConnectivity;
  bool _networkSwitchPending = false;
  DateTime? _lastNetworkStateResetAt;
  static const _networkStateResetDebounce = Duration(seconds: 1);
  bool _networkRecoveryRunning = false;
  int? _networkRecoveryGeneration;
  int _networkRecoveriesLeft = 2;
  DateTime? _networkRecoveryWindowStart;
  DateTime? _lastNetworkRecoveryAt;
  static const _networkRecoveryWindow = Duration(seconds: 45);
  static const _networkRecoveryCooldown = Duration(seconds: 6);

  bool _automaticTone = true;
  int? _lateToneLookupGeneration;
  Timer? _sleepTimerTick;

  void _discardNextAudio() {
    final next = _nextAudio;
    _nextAudio = null;
    if (next != null) unawaited(next.dispose());
  }

  void _setAutoAdvance(bool enabled) {
    _update(() => _autoAdvance = enabled);
    if (enabled) {
      _syncListenClock();
    } else {
      _discardNextAudio();
    }
    _publishMoreState();
    unawaited(_persistProgress());
  }

  /// 剩余这么多时开始预加载下一章：够把地址、媒体头和开头几秒缓冲好，
  /// 又不会早到让签名 URL 在预加载的播放器里过期。
  ///
  /// 听书章节比视频短剧长得多（通常几分钟到几十分钟），所以用 60 秒——
  /// 短剧是 30 秒。
  static const _warmNextLead = Duration(seconds: 60);

  /// 总时长未知时（比如源没报 duration、native 还没解出时长），保守地
  /// 等到播放了 10 秒再预加载。比原来的 1 秒宽松一些，避免 URL 很早挂起；
  /// 比「到尾部再预加载」保守，因为没有 duration 算不出尾部。
  static const _earliestPrefetchAfter = Duration(seconds: 10);

  void _prefetchNextAudioChapter() {
    if (request.sourceLoader != null ||
        !_autoAdvance ||
        _sleepAtChapterEnd ||
        _index + 1 >= _chapters.length ||
        _nextAudio != null) {
      return;
    }
    // 尾部预热：只在进入尾部窗口时才预加载。duration 已知时按剩余时间算；
    // duration 未知时兜底等到已播放 10 秒再动（避免 URL 过期）。
    if (_duration > Duration.zero) {
      final remaining = _duration - _position.value;
      if (remaining > _warmNextLead) return;
    } else {
      if (_position.value < _earliestPrefetchAfter) return;
    }
    final itemId = _chapters[_index + 1].itemId;
    final toneId = _automaticTone ? '0' : _requestedToneId;
    final next = _NextAudioChapter(itemId, toneId);
    _nextAudio = next;
    next.ready = _prepareNextAudio(next);
  }

  Future<AudioSource?> _prepareNextAudio(_NextAudioChapter next) async {
    try {
      final source = await _loadSourceWithRetry(next.itemId, next.toneId);
      if (next.cancelled) return null;
      _validateAudioSource(source, next.itemId);
      if (next.cancelled) return null;
      final player = next.player =
          request.playerFactory?.call() ?? NativePlayer(audioOnly: true);
      await player.create(source.url, source.keyHex);
      if (player.lastError != null || next.cancelled) {
        await next.dispose();
        return null;
      }
      return source;
    } catch (_) {
      await next.dispose();
      return null;
    }
  }

  /// Resolves the listening-page decorations. See [AudioExtras].
  Future<AudioExtras> _loadExtras(ValueChanged<AudioToneSet>? onTones) {
    final loader = request.extrasLoader;
    if (loader != null) return loader(_bookId);
    if (request.sourceLoader != null ||
        request.voicesLoader != null ||
        request.playerFactory != null) {
      return Future.value(const AudioExtras());
    }
    return _defaultAudioExtras(_bookId, onTones: onTones);
  }

  /// Resolves 边听边读 subtitles. A book without generated speech text answers
  /// with an empty track; transient API failures still propagate to the retry
  /// owner here.
  Future<SubtitleTrack> _loadSubtitles(
    String itemId,
    String toneId, {
    Future<void>? cancel,
  }) {
    final loader = request.subtitleLoader;
    if (loader != null) return loader(itemId, toneId);
    if (request.sourceLoader != null || request.playerFactory != null) {
      return Future.value(SubtitleTrack.empty);
    }
    return ApiClient.instance.chapterTimeline(
      itemId,
      toneId: toneId,
      cancel: cancel,
      timeout: _trackRequestTimeout,
    );
  }

  /// Resolves the 听书 → 正文 mapping that drives listen-along highlighting.
  ///
  /// Same shape as [_loadSubtitles]: empty means the book has no generated
  /// timeline for this tone, while transient failures propagate.
  Future<AudioTimeTrack> _loadTimePoints(
    String itemId,
    String toneId, {
    Future<void>? cancel,
  }) {
    final loader = request.timePointLoader;
    if (loader != null) return loader(itemId, toneId);
    if (request.sourceLoader != null || request.playerFactory != null) {
      return Future.value(AudioTimeTrack.empty);
    }
    return ApiClient.instance.chapterTimePoints(
      _bookId,
      itemId,
      toneId: toneId,
      // 真人时间点先取 2；明确不支持或缺原著映射由 ApiClient 回落到 3，
      // 瞬态失败交给本控制器有限重试。
      reqType: _mode == 'narrator' ? 2 : 3,
      cancel: cancel,
      timeout: _trackRequestTimeout,
    );
  }

  bool _current(int generation, [NativePlayer? player]) =>
      !_closed &&
      generation == _generation &&
      (player == null || identical(player, _player));

  void _cancelTrackRequests() {
    final cancellation = _trackCancellation;
    if (cancellation != null && !cancellation.isCompleted) {
      cancellation.complete();
    }
  }

  bool _isTransientTrackFailure(Object error) =>
      error is TimeoutException ||
      error is FormatException ||
      isTransientNetworkFailure(error);

  Future<void> _waitForTrackRetry(Future<void> cancel, int failedAttempt) =>
      Future.any<void>([
        Future<void>.delayed(_trackRetryDelay * (failedAttempt + 1)),
        cancel,
      ]);

  bool get _ready =>
      !_closed && !_loading && _error == null && (_player?.isCreated ?? false);

  final String _mediaOwner = NativePlayer.allocateRemoteOwner();

  void start() {
    WidgetsBinding.instance.addObserver(this);
    final changes =
        request.connectivityChanges ?? Connectivity().onConnectivityChanged;
    _connectivitySub = changes.listen(
      _onConnectivityChanged,
      onError: (Object _) {},
    );
    // 小米公平运行内存：KILL 广播到达时刷一次听书进度，避免被杀丢进度。
    _unregisterFairMemoryFlush = FairMemoryService.instance
        .registerFlushHandler(_persistProgress);
    NativePlayer.setRemoteCommandHandler(
      owner: _mediaOwner,
      onSetting: (property, value) async {
        final player = _player;
        final generation = _generation;
        if (player == null) throw StateError('No player');
        if (property == 'Volume') {
          await player.setVolume(value);
        } else {
          await player.setRate(value);
        }
        if (!_current(generation, player)) throw StateError('Stale player');
        if (property == 'Rate') _update(() => _rate = value);
        return value;
      },
      onSeek: (ms) => unawaited(_seekTo(Duration(milliseconds: ms))),
      onAction: _handleRemoteAction,
      onBecomingNoisy: _handleBecomingNoisy,
    );
    unawaited(AudioPreferences.instance.load());
    AudioPreferences.instance.backgroundPlayback.addListener(
      _preferencesChanged,
    );
    AudioPreferences.instance.defaultVoice.addListener(_defaultVoiceChanged);
    _history = AudioHistory(request.historyStore ?? LibraryStore.instance);
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    _appActive = lifecycle == null || lifecycle == AppLifecycleState.resumed;
    _bookId = request.bookId;
    _title = request.title;
    _cover = request.cover;
    _chapters = request.chapters;
    _index = _chapters.isEmpty
        ? 0
        : request.startIndex.clamp(0, _chapters.length - 1);
    // source 缓存：把 _fetchSource（或注入的 sourceLoader）包进 AudioSourceCache，
    // 同一章+音色只打一次网络，TTL 内反复命中；pending 自动合并。
    _sourceCache = AudioSourceCache(
      loader: (itemId, toneId) async {
        final custom = request.sourceLoader;
        return await (custom == null
            ? _fetchSource(_bookId, itemId, toneId)
            : custom(
                itemId,
                toneId: toneId,
              ).timeout(const Duration(seconds: 30)));
      },
    );
    _settingsReady = _prepareSettings();
    // 跳过片头/片尾按书存：这里预热一次，绝不放进开章关键路径——
    // 读盘一旦挂住，_loading 会一直为真，转圈动画会让页面永远不收敛。
    unawaited(AudioPreferences.instance.ensureSkipPoints(_bookId));
    if (_chapters.isEmpty) {
      _loading = false;
    } else {
      unawaited(
        _openChapter(
          _index,
          restoreHistory: true,
          autoplay: request.autoplay,
          position: request.startPosition,
          paragraph: request.startParagraph,
          fraction: request.startFraction,
        ),
      );
    }
  }

  Future<void> _prepareSettings({String? forceToneId}) async {
    final generation = ++_settingsGeneration;
    final history = _history.load(_bookId).catchError((Object _) => null);
    final voices = () async {
      try {
        return await (request.voicesLoader?.call() ??
                ApiClient.instance.audioVoices(_bookId))
            .timeout(const Duration(seconds: 8));
      } catch (_) {
        return <AudioVoice>[_defaultVoice];
      }
    }();
    final extras = _loadExtrasSafely((tones) {
      if (_closed || generation != _settingsGeneration || tones.isEmpty) return;
      _applyExtras(
        AudioExtras(
          tones: tones,
          related: _extras.related,
          detail: _extras.detail,
        ),
      );
    });
    AudioExtras? readyExtras;
    unawaited(extras.then((value) => readyExtras = value));
    final saved = await history;
    final available = await voices;
    if (_closed || generation != _settingsGeneration) return;
    final byId = <String, AudioVoice>{'0': _defaultVoice};
    for (final voice in available) {
      if (voice.id.trim().isNotEmpty && voice.label.trim().isNotEmpty) {
        byId[voice.id] = voice;
      }
    }
    final savedTone = saved?['requestedToneId'] ?? saved?['toneId'];
    final savedRate = saved?['rate'];
    final initialTone = request.initialToneId?.trim();
    // Downloaded audio proves the saved voice is playable even when voice
    // discovery is offline. Otherwise give decorations a bounded chance to
    // resolve it before falling back to the default voice.
    var savedToneDownloaded = false;
    AudioExtras? resolved;
    if ((initialTone == null || initialTone.isEmpty) &&
        savedTone is String &&
        savedTone.trim().isNotEmpty &&
        !byId.containsKey(savedTone)) {
      if (generation == 1 && _chapters.isNotEmpty) {
        savedToneDownloaded =
            await _localSource(_chapters[_index].itemId, savedTone) != null;
        if (_closed || generation != _settingsGeneration) return;
        if (savedToneDownloaded) {
          byId[savedTone] = AudioVoice(id: savedTone, label: '已保存音色');
        }
      }
      if (!savedToneDownloaded) {
        try {
          resolved = await extras.timeout(const Duration(seconds: 3));
        } catch (_) {
          resolved = null;
        }
        if (_closed || generation != _settingsGeneration) return;
        if (resolved != null) _mergeToneVoices(resolved, byId);
      }
    }
    // Voice metadata that is already available can guide the first chapter.
    // A slow decorations request must not delay a playable default source.
    if (resolved == null && readyExtras != null) {
      resolved = readyExtras;
      _mergeToneVoices(resolved!, byId);
    }
    _update(() {
      if (resolved != null) _extras = resolved;
      _voices = List.unmodifiable(byId.values);
      _restoredLocalVoice = savedToneDownloaded ? byId[savedTone] : null;
      if (generation == 1) {
        if (savedTone is String && byId.containsKey(savedTone)) {
          _automaticTone = saved?['automaticTone'] == true || savedTone == '0';
          _toneId = _requestedToneId = savedTone;
        }
        if (initialTone != null && initialTone.isNotEmpty) {
          _toneId = _requestedToneId = initialTone;
          _automaticTone = initialTone == '0';
        }
        if (savedRate is num && isSupportedRate(savedRate.toDouble())) {
          _rate = savedRate.toDouble();
        }
        final initialRate = request.initialRate;
        if (initialRate != null && isSupportedRate(initialRate)) {
          _rate = initialRate;
        }
      }
      if (forceToneId != null && forceToneId.isNotEmpty) {
        _toneId = _requestedToneId = forceToneId;
        _automaticTone = forceToneId == '0';
      }
      if (saved?['autoAdvance'] case final bool enabled) {
        _autoAdvance = enabled;
      }
      // 是否已在书架以本地收藏库为准；收藏库不可用时退回历史里的旧字段，
      // 以免没有 Hive 的环境丢掉标记。
      _inShelf = _resolveShelf(saved);
    });
    _publishMoreState();
    unawaited(_publishExtras(extras, generation));
  }

  Future<AudioExtras> _loadExtrasSafely([
    ValueChanged<AudioToneSet>? onTones,
  ]) async {
    try {
      return await _loadExtras(onTones).timeout(const Duration(seconds: 10));
    } catch (_) {
      return const AudioExtras();
    }
  }

  /// Mirrors the upstream tone list as-is: same names, same order. Two
  /// different tones may share a display name (the official panel shows them
  /// as two cards distinguished by their description); the ids stay distinct.
  List<AudioTone> _uniqueTones(List<AudioTone> tones) {
    final seen = <String>{};
    final out = <AudioTone>[];
    for (final tone in tones) {
      if (!seen.add('${tone.id}\u0000${tone.title}')) continue;
      out.add(tone);
    }
    return out;
  }

  void _mergeToneVoices(AudioExtras loaded, Map<String, AudioVoice> byId) {
    // Real tone names beat the CSV fallback's placeholder labels. 真人讲书
    // narrators only arrive here; their ids were resolved exactly by
    // AudioToneSet.fromPayload, which drops any unresolved narrator.
    final tones = _uniqueTones([
      ...loaded.tones.ttsTones,
      ...loaded.tones.narratorTones,
    ]);
    final labels = <String, String>{
      for (final voice in byId.values) voice.label: voice.id,
    };
    for (final tone in tones) {
      final id = tone.id.trim();
      final title = tone.title.trim();
      if (id.isEmpty || title.isEmpty) continue;
      var label = title;
      if (labels.containsKey(label) && labels[label] != id) {
        label = '$title（$id）';
        var bump = 2;
        while (labels.containsKey(label) && labels[label] != id) {
          label = '$title（$id·${bump++})';
        }
      }
      labels[label] = id;
      byId[id] = AudioVoice(id: id, label: label);
    }
  }

  Future<void> _publishExtras(
    Future<AudioExtras> extras, [
    int? generation,
  ]) async {
    AudioExtras loaded;
    try {
      loaded = await extras;
    } catch (_) {
      loaded = const AudioExtras();
    }
    if (_closed) return;
    if (generation != null && generation != _settingsGeneration) return;
    _applyExtras(
      AudioExtras(
        tones: loaded.tones.isEmpty ? _extras.tones : loaded.tones,
        related: loaded.related,
        detail: loaded.detail,
      ),
    );
  }

  List<String> get _preferredToneIds => _hasFixedTone
      ? const []
      : _extras.tones
            .listeningTones(AudioPreferences.instance.defaultVoice.value)
            .map((tone) => tone.id)
            .toList();

  void _defaultVoiceChanged() {
    if (_closed || !_automaticTone) return;
    _discardNextAudio();
    _syncListenClock();
  }

  void _applyExtras(AudioExtras loaded) {
    final previous = _preferredToneIds;
    final byId = <String, AudioVoice>{
      for (final voice in _voices) voice.id: voice,
    };
    _mergeToneVoices(loaded, byId);
    _update(() {
      _extras = loaded;
      _voices = List.unmodifiable(byId.values);
    });
    if (!listEquals(previous, _preferredToneIds)) {
      _discardNextAudio();
      _syncListenClock();
    }
  }

  Future<void> _applyLateAutomaticTone(NativePlayer player) async {
    final generation = _generation;
    if (_lateToneLookupGeneration != generation ||
        !_automaticTone ||
        !_appActive ||
        !_wantPlay ||
        _loading ||
        _completed ||
        _activeIndex != _index ||
        !player.playing ||
        _preferredToneIds.isEmpty) {
      return;
    }
    _lateToneLookupGeneration = null;
    if (_preferredToneIds.contains(_toneId)) return;

    final index = _index;
    final itemId = _chapters[index].itemId;
    try {
      final source = await _loadSourceWithRetry(itemId, '0');
      if (!_current(generation, player) ||
          !_automaticTone ||
          !_appActive ||
          !_wantPlay ||
          _completed ||
          !_preferredToneIds.contains(source.toneId)) {
        return;
      }
      _validateAudioSource(source, itemId);
      await _openChapter(
        index,
        position: player.position,
        resolvedSource: source,
      );
    } catch (_) {
      // A failed source lookup leaves the current chapter playing.
    }
  }

  void _syncForeground({bool seeked = false}) {
    if (_closed || _index < 0 || _index >= _chapters.length) return;
    if (!AudioPreferences.instance.backgroundPlayback.value) {
      _lastForegroundSignature = null;
      _lastForegroundSyncAt = null;
      // 开关关闭时每 5s 心跳都会走到这里；只在状态翻转时 stop 一次，避免
      // 每分钟十几次无谓的平台 stopService 调用。
      if (!_foregroundStopped) {
        _foregroundStopped = true;
        unawaited(NativePlayer.stopListenForeground());
      }
      return;
    }
    _foregroundStopped = false;
    final player = _player;
    // 通知展示真实出声状态；WakeLock 只看用户意图。切章/缓冲时 isPlaying=false，
    // 但 playIntent=true，服务必须继续持有 CPU，否则取源协程会被 Doze 冻结。
    final playIntent = _wantPlay && !_completed;
    final isPlaying = (player?.playing ?? false) && playIntent && !_loading;
    // 系统媒体卡片按 position + elapsed * speed 外推进度；只有在状态真正
    // 变化、显式 seek 或距上次同步超过 10 秒时才重建通知，否则每 5 秒的
    // 落盘心跳也会白白 startForegroundService 一次。
    final signature = <String>[
      _mediaOwner,
      _title,
      _chapters[_index].itemId,
      _chapters[_index].title,
      _cover,
      '$isPlaying',
      '$playIntent',
      '${player?.playerId ?? 0}',
      '${_duration.inMilliseconds}',
      '$_rate',
      '${_index > 0}',
      '${_index < _chapters.length - 1}',
    ].join('|');
    final now = DateTime.now();
    if (!seeked &&
        signature == _lastForegroundSignature &&
        _lastForegroundSyncAt != null &&
        now.difference(_lastForegroundSyncAt!) <
            _foregroundProgressSyncInterval) {
      return;
    }
    _lastForegroundSignature = signature;
    _lastForegroundSyncAt = now;
    unawaited(
      NativePlayer.startListenForeground(
        title: _title,
        episode: _chapters[_index].title,
        chapterId: _chapters[_index].itemId,
        // 通知大图 / 媒体卡封面用的是当前书籍封面，不是应用图标。
        coverUrl: _cover,
        playing: isPlaying,
        playingIntent: playIntent,
        hasPrev: _index > 0,
        hasNext: _index < _chapters.length - 1,
        // 位置 + 倍速交给系统外推，媒体卡片的进度条才会动；总时长是两侧时间的来源。
        positionMs: player?.position.inMilliseconds ?? 0,
        durationMs: _duration.inMilliseconds,
        speed: _rate,
      ),
    );
    unawaited(_maybeRequestBatteryExemption());
  }

  /// 息屏听书需要电池优化豁免（Doze 断网防不了，见
  /// [NativePlayer.requestIgnoreBatteryOptimizations]）。只在应用前台弹系统
  /// 对话框——息屏时弹的对话框用户看不到。
  ///
  /// 每次起播最多提示一次；用户拒绝后再次打开「后台听书与保活」开关会
  /// [force] 重新检查并提示，避免一次拒绝就把整个进程锁死。30 分钟冷却
  /// 只作用于普通起播，防止反复进播放页时连续弹窗。
  static DateTime? _lastBatteryExemptionPromptAt;
  static const _batteryExemptionPromptCooldown = Duration(minutes: 30);
  bool _batteryExemptionPromptedThisSession = false;
  bool? _lastBackgroundPlaybackEnabled;

  Future<void> _maybeRequestBatteryExemption({bool force = false}) async {
    if (_closed || !_appActive) return;
    if (!AudioPreferences.instance.backgroundPlayback.value) return;
    if (!force) {
      if (_batteryExemptionPromptedThisSession) return;
      final last = _lastBatteryExemptionPromptAt;
      if (last != null &&
          DateTime.now().difference(last) < _batteryExemptionPromptCooldown) {
        return;
      }
    }
    _batteryExemptionPromptedThisSession = true;
    final exempted = await NativePlayer.isIgnoringBatteryOptimizations();
    if (exempted || _closed || !_appActive) return;
    final requested = await NativePlayer.requestIgnoreBatteryOptimizations();
    // 只有真的发出了请求才消耗 30 分钟冷却；拉起失败时不该白等一次冷却。
    if (requested) {
      _lastBatteryExemptionPromptAt = DateTime.now();
    }
  }

  void _handleRemoteAction(String action) {
    if (_closed) return;
    switch (action) {
      case 'interruptionResume':
      case 'play':
        // 焦点暂停后 _wantPlay 已回落，这里必须能真正恢复；_wantPlay 仍为
        // true 但没出声（缓冲/早期焦点事件）时直接重发 play，不能 toggle 成暂停。
        if (_wantPlay) {
          final player = _player;
          if (player != null && !player.playing) {
            unawaited(_play(player, _generation));
          }
        } else {
          unawaited(_togglePlayback());
        }
      case 'interruptionPause':
        unawaited(_pauseForOtherMedia(forInterruption: true));
      case 'pause':
        unawaited(_pauseForOtherMedia());
      case 'playPause':
        unawaited(_togglePlayback());
      case 'prev':
        unawaited(_switchChapter(_index - 1));
      case 'next':
        unawaited(_switchChapter(_index + 1));
      case 'stop':
        if (onStop case final stop?) {
          stop();
        } else {
          unawaited(close());
        }
    }
  }

  void _handleBecomingNoisy() {
    unawaited(_pauseForOtherMedia());
  }

  Future<void> _pauseForOtherMedia({bool forInterruption = false}) async {
    if (_closed) return;
    _cancelTrackRecovery(this);
    if (!_wantPlay) return;
    _update(() => _wantPlay = false);
    _listenTime.stop();
    final player = _player;
    if (player != null && player.isCreated) {
      await _pause(player, _generation, forInterruption: forInterruption);
    }
    _syncForeground();
  }

  void _preferencesChanged() {
    if (_closed) return;
    final enabled = AudioPreferences.instance.backgroundPlayback.value;
    final wasEnabled = _lastBackgroundPlaybackEnabled;
    _lastBackgroundPlaybackEnabled = enabled;
    if (!_appActive && !enabled) {
      unawaited(_pauseForOtherMedia());
    }
    _syncForeground();
    // 只有 false → true 的边沿才算「用户重新打开」；同值通知不该反复弹窗。
    if (enabled && wasEnabled == false) {
      unawaited(_maybeRequestBatteryExemption(force: true));
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_closed) return;
    _appActive = state == AppLifecycleState.resumed;
    if (!_appActive) {
      // 切换到后台或锁屏时立即持久化当前进度，防止后续被系统杀后台导致进度丢失。
      unawaited(_persistProgress());
      // 若后台听书开关关闭，切后台自动暂停播放并移除前台通知。
      if (!AudioPreferences.instance.backgroundPlayback.value) {
        if (_wantPlay) {
          unawaited(_pauseForOtherMedia());
          unawaited(NativePlayer.stopListenForeground());
        }
      }
    } else {
      // 回前台立即重建可能已被 stop 的通知/前台服务，不等下一个 5s tick。
      _syncForeground();
    }
    _syncListenClock();
    if (!_closed) _update(() {});
  }

  /// 换到 [target] 章。Android 复用当前播放器原地换源，避免释放+新建的
  /// 取源空档。
  Future<void> _chapterSwitches = Future<void>.value();

  Future<void> _switchChapter(int target, {int? expectedGeneration}) {
    final operation = _chapterSwitches.then((_) async {
      if (expectedGeneration != null && !_current(expectedGeneration)) return;
      await _switchChapterNow(target);
    });
    _chapterSwitches = operation.catchError((Object _) {});
    return operation;
  }

  Future<void> _switchChapterNow(int target) async {
    if (_closed || target < 0 || target >= _chapters.length) return;
    if (target == _index) return;
    // 用户主动切章是一次新会话，旧的自动恢复预算不应继续压着。
    _resetNetworkRecoveryBudget();
    final player = _player;
    // Android 前台/后台都复用同一 ExoPlayer 原地换源：省掉释放+新建的取源
    // 空档，连播不再每集白屏等流。
    if (player != null && player.isCreated) {
      await _advanceInPlace(target);
      return;
    }
    await _openChapter(target);
  }

  /// 复用同一播放器原地换章：调 NativePlayer.reopen 换 media source，避免
  /// 释放+新建的取源空档。
  ///
  /// 但如果预加载正好是目标章节，就放弃原地 reopen、交给 [_openChapter]：
  /// 预加载已经提前完成了 source 拉取 + native create，直接复用那个 player
  /// 比 reopen 还要快（reopen 仍要走一遍取源和 native 换源调用）。
  Future<void> _advanceInPlace(int target) async {
    _cancelBufferingRecovery();
    final player = _player;
    if (player == null || !player.isCreated) {
      await _openChapter(target);
      return;
    }
    final itemId = _chapters[target].itemId;
    final lookupTone = _automaticTone ? '0' : _requestedToneId;
    final next = _nextAudio;
    if (next != null &&
        next.itemId == itemId &&
        next.toneId == lookupTone &&
        !next.cancelled) {
      await _openChapter(target);
      return;
    }
    _update(() {
      _wantPlay =
          _appActive || AudioPreferences.instance.backgroundPlayback.value;
    });
    _discardNextAudio();
    final generation = ++_generation;
    _resetTrackRecovery(this);
    _cancelTrackRequests();
    final trackCancellation = Completer<void>();
    _trackCancellation = trackCancellation;
    final trackCancelled = trackCancellation.future;
    ++_seekGeneration;
    _saveTimer?.cancel();
    _listenTime.stop();
    unawaited(_persistProgress());
    final subscriptions = List.of(_subscriptions);
    _subscriptions.clear();
    await Future.wait([for (final sub in subscriptions) sub.cancel()]);
    if (!_current(generation, player)) return;
    _update(() {
      _index = target;
      _loading = true;
      _error = null;
      _completed = false;
      _position.value = Duration.zero;
      _duration = Duration.zero;
      _seekPreview.value = null;
      _subtitles = SubtitleTrack.empty;
      _subtitlesEstimated = false;
      _timeTrack = AudioTimeTrack.empty;
      _timeTrackReady = false;
      _skipOutroFired = false;
      _toneSwitchedForChapter = false;
      _completionHandled = false;
    });
    _publishReadAlong();
    _publishMoreState();
    try {
      final itemId = _chapters[target].itemId;
      final lookupTone = _automaticTone ? '0' : _requestedToneId;
      final source = await _loadSourceWithRetry(itemId, lookupTone);
      if (!_current(generation, player)) return;
      _validateAudioSource(source, itemId);
      _activeAudioSource = source;
      _activeCandidateIndex = source.candidateIndex;
      _toneSwitchedForChapter =
          lookupTone != '0' && source.toneId != lookupTone;
      await player.reopen(source.url, source.keyHex);
      if (!_current(generation, player)) return;
      if (player.lastError case final Object error) throw error;
      _subscribe(player, generation);
      await player.setRate(_rate);
      if (!_current(generation, player)) return;
      final duration = player.duration > Duration.zero
          ? player.duration
          : (source.duration ?? Duration.zero);
      _skipPoints = AudioSkipPoints(
        introSeconds: AudioPreferences.instance.skipIntroSeconds(_bookId),
        outroSeconds: AudioPreferences.instance.skipOutroSeconds(_bookId),
      );
      final intro = _skipPoints.introSeek(duration);
      if (intro != null) {
        await player.seek(intro);
        if (!_current(generation, player)) return;
      }
      _update(() {
        _activeIndex = target;
        _toneId = source.toneId;
        _duration = duration;
        _position.value = _boundedPosition(player.position, duration);
        _loading = false;
      });
      _publishReadAlong();
      _publishMoreState();
      unawaited(
        _refreshSubtitles(generation, itemId, source.toneId, trackCancelled),
      );
      unawaited(
        _refreshTimePoints(generation, itemId, source.toneId, trackCancelled),
      );
      if (_wantPlay) await _play(player, generation);
      if (!_current(generation, player)) return;
      _syncForeground();
      _saveTimer = Timer.periodic(
        const Duration(seconds: 5),
        (_) => _tickSaveTimer(player),
      );
      _syncListenClock();
    } catch (error) {
      if (_current(generation, player)) _fail(error, generation);
    }
  }

  Future<void> _openChapter(
    int index, {
    bool restoreHistory = false,
    Duration? position,
    ({int? paraIndex, int ordinal})? paragraph,
    double? fraction,
    String? toneId,
    bool autoplay = true,
    bool? completed,
    bool persistCurrent = true,
    bool refreshSource = false,
    AudioSource? resolvedSource,
  }) async {
    _cancelBufferingRecovery();
    if (_closed || index < 0 || index >= _chapters.length) return;
    _resetTrackRecovery(this);
    final generation = ++_generation;
    _cancelTrackRequests();
    final trackCancellation = Completer<void>();
    _trackCancellation = trackCancellation;
    final trackCancelled = trackCancellation.future;
    ++_seekGeneration;
    _saveTimer?.cancel();
    _listenTime.stop();
    if (persistCurrent) unawaited(_persistProgress());
    final released = _releasePlayer();
    _update(() {
      _index = index;
      _loading = true;
      _error = null;
      _completed = false;
      _position.value = position ?? Duration.zero;
      _duration = Duration.zero;
      _seekPreview.value = null;
      _subtitles = SubtitleTrack.empty;
      _subtitlesEstimated = false;
      _timeTrack = AudioTimeTrack.empty;
      _timeTrackReady = false;
      _wantPlay =
          autoplay &&
          (_appActive || AudioPreferences.instance.backgroundPlayback.value);
    });
    _publishReadAlong();
    _publishMoreState();
    NativePlayer? candidate;
    _NextAudioChapter? claimed;
    try {
      await _settingsReady;
      if (!_current(generation)) return;
      // 跨会话恢复「听完本章」：偏好已持久化，但控制器字段默认 false。
      if (!_sleepAtChapterEnd) {
        _sleepAtChapterEnd = AudioPreferences.instance.sleepAtChapterEnd;
      }
      if (toneId != null) {
        _toneId = _requestedToneId = toneId;
        _automaticTone = toneId == '0';
      }
      _skipOutroFired = false;
      _toneSwitchedForChapter = false;
      _completionHandled = false;
      Map<String, dynamic>? saved;
      if (restoreHistory) {
        try {
          saved = await _history.load(_bookId);
        } catch (_) {
          // Listening can still start when local storage is unavailable.
        }
      }
      if (!_current(generation)) return;
      final sameChapter = resumeAudioChapterIndex(saved, _chapters) == index;
      final resume =
          position ??
          (sameChapter ? _savedDuration(saved?['position']) : Duration.zero);
      final savedDuration = sameChapter
          ? _savedDuration(saved?['duration'])
          : Duration.zero;
      // A position handed in from outside is a deliberate start point, not a
      // resume: the chapter's saved "played to the end" state must not turn it
      // into a replay-from-zero or a skip to the next chapter.
      // A start position handed in from outside is a deliberate new start, not
      // a resume: a chapter saved as "played to the end" must not turn it into
      // a replay-from-zero on the next play tap, nor skip to the next chapter.
      final wasCompleted =
          completed ??
          (position == null && sameChapter && saved?['completed'] == true);
      final itemId = _chapters[index].itemId;
      final lookupTone = _automaticTone ? '0' : _requestedToneId;
      if (lookupTone == '0' && !_hasFixedTone && _preferredToneIds.isEmpty) {
        _lateToneLookupGeneration = generation;
      }
      final next = _nextAudio;
      if (resolvedSource == null &&
          !refreshSource &&
          next != null &&
          next.itemId == itemId &&
          next.toneId == lookupTone) {
        claimed = next;
        _nextAudio = null;
      } else if (resolvedSource == null) {
        _discardNextAudio();
      }
      final claimedReady = claimed?.ready;
      final claimedForTimeout = claimed;
      final prepared = claimedReady == null
          ? null
          : await claimedReady.timeout(
              const Duration(seconds: 2),
              onTimeout: () {
                // A prefetch still inside native create() must not hold the
                // chapter switch to the full create timeout. Discard it and
                // take the normal source path instead.
                unawaited(claimedForTimeout?.dispose());
                return null;
              },
            );
      if (!_current(generation)) return;
      final warmedPlayer = claimed?.player;
      final reuse =
          prepared != null &&
          warmedPlayer != null &&
          warmedPlayer.lastError == null;
      final source =
          resolvedSource ??
          (reuse
              ? prepared
              : await _loadSourceWithRetry(
                  itemId,
                  lookupTone,
                  refresh: refreshSource,
                ));
      _validateAudioSource(source, itemId);
      _activeAudioSource = source;
      _activeCandidateIndex = source.candidateIndex;
      if (!_current(generation)) return;
      _toneSwitchedForChapter =
          lookupTone != '0' && source.toneId != lookupTone;
      await released;
      if (!_current(generation)) return;
      final player = candidate = reuse
          ? warmedPlayer
          : request.playerFactory?.call() ?? NativePlayer(audioOnly: true);
      if (reuse) claimed = null;
      _player = player;
      if (!reuse) {
        await player.create(source.url, source.keyHex);
      }
      if (!_current(generation, player)) {
        await player.dispose();
        return;
      }
      if (player.lastError case final Object error) throw error;
      _subscribe(player, generation);
      await player.setRate(_rate);
      if (!_current(generation, player)) return;
      final duration = player.duration > Duration.zero
          ? player.duration
          : (source.duration ?? Duration.zero) > Duration.zero
          ? source.duration!
          : savedDuration;
      // 跳过片头只对「从头开始」生效：带进来的 resume 位置是用户的真实进度，
      // 不能再被片头跳点覆盖。这里同步读缓存，不 await 读盘。
      _skipPoints = AudioSkipPoints(
        introSeconds: AudioPreferences.instance.skipIntroSeconds(_bookId),
        outroSeconds: AudioPreferences.instance.skipOutroSeconds(_bookId),
      );
      final introSeek = resume <= Duration.zero
          ? _skipPoints.introSeek(duration)
          : null;
      // 段落锚定（从本段听/从本页播放，正文没有 `<span start_time>` 的章）：
      // 阅读页算不出毫秒，把段落交给这里，用本章 /timepoints 换算起播点。
      // 拉到的轨直接喂给朗读高亮，下面的高亮刷新就不必重复请求。换算失败
      // 保持外部传入的位置（阅读页会传 Duration.zero = 从章首开始），绝不
      // 回退到历史进度——锚定请求要的正是"这一段"，不是"上次听到的地方"。
      var timeTrackReady = false;
      Duration? anchorPosition;
      if (paragraph != null && paragraph.ordinal >= 0) {
        final anchorCancellation = Completer<void>();
        final anchorTimer = Timer(
          const Duration(seconds: 8),
          anchorCancellation.complete,
        );
        try {
          final track = await _loadTimePoints(
            itemId,
            source.toneId,
            cancel: Future.any<void>([
              trackCancelled,
              anchorCancellation.future,
            ]),
          ).timeout(const Duration(seconds: 8));
          if (!_current(generation)) return;
          _timeTrack = track;
          _timeTrackReady = true;
          timeTrackReady = true;
          final ms = startMsForParagraph(
            track,
            paraIndex: paragraph.paraIndex,
            ordinal: paragraph.ordinal,
          );
          if (ms != null) anchorPosition = Duration(milliseconds: ms);
        } catch (_) {
          // 没有映射不是错误：这本书没生成过时间轴，或请求超时。
        } finally {
          anchorTimer.cancel();
          if (!anchorCancellation.isCompleted) anchorCancellation.complete();
        }
      }
      final restoredPosition =
          anchorPosition ??
          _estimatedFromFraction(fraction, duration) ??
          introSeek ??
          _boundedPosition(resume, duration);
      if (restoredPosition > Duration.zero) {
        AppLog.d(
          'audio',
          'event=seek generation=$generation '
              'position_ms=${restoredPosition.inMilliseconds}',
        );
        await player.seek(restoredPosition);
        if (!_current(generation, player)) return;
      }
      _update(() {
        _activeIndex = index;
        _toneId = source.toneId;
        _duration = duration;
        _position.value = _boundedPosition(player.position, duration);
        _completed = wasCompleted;
        if (wasCompleted) _wantPlay = false;
        _loading = false;
      });
      _publishReadAlong();
      _publishMoreState();
      // Subtitles are decoration: they arrive whenever the book has generated
      // speech text and are ignored otherwise.
      unawaited(
        _refreshSubtitles(generation, itemId, source.toneId, trackCancelled),
      );
      // 同步映射决定阅读页的朗读高亮；与字幕同时拉取，两个请求互不依赖。
      // 段落锚定已经拉过并且命中时跳过，避免同一章重复请求。
      if (!timeTrackReady) {
        unawaited(
          _refreshTimePoints(generation, itemId, source.toneId, trackCancelled),
        );
      } else {
        _publishListeningSession(playing: _player?.playing ?? false);
      }
      if (_wantPlay) await _play(player, generation);
      if (!_current(generation, player)) return;
      _syncForeground();
      _saveTimer = Timer.periodic(
        const Duration(seconds: 5),
        (_) => _tickSaveTimer(player),
      );
      _syncListenClock();
    } catch (error) {
      if (_current(generation)) {
        _fail(error, generation);
      } else {
        await candidate?.dispose();
      }
    } finally {
      await claimed?.dispose();
    }
  }

  static void _validateAudioSource(AudioSource source, String itemId) {
    final uri = Uri.tryParse(source.url);
    if (source.itemId != itemId ||
        uri == null ||
        (uri.scheme != 'file' &&
            (!const ['https', 'http'].contains(uri.scheme) ||
                uri.host.isEmpty))) {
      throw const FormatException('Invalid audio source');
    }
  }

  Future<AudioSource> _loadSourceWithRetry(
    String itemId,
    String toneId, {
    bool refresh = false,
  }) async {
    final preferred = _preferredToneIds;
    final fallback = _hasFixedTone
        ? _extras.tones.narratorTones.firstOrNull?.id
        : _firstSelectableTone();
    final candidates = <String>{
      if (toneId != '0') toneId,
      ...preferred,
      if (toneId == '0') '0',
      ?fallback,
    };
    AppLog.d('audio', 'event=source origin=network refresh=$refresh');
    ApiException? unavailable;
    for (final tone in candidates) {
      final local = await _localSource(itemId, tone);
      if (local != null) {
        AppLog.d('audio', 'event=source origin=local');
        return local;
      }
      try {
        // 网络取址走 AudioSourceCache：同一 key 只打一次网络，TTL 内命中；
        // refresh=true 时自动 invalidate 旧条目，强制新请求。
        return await _sourceCache.request(itemId, tone, refresh: refresh);
      } on ApiException catch (error) {
        if (!error.message.contains('NO_THIS_TONE')) rethrow;
        unavailable = error;
      }
    }
    throw unavailable!;
  }

  /// 默认音色与换音色回退共用同一套重试策略。每次尝试最多等 5 秒；超时、
  /// 404/403 和业务错误码（NO_THIS_TONE、审核失败）再试也是同一个结果，
  /// 只有网络中断、HTTP 408/429/5xx 值得再来一次——否则一次失败要把
  /// 等待时间成倍拉长才告诉用户。
  Future<AudioSource> _fetchSource(
    String bookId,
    String itemId,
    String toneId,
  ) => retryTransient(
    () => ApiClient.instance
        .audioSource(
          itemId,
          bookId: bookId,
          toneId: toneId,
          timeout: const Duration(seconds: 5),
        )
        .timeout(const Duration(seconds: 5)),
    shouldRetry: isTransientNetworkFailure,
  );

  /// 离线命中：当前音色下这一章已下载完成时直接用本地文件。
  ///
  /// 记录箱没就绪、记录不存在，或文件被外部删掉，都只意味着「这次不能
  /// 离线」，一律返回 null 让调用方继续走在线取流。
  Future<AudioSource?> _localSource(String itemId, String toneId) async {
    final store = request.downloadStore ?? HiveAudioDownloadStore.instance;
    if (!store.isReady) return null;
    try {
      final cached = await store.chapter(itemId, toneId: toneId);
      if (cached == null) return null;
      // 用同步探测：这一层会在 widget 测试的 fake-async 区域里跑，真异步
      // 文件 I/O 在那里永不完成（CRIT-014 同源）。
      if (!File(cached.filePath).existsSync()) return null;
      return cached.toSource();
    } catch (_) {
      return null;
    }
  }

  /// First non-default voice the page knows, for books without a default one.
  String? _firstSelectableTone() {
    for (final tone in _extras.tones.ttsTones) {
      if (tone.id.trim().isNotEmpty) return tone.id;
    }
    for (final tone in _extras.tones.narratorTones) {
      if (tone.id.trim().isNotEmpty) return tone.id;
    }
    for (final voice in _voices) {
      if (voice.id != '0' && voice.id.trim().isNotEmpty) return voice.id;
    }
    return null;
  }

  /// Loads the 边听边读 track for a chapter and publishes it if the chapter is
  /// still the active one.
  Future<void> _refreshSubtitles(
    int generation,
    String itemId,
    String toneId,
    Future<void> cancel,
  ) async {
    var track = SubtitleTrack.empty;
    var recoverableFailure = false;
    for (var attempt = 0; attempt < _trackRetryAttempts; attempt++) {
      if (!_current(generation)) return;
      try {
        track = await _loadSubtitles(itemId, toneId, cancel: cancel);
        break;
      } catch (error) {
        if (!_current(generation)) return;
        if (!_isTransientTrackFailure(error)) break;
        if (attempt + 1 == _trackRetryAttempts) {
          recoverableFailure = true;
          break;
        }
        await _waitForTrackRetry(cancel, attempt);
      }
    }
    if (!_current(generation)) return;
    var estimated = false;
    if (track.isEmpty) {
      // The server track may be genuinely unavailable or exhausted its retry
      // budget. Keep the existing local synthesis fallback either way.
      try {
        final synthesisRequest = BackendRequest();
        unawaited(cancel.then((_) => synthesisRequest.cancel()));
        final synth = await ApiClient.instance.withCancellation(
          synthesisRequest,
          () => _synthesizeSubtitles(this, itemId, generation: generation),
        );
        if (synth != null && synth.isNotEmpty) {
          track = synth;
          estimated = true;
        }
      } catch (_) {
        // Synthesis is optional decoration and must not escape this detached
        // request after the server track has reached its terminal state.
      }
    }
    if (!_current(generation)) return;
    _subtitlesRecoveryPending = recoverableFailure;
    _subtitles = track;
    _subtitlesEstimated = estimated;
    _publishReadAlong();
    _publishListeningSession(playing: _player?.playing ?? false);
    _scheduleTrackRecovery(this);
  }

  /// Loads the 听书 → 正文 mapping for a chapter and publishes it if the
  /// chapter is still the active one.
  Future<void> _refreshTimePoints(
    int generation,
    String itemId,
    String toneId,
    Future<void> cancel,
  ) async {
    var track = AudioTimeTrack.empty;
    var recoverableFailure = false;
    for (var attempt = 0; attempt < _trackRetryAttempts; attempt++) {
      if (!_current(generation)) return;
      try {
        track = await _loadTimePoints(itemId, toneId, cancel: cancel);
        break;
      } catch (error) {
        if (!_current(generation)) return;
        if (!_isTransientTrackFailure(error)) break;
        if (attempt + 1 == _trackRetryAttempts) {
          recoverableFailure = true;
          break;
        }
        await _waitForTrackRetry(cancel, attempt);
      }
    }
    if (!_current(generation)) return;
    // Publish track, readiness and the novel chapter alias as one snapshot only
    // after success or the finite retry budget is exhausted.
    _timeTrackRecoveryPending = recoverableFailure;
    _timeTrack = track;
    _timeTrackReady = true;
    _publishReadAlong();
    _publishListeningSession(playing: _player?.playing ?? false);
    _scheduleTrackRecovery(this);
  }

  void _publishReadAlong() {
    if (_closed || _index < 0 || _index >= _chapters.length) return;
    final preview = _seekPreview.value;
    final position = preview == null
        ? _position.value
        : Duration(milliseconds: preview.round());
    final novelChapter = _novelChapterAt(position);
    _readAlong.value = (
      chapterTitle: _chapters[_index].title,
      track: _subtitles,
      duration: _duration,
      position: position,
      // 章节时间轴：订阅者据此把音频位置映射到原著正文。没有时间轴时
      // `timeTrackReady` 仍会变成 true，好让页面区分「还没拉到」和「没有」。
      timeTrackReady: _timeTrackReady,
      textItemId: _timeTrack.textItemId,
      novelItemId: novelChapter.novelItemId,
      novelChapterTitle: novelChapter.novelChapterTitle,
    );
  }

  void _publishMoreState() {
    if (_closed) return;
    _moreState.value = (
      loading: _loading,
      autoAdvance: _autoAdvance,
      sleepMinutes: _sleepRemaining?.inMinutes,
      sleepAtChapterEnd: _sleepAtChapterEnd,
    );
  }

  static Duration _savedDuration(Object? value) {
    if (value is! num || !value.isFinite || value <= 0) return Duration.zero;
    final milliseconds = value * 1000;
    if (!milliseconds.isFinite || milliseconds >= 0x7fffffffffffffff) {
      return Duration.zero;
    }
    return Duration(milliseconds: milliseconds.round());
  }

  /// Publishes the current narration state so an open reader can follow the
  /// playback (听书跟随翻页).
  void _publishListeningSession({bool playing = true}) {
    if (_index < 0 || _index >= _chapters.length) return;
    final chapter = _chapters[_index];
    final position = _boundedPosition(
      _player?.position ?? _position.value,
      _duration,
    );
    final novelChapter = _novelChapterAt(position);
    final cueIndex = _subtitles.indexAt(position);
    ListeningSession.instance.update(
      bookId: _bookId,
      chapterId: chapter.itemId,
      chapterTitle: chapter.title,
      position: position,
      duration: _duration,
      playing: playing && !_completed,
      // 当前音色：阅读页「从本页播放」要沿用它重新起播。
      toneId: _toneId,
      // 音频朗读没有 TTS 那种字符范围回调，只能把字幕里当前这句报上去，
      // 由阅读页自己到正文里找位置（见 reader_page 的 _locateCue）。
      cue: cueIndex < 0 ? null : _subtitles.cues[cueIndex].text,
      // 这句读到什么时候结束：下一句的起点。阅读页据此决定翻不翻页。
      cueEndsAtMs: cueIndex < 0 ? null : _subtitles.endMsAt(cueIndex),
      // 整条字幕轨换个引用就行，阅读页据此建索引；同一个对象不会触发通知。
      subtitles: _subtitles,
      // 官方通道：当前毫秒正在读的「第几段第几个字」。有它时高亮不用猜。
      audioParaRange: _paraRangeAt(position),
      // 真人讲书的阅读页别名：音频书/章节 id → 原著书/章节 id。阅读页据此
      // 继续匹配会话；没有时间轴映射时章节别名为空，阅读页退回不匹配。
      novelBookId: _linkedNovelBookId,
      novelChapterId: novelChapter.novelItemId.isEmpty
          ? null
          : novelChapter.novelItemId,
    );
  }

  /// The novel chapter covered at [position]. Timeline points can span several
  /// novel chapters, so use the current point's alias and fall back to the
  /// track-level alias only when that point does not carry one.
  ({String novelItemId, String novelChapterTitle}) _novelChapterAt(
    Duration position,
  ) {
    final point = _timeTrack.pointAt(position);
    final pointItemId = point?.novelItemId.trim() ?? '';
    final pointItemTitle = point?.itemTitle.trim() ?? '';
    return (
      novelItemId: pointItemId.isEmpty ? _timeTrack.novelItemId : pointItemId,
      novelChapterTitle: pointItemTitle.isEmpty
          ? _timeTrack.novelChapterTitle
          : pointItemTitle,
    );
  }

  /// The text range the backend says is spoken at [position], or null.
  ///
  /// Title points are dropped: the reader's title block is not a paragraph the
  /// backend numbers, so a title range would land on the wrong text.
  ({
    int startPara,
    int startOff,
    int endPara,
    int endOff,
    int? elemIndex,
    int? elemOff,
  })?
  _paraRangeAt(Duration position) {
    final point = _timeTrack.pointAt(position);
    if (point == null || !point.isBody) return null;
    // positionV2 narrows the start to one inline `<blk>`; it is optional, and
    // the reader falls back to the paragraph offset when the chapter did not
    // record element boundaries.
    final hasElement = point.hasElementCoordinate;
    return (
      startPara: point.startPara,
      startOff: point.startParaOff,
      endPara: point.endPara,
      endOff: point.endParaOff,
      elemIndex: hasElement ? point.startElementIndex : null,
      elemOff: hasElement ? point.startElementOffset : null,
    );
  }

  static Duration _boundedPosition(Duration position, Duration duration) {
    if (position < Duration.zero) return Duration.zero;
    return duration > Duration.zero && position > duration
        ? duration
        : position;
  }

  /// 段落锚点查不到时间轴时，按正文读进度折算起播位置。
  ///
  /// [fraction] 是阅读页给的比例（该段在本章正文里的字符位置 / 全章字数）。
  /// 折算假设音频平均语速，误差随章节长度增长；它的价值不在精度，而在
  /// **不落到章首** —— 精确时间轴拿不到时，「差几十秒」远好于「整章重播」。
  /// 时长未知（源没报 duration）或比例无效时返回 null，交给原有回落链。
  static Duration? _estimatedFromFraction(double? fraction, Duration duration) {
    if (fraction == null || !fraction.isFinite) return null;
    if (duration <= Duration.zero) return null;
    final clamped = fraction <= 0 ? 0.0 : (fraction >= 1 ? 1.0 : fraction);
    if (clamped <= 0) return null;
    return _boundedPosition(
      Duration(milliseconds: (duration.inMilliseconds * clamped).round()),
      duration,
    );
  }

  void _subscribe(NativePlayer player, int generation) {
    _subscriptions.addAll([
      player.positionStream.listen((position) {
        if (!_current(generation, player)) return;
        // Notifier-only: the 5Hz tick rebuilds the progress row, not the page.
        _position.value = _boundedPosition(position, _duration);
        if (player.playing && !player.buffering && _wantPlay && !_loading) {
          _prefetchNextAudioChapter();
        }
        _publishReadAlong();
        // 片尾跳过：进入尾部区间就按「本章播完」处理，复用同一条完成路径，
        // 用 _skipOutroFired 挡住重复触发。
        if (!_completed &&
            !_skipOutroFired &&
            _skipPoints.atOutro(_position.value, _duration)) {
          _skipOutroFired = true;
          _handleChapterCompleted(this, player, generation);
        }
        // Publish the REAL playing state: a paused seek also fires this
        // stream, and publishing playing=true would yank the reader back to
        // the narrated page while paused.
        _publishListeningSession(playing: player.playing);
      }),
      player.durationStream.listen((duration) {
        if (!_current(generation, player) || duration <= Duration.zero) return;
        _update(() {
          _duration = duration;
          _position.value = _boundedPosition(_position.value, duration);
        });
        _publishReadAlong();
        // 总时长是系统媒体卡片两侧时间的来源，一拿到就得同步一次。
        _syncForeground();
      }),
      player.playingStream.listen((playing) {
        if (!_current(generation, player)) return;
        // Creation acknowledges prepare(), and API duration can be known
        // before the CDN is readable. Keep the last successful chapter until
        // this candidate actually starts foreground playback.
        if (playing && !_hasPlayed && _activeIndex == _index && _wantPlay) {
          _hasPlayed = true;
          AppLog.d(
            'audio',
            'event=started generation=$generation '
                'position_ms=${player.position.inMilliseconds} '
                'duration_ms=${_duration.inMilliseconds} rate=$_rate',
          );
          unawaited(_persistProgress());
        }
        _syncListenClock();
        _syncForeground();
        _publishListeningSession(playing: playing && _wantPlay);
        _update(() {});
      }),
      // audioOnly 播放器开了 handleAudioFocus：别的 App 抢占焦点时 ExoPlayer
      // 会自己把 playWhenReady 置 false，但 playingStream 只表达真实出声。
      // 不听这个事件就会「实际停播 / 用户还想听 / WakeLock 永久持有」。
      player.playWhenReadyStream.listen((ready) {
        if (!_current(generation, player)) return;
        if (!ready && _wantPlay && !_loading) {
          // 音频焦点被其它 App 抢占：Media3 已经停声，这里必须把「播放意图」
          // 也压下去，否则 focus gain 后 ExoPlayer 会按记住的意图自动续播，
          // 导致声音恢复但 Dart/通知/WakeLock/计时仍按暂停处理。
          _update(() => _wantPlay = false);
          _listenTime.stop();
          _publishListeningSession(playing: false);
          _syncForeground();
          unawaited(player.pauseForInterruption());
        }
        _update(() {});
      }),
      player.bufferingStream.listen((buffering) {
        if (!_current(generation, player)) return;
        if (buffering && _wantPlay) {
          _startBufferingWatchdog(player, generation);
        } else {
          _cancelBufferingWatchdog();
        }
        _syncListenClock();
        _update(() {});
      }),
      player.completedStream.listen((completed) {
        if (!_current(generation, player) ||
            _activeIndex != _index ||
            !completed ||
            _completed) {
          return;
        }
        _handleChapterCompleted(this, player, generation);
      }),
      player.errorStream.listen((error) => _fail(error, generation)),
    ]);
    // bufferingStream 是广播流且不重放初值：create 期间已经 buffering=true
    // 的卡死若之后不再有边沿，看门狗永远不会武装，下载兜底也就不会触发。
    if (player.buffering && _wantPlay) {
      _startBufferingWatchdog(player, generation);
    }
  }

  void _syncListenClock() {
    final player = _player;
    if (_wantPlay &&
        !_completed &&
        !_loading &&
        _error == null &&
        player != null &&
        player.playing &&
        !player.buffering) {
      _listenTime.start();
      unawaited(_applyLateAutomaticTone(player));
      _prefetchNextAudioChapter();
      _scheduleTrackRecovery(this);
    } else {
      _listenTime.stop();
      _cancelTrackRecovery(this);
    }
  }

  void _cancelBufferingWatchdog() {
    _bufferingWatchdog?.cancel();
    _bufferingWatchdog = null;
  }

  /// 取消看门狗以及它可能已经排上的下载等待。切章、失败和 close 都走这里，
  /// 避免旧 generation 的异步兜底在播放器释放后重开一章。
  void _cancelBufferingRecovery() {
    _cancelBufferingWatchdog();
    final cancellation = _bufferingRecoveryCancellation;
    if (cancellation != null && !cancellation.isCompleted) {
      cancellation.complete();
    }
    _bufferingRecoveryCancellation = null;
  }

  /// 网络类型切换（WiFi ↔ 蜂窝）时重置原生路由状态。
  /// 不在 recovery 路径里调用：DirectFirstProxySelector 的路由粘滞性
  /// （这个 CDN 走直连还是系统代理）应该保留，不应因播放器重建而丢失。
  /// 1 秒 debounce 避免 connectivity_plus 的抖动事件反复 evict 连接池。
  void _requestNetworkStateReset() {
    final now = DateTime.now();
    final last = _lastNetworkStateResetAt;
    if (last != null && now.difference(last) < _networkStateResetDebounce) {
      return;
    }
    _lastNetworkStateResetAt = now;
    unawaited(NativePlayer.resetNetworkState());
  }

  void _resetNetworkRecoveryBudget() {
    _networkRecoveriesLeft = 2;
    _networkRecoveryWindowStart = null;
    _lastNetworkRecoveryAt = null;
    _networkSwitchPending = false;
  }

  bool _claimNetworkRecovery({bool ignoreCooldown = false}) {
    if (_closed) return false;
    final now = DateTime.now();
    final windowStart = _networkRecoveryWindowStart ??= now;
    if (now.difference(windowStart) >= _networkRecoveryWindow) {
      _networkRecoveriesLeft = 2;
      _networkRecoveryWindowStart = now;
    }
    if (_networkRecoveriesLeft <= 0) return false;
    final last = _lastNetworkRecoveryAt;
    if (!ignoreCooldown &&
        last != null &&
        now.difference(last) < _networkRecoveryCooldown) {
      return false;
    }
    _networkRecoveriesLeft--;
    _lastNetworkRecoveryAt = now;
    return true;
  }

  bool _shouldRecoverNetworkPlayback(Object error) {
    if (error is! NativePlaybackException) return false;
    if (error.hasTransportFailure) return true;
    final issue = PlaybackIssue.fromError(error);
    return issue == PlaybackIssue.network || issue == PlaybackIssue.timeout;
  }

  /// 当前是否在线。快照未知（尚无连通性事件）时按在线处理，避免测试环境
  /// 或首帧前把正常播放误判为离线。
  bool get _onlineNow {
    final last = _lastConnectivity;
    if (last == null) return true;
    return foldConnectivity(last).online;
  }

  /// 清空「阅读页跟随」会话，但只在会话属于本书时清：`ListeningSession` 是
  /// 进程单例，系统朗读也在用，无条件 clear 会清掉仍在播放的 TTS 跟随状态。
  void _clearListeningSessionIfOwned() {
    final session = ListeningSession.instance;
    if (session.bookId == null || session.bookId == _bookId) {
      session.clear();
    }
  }

  /// 传输失败时先轮换到同一章已经解析好的下一个 URL。
  ///
  /// 这一步不重新请求 playinfo：问题 WiFi 下元数据往往仍然成功，只是首选
  /// CDN 不可达。候选耗尽后返回 false，由 [_startNetworkRecovery] 接管刷新。
  bool _startSourceCandidateRecovery(int generation) {
    final player = _player;
    final source = _activeAudioSource;
    final index = _activeIndex ?? _index;
    if (player == null ||
        source == null ||
        _closed ||
        index < 0 ||
        index >= _chapters.length ||
        player.completed ||
        _completed ||
        !_wantPlay ||
        !_current(generation, player)) {
      return false;
    }
    final all = source.effectiveCandidates;
    final from = _activeCandidateIndex;
    final next = from + 1;
    if (next >= all.length) return false;
    final resume = player.position;
    final wasWantPlay = _wantPlay;
    final rotated = source.withCandidate(next);
    _activeCandidateIndex = next;
    AppLog.w(
      'audio',
      'event=source_candidate generation=$generation index=$index '
          'candidate=${next + 1}/${all.length} '
          'resume_ms=${resume.inMilliseconds}',
    );
    unawaited(
      _openChapter(
        index,
        resolvedSource: rotated,
        position: resume,
        autoplay: wasWantPlay,
      ),
    );
    return true;
  }

  /// 传输层失败/链路切换后复用当前章进度重建音源。
  ///
  /// 返回 true 表示这次错误已由恢复接手，调用方不要再展示错误。重建期间
  /// 只吞掉发起那一代及更早的迟到错误；新播放器的错误照常上报。
  bool _startNetworkRecovery(int generation, {bool ignoreCooldown = false}) {
    if (_networkRecoveryRunning) {
      final owner = _networkRecoveryGeneration;
      return owner != null && generation <= owner;
    }
    final player = _player;
    final index = _activeIndex ?? _index;
    if (player == null ||
        _closed ||
        index < 0 ||
        index >= _chapters.length ||
        player.completed ||
        _completed ||
        !_wantPlay ||
        !_current(generation, player) ||
        !_claimNetworkRecovery(ignoreCooldown: ignoreCooldown)) {
      return false;
    }
    _networkRecoveryRunning = true;
    _networkRecoveryGeneration = generation;
    final resume = player.position;
    final wasWantPlay = _wantPlay;
    AppLog.i(
      'audio',
      'event=network_recovery generation=$generation index=$index '
          'resume_ms=${resume.inMilliseconds}',
    );
    unawaited(() async {
      var recheckPendingSwitch = false;
      try {
        _cancelBufferingRecovery();
        // 注意：不调 _requestNetworkStateReset()。理由同 player_page.dart：
        // recovery 的目的是重建播放器，让它重新请求 URL，不需要重新选路由。
        // 真正的网络类型切换由 _onConnectivityChanged 里处理。
        await _openChapter(
          index,
          refreshSource: true,
          position: resume,
          autoplay: wasWantPlay,
        );
        recheckPendingSwitch =
            _networkSwitchPending && !_closed && index == _index;
      } catch (error) {
        // _openChapter owns its own failure reporting; this only catches an
        // unexpected throw before that hand-off.
        AppLog.w(
          'audio',
          'event=network_recovery_failed generation=$generation '
              'index=$index type=${error.runtimeType}',
        );
      } finally {
        _networkRecoveryRunning = false;
        _networkRecoveryGeneration = null;
      }
      if (recheckPendingSwitch) {
        _networkSwitchPending = false;
        _startNetworkRecovery(_generation, ignoreCooldown: true);
      }
    }());
    return true;
  }

  void _onConnectivityChanged(List<ConnectivityResult> results) {
    final previous = _lastConnectivity;
    _lastConnectivity = List<ConnectivityResult>.unmodifiable(results);
    if (previous == null) return;
    final changed =
        _connectivitySignature(previous) != _connectivitySignature(results);
    if (!changed && !_networkSwitchPending) return;
    // 只在链路形态真的变化时清一次；抖动事件不该反复 evict 全局连接池。
    _requestNetworkStateReset();
    final view = foldConnectivity(results);
    if (!view.online) {
      if (_player != null && _error == null) _networkSwitchPending = true;
      return;
    }
    if (_closed || _loading || !_wantPlay) {
      _networkSwitchPending = _player != null;
      return;
    }
    // 新链路是一次新的恢复原因，重新给两次机会。
    final wasRunning = _networkRecoveryRunning;
    _resetNetworkRecoveryBudget();
    _startNetworkRecovery(_generation);
    // A switch arriving while a rebuild is in flight must be replayed; the
    // in-flight rebuild may still report the old generation, so the return
    // value alone cannot distinguish it from a freshly started recovery.
    if (wasRunning) _networkSwitchPending = true;
  }

  String _connectivitySignature(List<ConnectivityResult> results) => results
      .where((result) => result != ConnectivityResult.none)
      .map((result) => result.name)
      .toSet()
      .join(',');

  void _startBufferingWatchdog(NativePlayer player, int generation) {
    if (_bufferingWatchdog?.isActive == true) return;
    _bufferingWatchdog = Timer(_bufferingWatchdogDelay, () {
      _bufferingWatchdog = null;
      unawaited(_inspectStuckBuffering(player, generation));
    });
  }

  /// Release builds filter AppLog.d, so a stream that never leaves buffering
  /// used to look completely silent. Log a warn-level snapshot with the route
  /// and pull diagnostics, then try the local copy before rebuilding the
  /// player with a fresh source.
  Future<void> _inspectStuckBuffering(
    NativePlayer player,
    int generation,
  ) async {
    if (!_current(generation, player) || !_wantPlay || !player.buffering) {
      return;
    }
    final stats = await player.readStatistics();
    if (!_current(generation, player) || !player.buffering) return;
    final source = _activeAudioSource;
    final candidateInfo = source == null
        ? ''
        : ' candidate=${_activeCandidateIndex + 1}/${source.effectiveCandidates.length}';
    AppLog.w(
      'audio',
      'event=buffering_stuck generation=$generation index=$_index '
          'buffered_ms=${stats.bufferedDurationMs} '
          'route=${stats.route ?? '-'} pull=${stats.pullError ?? '-'}'
          '$candidateInfo',
    );
    // Widget tests can advance timers far beyond this watchdog; only a real
    // release player should rebuild itself from a stuck stream.
    if (!kReleaseMode) return;
    final last = _lastBufferingRecoveryAt;
    if (last != null &&
        DateTime.now().difference(last) < _bufferingRecoveryCooldown) {
      return;
    }
    _lastBufferingRecoveryAt = DateTime.now();
    final index = _index;
    // Capture before the first await: by the time a download settles, the
    // native player has long moved past the stuck position. Both rebuild
    // paths must reuse it or a stalled chapter silently restarts from zero.
    final resume = player.position;
    if (index < 0 || index >= _chapters.length) {
      unawaited(_openChapter(index, refreshSource: true, position: resume));
      return;
    }
    final chapter = _chapters[index];
    final itemId = chapter.itemId;
    final toneId = _automaticTone ? '0' : _requestedToneId;
    final cancellation = Completer<void>();
    _bufferingRecoveryCancellation = cancellation;
    try {
      var local = await _localSource(
        itemId,
        toneId,
      ).timeout(const Duration(seconds: 5));
      if (!_current(generation, player) || index != _index) return;
      if (local == null) {
        // 每章每音色在本会话只自动排一次下载；cooldown 管频率，这里挡住
        // 「下载失败 → refresh → 又卡住 → 再下载」的无限循环。
        if (!_bufferingDownloadAttempted.add('$itemId|$toneId')) {
          throw StateError('automatic download already attempted');
        }
        final store = request.downloadStore ?? HiveAudioDownloadStore.instance;
        if (!store.isReady) {
          throw StateError('audio download store unavailable');
        }
        // 自动兜底下载和「边看边缓存」一样属于无人确认的后台流量：测不出
        // 网络形态或不是 Wi-Fi 时保持原来的 refreshSource 行为，不偷跑流量。
        final view = await probeConnectivity().timeout(
          _bufferingNetworkProbeTimeout,
        );
        if (view == null || !view.online || view.metered) {
          throw StateError('automatic download skipped on metered network');
        }
        if (cancellation.isCompleted ||
            !_current(generation, player) ||
            index != _index) {
          return;
        }
        await AudioDownloader.instance
            .enqueue(
              book: CachedAudioBook(
                bookId: _bookId,
                title: _title,
                cover: _cover,
                toneId: toneId,
                chapters: _chapters,
              ),
              chapters: [chapter],
            )
            .timeout(_bufferingDownloadEnqueueTimeout);
        if (!_current(generation, player) || index != _index) return;
        local = await _waitForLocalAudioChapter(
          itemId,
          toneId,
          index,
          generation,
          player,
          cancellation,
        );
        if (!_current(generation, player) || index != _index) return;
        if (local == null) {
          throw TimeoutException(
            'local audio chapter download timed out',
            _bufferingDownloadTimeout,
          );
        }
      }
      await _openChapter(index, resolvedSource: local, position: resume);
    } catch (error) {
      AppLog.w(
        'audio',
        'event=buffering_local_fallback_failed generation=$generation '
            'index=$index type=${error.runtimeType}',
      );
      if (_current(generation, player) && index == _index) {
        // 注意：不调 _requestNetworkStateReset()。理由同上。
        unawaited(_openChapter(index, refreshSource: true, position: resume));
      }
    } finally {
      if (identical(_bufferingRecoveryCancellation, cancellation)) {
        _bufferingRecoveryCancellation = null;
      }
    }
  }

  /// 有限等待这一章的本地文件。轮询计时器每次都在 finally 里取消；切章或
  /// close 会把 [cancel] 完成，旧 generation 也在这里一并挡掉。
  Future<AudioSource?> _waitForLocalAudioChapter(
    String itemId,
    String toneId,
    int index,
    int generation,
    NativePlayer player,
    Completer<void> cancel,
  ) async {
    final deadline = DateTime.now().add(_bufferingDownloadTimeout);
    while (!cancel.isCompleted &&
        DateTime.now().isBefore(deadline) &&
        index == _index &&
        _current(generation, player)) {
      try {
        final local = await _localSource(
          itemId,
          toneId,
        ).timeout(const Duration(seconds: 5));
        if (local != null) return local;
      } catch (_) {
        // 一次读库失败不代表下载失败；整体超时才是终态。
      }
      if (cancel.isCompleted ||
          !DateTime.now().isBefore(deadline) ||
          index != _index ||
          !_current(generation, player)) {
        break;
      }
      final tick = Completer<void>();
      final timer = Timer(_bufferingDownloadPollInterval, () {
        if (!tick.isCompleted) tick.complete();
      });
      try {
        await Future.any<void>([tick.future, cancel.future]);
      } finally {
        timer.cancel();
        if (!tick.isCompleted) tick.complete();
      }
    }
    return null;
  }

  Future<void> _persistProgress({bool force = false}) {
    final player = _player;
    final index = _activeIndex;
    // 切章窗口内 _index 已变、_activeIndex 仍是旧章，此时写盘会把上一章
    // 覆盖成新章的 0 秒；必须等 _activeIndex 追上 _index 才允许落盘。
    if (player == null || index == null || index != _index) {
      return Future<void>.value();
    }
    // 未起播时不写 0 覆盖历史进度；但显式 seek 属用户意图，force 时允许写。
    if (!_hasPlayed && !force) {
      return Future<void>.value();
    }
    final duration = player.duration > Duration.zero
        ? player.duration
        : _duration;
    final position = _boundedPosition(player.position, duration);
    final seconds =
        _listenTime.elapsedMicroseconds / Duration.microsecondsPerSecond;
    _listenTime.reset();
    return _history.save({
      'id': _bookId,
      'bookId': _bookId,
      'kind': 'audio',
      'title': _title,
      'cover': _cover,
      'chapterId': _chapters[index].itemId,
      'episodeId': _chapters[index].itemId,
      'episode': index,
      // Lets the cold-start capsule show whole-book progress.
      'chapterCount': _chapters.length,
      'position': position.inMilliseconds / 1000,
      'duration': duration.inMilliseconds / 1000,
      'maxScroll': duration.inMilliseconds / 1000,
      'progress': duration > Duration.zero
          ? position.inMilliseconds / duration.inMilliseconds
          : 0.0,
      'toneId': _toneId,
      if (!_automaticTone) 'requestedToneId': _requestedToneId,
      'automaticTone': _automaticTone,
      'rate': _rate,
      'autoAdvance': _autoAdvance,
      'inShelf': _inShelf,
      'completed': _completed,
      'time': DateTime.now().millisecondsSinceEpoch,
    }, listenedSeconds: seconds);
  }

  Future<void> _releasePlayer() {
    final player = _player;
    _player = null;
    _activeIndex = null;
    _hasPlayed = false;
    // 播放器已释放，当前章的候选地址必须一并作废：否则新章开流失败后，
    // _startSourceCandidateRecovery 会拿上一章的 backup_url 去轮换，触发
    // `Invalid audio source`，把候选预算耗在无效重开上。
    _activeAudioSource = null;
    _activeCandidateIndex = 0;
    final cancellations = [
      for (final sub in _subscriptions) sub.cancel().catchError((Object _) {}),
    ];
    _subscriptions.clear();
    _releases = _releases.then((_) async {
      await Future.wait(cancellations);
      if (player == null) return;
      try {
        if (player.isCreated) await player.pause();
      } catch (_) {
        // Release still has to run if the platform cannot acknowledge pause.
      }
      try {
        await player.dispose();
      } catch (_) {
        // The Flutter engine may already be shutting down.
      }
    });
    return _releases;
  }

  /// 每 5 秒的落盘心跳：位置没显著前进就不写盘（缓冲/网络抖动时 playing 仍
  /// 为 true 但位置不动，避免无意义 IO）；前台通知的位置同步仍每 5 秒做一次。
  void _tickSaveTimer(NativePlayer player) {
    // 进度落盘仍只在真实播放时做；通知/前台服务必须每 5 秒复查一次，否则
    // 服务在暂停或切章缓冲期间被系统回收后，恢复播放也不会重建通知卡片。
    if (player.playing) {
      final pos = player.position;
      if ((pos - _lastPersistedPosition).abs() >= const Duration(seconds: 3)) {
        _lastPersistedPosition = pos;
        unawaited(_persistProgress());
      }
    }
    _syncForeground();
  }

  void _fail(Object error, int generation) {
    if (!_current(generation)) return;
    // 断网时 ExoPlayer 的 IO 错误很快到达：离线不该消耗候选/网络恢复预算，
    // 保持暂停并等 online 事件重建，否则一断网就弹「播放出错」。
    if (_shouldRecoverNetworkPlayback(error) && !_onlineNow) {
      _networkSwitchPending = true;
      AppLog.w(
        'audio',
        'event=offline_waiting generation=$generation index=$_index',
      );
      return;
    }
    final recoveryOwner = _networkRecoveryGeneration;
    if (_networkRecoveryRunning &&
        recoveryOwner != null &&
        generation <= recoveryOwner) {
      // Late error from the player being replaced. The new player has a
      // higher generation and will report its own failures normally.
      return;
    }
    if (_shouldRecoverNetworkPlayback(error) &&
        (_startSourceCandidateRecovery(generation) ||
            _startNetworkRecovery(generation))) {
      return;
    }
    _cancelBufferingRecovery();
    final source = _activeAudioSource;
    final candidateInfo = source == null
        ? ''
        : ' candidate=${_activeCandidateIndex + 1}/${source.effectiveCandidates.length}';
    AppLog.w(
      'audio',
      'event=failed generation=$generation loading=$_loading '
          'position_ms=${_position.value.inMilliseconds} '
          'duration_ms=${_duration.inMilliseconds} type=${error.runtimeType}'
          '$candidateInfo'
          '${error is ApiException ? ' http=${error.statusCode} upstream=${error.upstreamCode} error=${error.message.replaceAll(RegExp(r'https?://\S+'), '<url>')}' : ''}'
          '${error is NativePlaybackException ? ' native=${error.errorCode} http=${error.httpStatusCode}' : ''}'
          '${error is NativePlaybackException && error.pullError != null ? ' pull=[${error.pullError}]' : ''}'
          '${error is NativePlaybackException && error.route != null ? ' route=[${error.route}]' : ''}'
          '${error is NativePlaybackException && error.cause != null ? ' cause=[${error.cause}]' : ''}'
          '${error is BackendRequestAborted ? ' timed_out=${error.timedOut}' : ''}',
    );
    _discardNextAudio();
    _resetTrackRecovery(this);
    _cancelTrackRequests();
    _clearListeningSessionIfOwned();
    unawaited(NativePlayer.stopListenForeground());
    ++_generation;
    _saveTimer?.cancel();
    _listenTime.stop();
    unawaited(_persistProgress());
    unawaited(_releasePlayer());
    _update(() {
      _loading = false;
      _wantPlay = false;
      // Signed URLs and backend response bodies must not appear in the UI.
      // 官方对「音色下架 / 章节审核中」有专门文案（ug / uj），能识别就用它，
      // 识别不到才回落到通用提示。
      _error =
          audioPlayErrorMessage(error, switchedTone: _toneSwitchedForChapter) ??
          // 官方 `f4` = 「播放出错，请稍后重试」。
          '播放出错，请稍后重试';
    });
    _publishMoreState();
  }

  Future<void> _play(NativePlayer player, int generation) async {
    if (!_current(generation, player) || !_wantPlay) return;
    if (!_appActive && !AudioPreferences.instance.backgroundPlayback.value) {
      await _pauseForOtherMedia();
      return;
    }
    await player.play();
    if (!_current(generation, player)) return;
    if (!player.playWhenReady) {
      await _pauseForOtherMedia();
      return;
    }
    if (!_wantPlay) await player.pause();
    if (!_current(generation, player)) return;
    _syncListenClock();
    _syncForeground();
    _update(() {});
  }

  Future<void> _pause(
    NativePlayer player,
    int generation, {
    bool forInterruption = false,
  }) async {
    _cancelTrackRecovery(this);
    _publishListeningSession(playing: false);
    try {
      await (forInterruption ? player.pauseForInterruption() : player.pause());
      if (_current(generation, player)) {
        await _persistProgress();
        _syncForeground();
      }
    } catch (error) {
      _fail(error, generation);
    }
  }

  Future<void> _togglePlayback() async {
    final player = _player;
    if (!_ready || player == null) return;
    final generation = _generation;
    if (_wantPlay) {
      _update(() => _wantPlay = false);
      _listenTime.stop();
      await _pause(player, generation);
      _syncForeground();
      return;
    }
    // A replay seek must remain cancellable by backgrounding or pausing.
    _update(() => _wantPlay = true);
    try {
      if (_completed) {
        await player.seek(Duration.zero);
        if (!_current(generation, player)) return;
        _update(() {
          _position.value = Duration.zero;
          _completed = false;
        });
        _publishReadAlong();
      }
      await _play(player, generation);
      if (_current(generation, player)) {
        await _persistProgress();
        _syncForeground();
      }
    } catch (error) {
      _fail(error, generation);
    }
  }

  void _previewSeek(double position) {
    _seekPreview.value = position;
  }

  Future<void> _seekTo(Duration position) async {
    final player = _player;
    if (!_ready || player == null) return;
    final generation = _generation;
    final seekGeneration = ++_seekGeneration;
    final target = _boundedPosition(position, _duration);
    _seekPreview.value = target.inMilliseconds.toDouble();
    _publishReadAlong();
    try {
      await player.seek(target);
      if (!_current(generation, player) || seekGeneration != _seekGeneration) {
        return;
      }
      _update(() {
        _completed = false;
      });
      _seekPreview.value = null;
      _position.value = target;
      _publishReadAlong();
      // 暂停态/未起播的 seek 也必须落盘，否则进程被杀后回到旧位置。
      await _persistProgress(force: true);
      _syncForeground(seeked: true);
    } catch (error) {
      _fail(error, generation);
    }
  }

  Future<void> _setRate(double rate) async {
    final player = _player;
    if (!_ready || player == null) return;
    final generation = _generation;
    // Carry the selected speed into a chapter opened before this reply.
    _update(() => _rate = rate);
    try {
      await player.setRate(rate);
      if (!_current(generation, player)) return;
      await _persistProgress();
      _syncForeground();
    } catch (error) {
      _fail(error, generation);
    }
  }

  /// Whether a voice can be selected for playback at all.
  ///
  /// A fixed recording needs an exact associated novel before its TTS voices
  /// can be offered. `0` is synthetic; narrator and offline IDs use other paths.
  bool _selectableTone(String toneId) {
    if (_ttsBookId == null) return false;
    final id = toneId.trim();
    if (id.isEmpty || id == '0') return false;
    if (_narratorTones.any((tone) => tone.id == id)) return false;
    if (_extras.tones.offlineTones.any((tone) => tone.id == id)) return false;
    return true;
  }

  /// TTS plays on the ebook's chapter IDs, even when the panel was opened
  /// from a fixed recording. Never send its tone to the recording's chapters.
  String? get _ttsBookId {
    if (!_hasFixedTone) return _bookId;
    final id = _extras.tones.relatedNovel?.id;
    return id != null && id.isNotEmpty && id != _bookId ? id : null;
  }

  List<AudioTone> get _ttsTones =>
      _ttsBookId == null ? const [] : _extras.tones.ttsTones;

  /// 这部剧/录音关联的原著书 id；书本身就是文本（智能朗读）时为 null。
  ///
  /// 「边听边读」打开的是这本原著，阅读页用的书 id 与章节 id 都和音频不是
  /// 一套。会话把它作为别名发布，阅读页才能继续匹配播放状态。
  String? get _linkedNovelBookId {
    final novel = _extras.tones.relatedNovel;
    if (novel == null) return null;
    final id = novel.id.trim();
    return id.isEmpty || id == _bookId ? null : id;
  }

  List<AudioTone> get _narratorTones => _extras.tones.narratorTones;

  bool get _hasFixedTone => _versionHasFixedTone ?? _extras.tones.hasFixedTone;

  /// Current family, derived from the selected tone so the voice card always
  /// describe what is actually playing: `tts` (智能朗读) or `narrator` (真人讲书).
  ///
  /// A fixed recording starts on its narrator. Selecting intelligent reading
  /// opens the associated novel instead of relabeling the current recording.
  String get _mode =>
      _hasFixedTone || _narratorTones.any((tone) => tone.id == _toneId)
      ? 'narrator'
      : 'tts';

  bool get _offline =>
      request.sourceLoader != null ||
      request.voicesLoader != null ||
      request.playerFactory != null ||
      request.extrasLoader != null;

  /// 听书条目的归一化模型：本地收藏库同时服务书架页与这一页。
  MediaItem get _shelfItem => MediaItem(
    id: _bookId,
    title: _title,
    cover: _cover,
    author: '',
    badge: '',
    ep: _chapters.isEmpty ? '' : '${_chapters.length}',
    kind: 'audio',
  );

  /// 以 [ShelfStore] 为准；收藏库没起来时（例如纯离线测试环境）退回历史里的
  /// 旧 `inShelf` 字段。
  bool _resolveShelf(Map<String, dynamic>? saved) {
    final store = ShelfStore.instance;
    if (store.isReady) return store.containsItem(_shelfItem);
    return saved?['inShelf'] == true;
  }

  /// Stop playback before a route can open another native player. The restored
  /// route stays paused at its own position until the user explicitly plays.
  /// Note: .agents/notes/implemented/bug-fix/2026-09-17-reviewed-runtime-boundaries.md
  Future<_RoutePlayback?> _suspendForRoute(int generation) async {
    await _persistProgress();
    if (!_current(generation)) return null;
    final snapshot = (
      index: _index,
      position: _player?.position ?? _position.value,
      completed: _completed,
      autoplay: _wantPlay,
    );
    _cancelTrackRecovery(this);
    _update(() => _wantPlay = false);
    _publishListeningSession(playing: false);
    _discardNextAudio();
    // 挂起（去阅读页等）时停掉前台服务：之前只改 Dart 状态，原生服务的
    // playIntent 仍是 true，通知继续显示「播放中」、WakeLock 也继续续期。
    _foregroundStopped = true;
    unawaited(NativePlayer.stopListenForeground());
    final suspendedGeneration = ++_generation;
    _cancelTrackRequests();
    ++_seekGeneration;
    _saveTimer?.cancel();
    _listenTime.stop();
    await _releasePlayer();
    return _current(suspendedGeneration) ? snapshot : null;
  }

  Future<void> _restoreAfterRoute(_RoutePlayback? snapshot) async {
    if (_closed || snapshot == null) return;
    await _openChapter(
      snapshot.index,
      position: snapshot.position,
      autoplay: false,
      completed: snapshot.completed,
    );
  }

  Future<void> _switchBookVersion(
    String targetId, {
    required String title,
    required String cover,
    required String toneId,
  }) async {
    if (_closed ||
        _switchingVersion ||
        targetId.isEmpty ||
        targetId == _bookId) {
      return;
    }
    var generation = _generation;
    final targetHasFixedTone = _narratorTones.any(
      (tone) => tone.id == targetId,
    );
    _update(() => _switchingVersion = true);
    try {
      final chapters = await (request.directoryLoader ?? _defaultDirectory)(
        targetId,
      ).timeout(const Duration(seconds: 20));
      if (!_current(generation)) return;
      if (chapters.isEmpty) throw const FormatException('所选声音版本暂无目录');
      final start = _chapters.isEmpty ? 0 : _narratorChapterIndex(chapters);
      await _persistProgress();
      if (!_current(generation)) return;
      _discardNextAudio();
      _sourceCache.clear();
      generation = ++_generation;
      _resetTrackRecovery(this);
      _cancelTrackRequests();
      ++_seekGeneration;
      _saveTimer?.cancel();
      _listenTime.stop();
      await _releasePlayer();
      if (!_current(generation)) return;
      _update(() {
        _bookId = targetId;
        _title = title;
        _cover = cover;
        _chapters = List<Chapter>.unmodifiable(chapters);
        _index = start;
        _toneId = _requestedToneId = toneId;
        _restoredLocalVoice = null;
        _versionHasFixedTone = targetHasFixedTone;
        _extras = const AudioExtras();
        _error = null;
        _position.value = Duration.zero;
        _duration = Duration.zero;
        _subtitles = SubtitleTrack.empty;
        _subtitlesEstimated = false;
        _timeTrack = AudioTimeTrack.empty;
      });
      _settingsReady = _prepareSettings(forceToneId: toneId);
      await _openChapter(
        start,
        restoreHistory: true,
        toneId: toneId,
        autoplay: _wantPlay,
        persistCurrent: false,
      );
    } finally {
      _update(() => _switchingVersion = false);
    }
  }

  /// `/api/directory` answers per volume, and the listening page wants one
  /// flat chapter list.
  Future<List<Chapter>> _defaultDirectory(String bookId) async {
    final volumes = await ApiClient.instance.directoryChapters(
      bookId,
      tab: '听书',
    );
    return [for (final volume in volumes) ...volume];
  }

  /// Index in [chapters] holding the same content as the chapter playing here.
  ///
  /// The two versions number the same text their own way (`第一章合着…` vs
  /// `001 合着…`), so the ordinal prefix is stripped before comparing; a
  /// version whose titles do not line up falls back to the same position.
  int _narratorChapterIndex(List<Chapter> chapters) {
    final want = _chapterCore(_chapters[_index].title);
    if (want.isNotEmpty) {
      for (var i = 0; i < chapters.length; i++) {
        if (_chapterCore(chapters[i].title) == want) return i;
      }
    }
    // Some versions drop the chapter title and only number the installments
    // (`麻衣风水师01` for `第1章 八鬼抬轿`), often with an extra teaser in
    // front (`麻衣风水师00片花`). A positional fallback would land on the
    // teaser there, so match the ordinal number first.
    final ordinal = _chapterOrdinal(_chapters[_index].title);
    if (ordinal != null) {
      for (var i = 0; i < chapters.length; i++) {
        if (_chapterOrdinal(chapters[i].title) == ordinal) return i;
      }
    }
    return _index < chapters.length ? _index : 0;
  }

  /// First number a chapter title carries: `第1章 …`, `001 …` and
  /// `麻衣风水师01` all yield `1`; a title without any number yields `null`.
  static int? _chapterOrdinal(String title) {
    final match = RegExp(r'\d+').firstMatch(title);
    return match == null ? null : int.tryParse(match.group(0)!);
  }

  /// `第一章合着，我是出生头子！？` / `001 合着，我是出生头子！？`
  /// both reduce to `合着，我是出生头子！？`.
  static String _chapterCore(String title) => title
      .trim()
      .replaceFirst(
        RegExp(
          r'^(?:第\s*[0-9零一二三四五六七八九十百千]+\s*[章节集回话]?|\d+)'
          r'\s*[、.，,：:·\-]?\s*',
        ),
        '',
      )
      .trim();

  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    if (_closed) return;
    _closed = true;
    await _connectivitySub?.cancel();
    _connectivitySub = null;
    AudioPreferences.instance.defaultVoice.removeListener(_defaultVoiceChanged);
    _discardNextAudio();
    _resetTrackRecovery(this);
    _unregisterFairMemoryFlush?.call();
    _unregisterFairMemoryFlush = null;
    ++_generation;
    _cancelTrackRequests();
    ++_seekGeneration;
    ++_settingsGeneration;
    _saveTimer?.cancel();
    _sleepTimer?.cancel();
    _sleepTimerTick?.cancel();
    _cancelBufferingRecovery();
    _sourceCache.dispose();
    _listenTime.stop();
    WidgetsBinding.instance.removeObserver(this);
    AudioPreferences.instance.backgroundPlayback.removeListener(
      _preferencesChanged,
    );
    NativePlayer.clearRemoteCommandHandler(owner: _mediaOwner);
    _clearListeningSessionIfOwned();
    final saved = _persistProgress().catchError((Object _) {});
    final released = _releasePlayer();
    notifyListeners();
    // The foreground-service stop is best-effort: every other call site
    // fire-and-forgets it, and awaiting the platform reply here would block
    // session teardown forever if the platform never answers (engine
    // shutdown, or a widget test with no channel mock), which in turn
    // stalls the acquire queue waiting on close().
    unawaited(NativePlayer.stopListenForeground());
    await Future.wait([saved, released]);
    // Views/sheets may still be detaching during close; their listenables
    // remain readable until they release this controller for collection.
  }
}

class _NextAudioChapter {
  _NextAudioChapter(this.itemId, this.toneId);

  final String itemId;
  final String toneId;
  late Future<AudioSource?> ready;
  NativePlayer? player;
  bool cancelled = false;

  Future<void> dispose() async {
    cancelled = true;
    // 不该 dispose controller 级的 _sourceCache：它由 [AudioPlaybackController.dispose]
    // 统一清理（_sourceCache.clear()），_NextAudioChapter 只负责释放自己的 player。
    final unused = player;
    player = null;
    try {
      await unused?.dispose();
    } catch (_) {
      // The native player may already have released a failed allocation.
    }
  }
}
