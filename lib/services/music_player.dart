import 'dart:async';

import 'native_player.dart';

/// 音乐页面需要的播放器能力。
///
/// 抽象出来是为了让 widget 测试不必接真实的 MethodChannel：测试注入一个
/// 假的 [MusicPlayer] 即可验证选歌、播放/暂停和切歌逻辑。
abstract class MusicPlayer {
  Stream<Duration> get positionStream;
  Stream<Duration> get durationStream;
  Stream<bool> get playingStream;
  Stream<bool> get completedStream;
  Stream<Object> get errorStream;

  /// 打开一首曲目。`keyHex` 为空表示明文音频。
  Future<void> open(String url, String keyHex);
  Future<void> play();
  Future<void> pause();
  Future<void> seek(Duration position);
  Future<void> dispose();
}

/// 用应用现有的 NativePlayer（Android 上是 Media3）实现音乐播放。
class NativeMusicPlayer implements MusicPlayer {
  NativeMusicPlayer({NativePlayer Function()? factory})
    : _player = (factory ?? () => NativePlayer(audioOnly: true))();

  final NativePlayer _player;
  bool _created = false;

  @override
  Stream<Duration> get positionStream => _player.positionStream;

  @override
  Stream<Duration> get durationStream => _player.durationStream;

  @override
  Stream<bool> get playingStream => _player.playWhenReadyStream;

  @override
  Stream<bool> get completedStream => _player.completedStream;

  @override
  Stream<Object> get errorStream => _player.errorStream;

  @override
  Future<void> open(String url, String keyHex) async {
    if (_created) {
      await _player.reopen(url, keyHex);
    } else {
      await _player.create(url, keyHex);
      _created = true;
    }
  }

  @override
  Future<void> play() async {
    await NativePlayer.pauseOthers(_player);
    await _player.play();
  }

  @override
  Future<void> pause() => _player.pause();

  @override
  Future<void> seek(Duration position) => _player.seek(position);

  @override
  Future<void> dispose() => _player.dispose();
}
