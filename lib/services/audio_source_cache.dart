import 'dart:async';

import '../models/chapter_media.dart';

/// 听书页的章节 source 缓存：同一章+音色只打一次网络，TTL 内反复命中；
/// pending 请求自动合并，避免快速切回时同时飞多个请求。
///
/// 参考短剧 [EpisodeSourceCache]，但更轻量：音频 source 没有多档 variants，
/// 也没有 bytevc2 转码，所以不需要 variants / prefetch 队列等结构。
///
/// 缓存 key = '$itemId:$toneId'——音色维度不能丢，同一章不同音色 URL 不同。
///
/// 签名 CDN URL（带 expires/timestamp 等）易过期，走短 TTL；非签名源稳定，
/// 走长 TTL。与短剧同规则（复用 _isSignedUrl 的 marker 集）。
class AudioSourceCache {
  /// 签名 URL 短 TTL：CDN 地址带 expires，沿用 2 分钟。
  static const _signedTtl = Duration(minutes: 2);

  /// 非签名 URL 长 TTL：源地址稳定，可缓存 10 分钟，连播/翻页少取址往返。
  static const _unsignedTtl = Duration(minutes: 10);

  /// 容量：听书不需要短剧那么多档位，4 条 source 够覆盖「当前 + 前后各一章
  /// 不同音色」的组合。超了 LRU 淘汰。
  static const _capacity = 4;

  final Future<AudioSource> Function(String itemId, String toneId) _loader;
  final Duration Function() _now;

  /// 已完成的条目：TTL 内可直接返回 future。
  final _ready = <String, _AudioEntry>{};

  /// 正在飞的请求：后续 call 合并到同一个 future。
  final _pending = <String, _AudioEntry>{};

  bool _disposed = false;

  AudioSourceCache({
    required Future<AudioSource> Function(String itemId, String toneId) loader,
    Duration Function()? now,
  })  : _loader = loader,
        _now = now ?? _monotonicClock();

  /// 请求 source。refresh = true 时强制新请求、丢掉同 key 的旧结果。
  Future<AudioSource> request(
    String itemId,
    String toneId, {
    bool refresh = false,
  }) {
    if (_disposed) throw StateError('AudioSourceCache is disposed');
    final key = '$itemId:$toneId';
    if (refresh) invalidate(itemId, toneId);
    // 过期项清掉
    _ready.removeWhere((_, entry) => !_fresh(entry));
    // 已完成且未过期 → cache hit
    final ready = _ready[key];
    if (ready != null) return ready.future;
    // 正在飞 → pending merge
    final pending = _pending[key];
    if (pending != null && _fresh(pending)) return pending.future;
    // 新请求
    final entry = _AudioEntry(_now());
    _pending[key] = entry;
    entry.future = Future.sync(() => _loader(itemId, toneId)).then(
      (source) {
        if (!_disposed && identical(_pending[key], entry)) {
          entry.ttl = _isSignedUrl(source.url) ? null : _unsignedTtl;
          _pending.remove(key);
          if (_fresh(entry)) {
            _ready[key] = entry;
            while (_ready.length > _capacity) {
              _ready.remove(_ready.keys.first);
            }
          }
        }
        return source;
      },
      onError: (Object error, StackTrace stack) {
        if (identical(_pending[key], entry)) _pending.remove(key);
        Error.throwWithStackTrace(error, stack);
      },
    );
    return entry.future;
  }

  /// 丢弃某个 key 的就绪和 pending 条目。refresh 重试前调，避免旧地址污染。
  void invalidate(String itemId, [String? toneId]) {
    if (toneId == null) {
      // 换音色时只清当前章的所有音色（章本身没变，只是换了音色调用者仍可能
      // 回来，用同一个 itemId 前缀匹配）。
      _ready.removeWhere((key, _) => key.startsWith('$itemId:'));
      _pending.removeWhere((key, _) => key.startsWith('$itemId:'));
    } else {
      final key = '$itemId:$toneId';
      _ready.remove(key);
      _pending.remove(key);
    }
  }

  /// 全量清空：换书/换版本时调用，旧 itemId 空间完全失效。
  void clear() {
    _ready.clear();
    _pending.clear();
  }

  void dispose() {
    _disposed = true;
    _ready.clear();
    _pending.clear();
  }

  bool _fresh(_AudioEntry entry) =>
      _now() - entry.started < (entry.ttl ?? _signedTtl);
}

class _AudioEntry {
  final Duration started;
  late final Future<AudioSource> future;

  /// 取址完成后填入实际 TTL；`null` = 用默认签名 TTL。
  Duration? ttl;

  _AudioEntry(this.started);
}

Duration Function() _monotonicClock() {
  final watch = Stopwatch()..start();
  return () => watch.elapsed;
}

/// 与短剧 [EpisodeSourceCache._isSignedUrl] 同规则——统一 marker 集。
bool _isSignedUrl(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null) return false;
  const markers = <String>{
    'expires',
    'expiry',
    'expiration',
    'timestamp',
    'signature',
    'sig',
    'authkey',
    'auth_key',
    'x-expires',
    'x-oss-expires',
    'x-amz-expires',
    'x-amz-signature',
  };
  for (final key in uri.queryParametersAll.keys) {
    if (markers.contains(key.toLowerCase())) return true;
  }
  return false;
}
