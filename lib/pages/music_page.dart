import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_lucide/flutter_lucide.dart';

import '../models/music_track.dart';
import '../services/music_catalog.dart';
import '../services/music_player.dart';
import '../widgets/home/home_design.dart';

/// 音乐板块：内置示例歌单 + 复用现有 NativePlayer 的播放链路。
///
/// 当前仓库没有番茄畅听曲库的授权接口，所以数据来自 [MusicCatalog] 的示例
/// 曲目。要接真实接口时替换 `tracks` 的来源即可，播放和 UI 逻辑不用动。
class MusicPage extends StatefulWidget {
  const MusicPage({
    super.key,
    this.tracks = MusicCatalog.tracks,
    this.playerFactory,
  });

  final List<MusicTrack> tracks;
  final MusicPlayer Function()? playerFactory;

  @override
  State<MusicPage> createState() => _MusicPageState();
}

class _MusicPageState extends State<MusicPage> {
  late final MusicPlayer _player;
  StreamSubscription<Duration>? _positionSub;
  StreamSubscription<Duration>? _durationSub;
  StreamSubscription<bool>? _playingSub;
  StreamSubscription<bool>? _completedSub;
  StreamSubscription<Object>? _errorSub;

  int _currentIndex = 0;
  bool _playing = false;
  bool _loading = false;
  String? _error;
  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;

  @override
  void initState() {
    super.initState();
    _player = widget.playerFactory?.call() ?? NativeMusicPlayer();
    _positionSub = _player.positionStream.listen((value) {
      if (mounted) setState(() => _position = value);
    });
    _durationSub = _player.durationStream.listen((value) {
      if (mounted) setState(() => _duration = value);
    });
    _playingSub = _player.playingStream.listen((value) {
      if (mounted) setState(() => _playing = value);
    });
    _completedSub = _player.completedStream.listen((completed) {
      if (mounted && completed && !_loading) _next();
    });
    _errorSub = _player.errorStream.listen((error) {
      if (mounted) setState(() => _error = '播放失败：$error');
    });
  }

  @override
  void dispose() {
    _positionSub?.cancel();
    _durationSub?.cancel();
    _playingSub?.cancel();
    _completedSub?.cancel();
    _errorSub?.cancel();
    unawaited(_player.dispose());
    super.dispose();
  }

  Future<void> _openTrack(int index) async {
    if (index < 0 || index >= widget.tracks.length || _loading) return;
    setState(() {
      _currentIndex = index;
      _loading = true;
      _error = null;
      _position = Duration.zero;
      _duration = Duration.zero;
    });
    final track = widget.tracks[index];
    try {
      await _player.open(track.url, '');
      await _player.play();
    } catch (error) {
      if (mounted) setState(() => _error = '播放失败：$error');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _togglePlay() async {
    if (_loading) return;
    try {
      if (_playing) {
        await _player.pause();
      } else {
        await _player.play();
      }
    } catch (error) {
      if (mounted) setState(() => _error = '播放失败：$error');
    }
  }

  void _next() {
    if (widget.tracks.isEmpty) return;
    _openTrack((_currentIndex + 1) % widget.tracks.length);
  }

  void _previous() {
    if (widget.tracks.isEmpty) return;
    _openTrack((_currentIndex - 1 + widget.tracks.length) % widget.tracks.length);
  }

  @override
  Widget build(BuildContext context) {
    final palette = HomePalette.of(context);
    return Scaffold(
      backgroundColor: palette.canvas,
      appBar: AppBar(
        title: const Text('音乐'),
        backgroundColor: palette.canvas,
        foregroundColor: palette.ink,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
      ),
      body: SafeArea(
        top: false,
        child: Column(
          children: [
            if (_error != null)
              Container(
                width: double.infinity,
                margin: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                decoration: BoxDecoration(
                  color: palette.soft,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: palette.line),
                ),
                child: Text(
                  _error!,
                  style: TextStyle(fontSize: 12, color: palette.accentText),
                ),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '番茄畅听 · 音乐',
                          style: TextStyle(
                            fontSize: 18,
                            fontWeight: FontWeight.w700,
                            color: palette.ink,
                          ),
                        ),
                        const SizedBox(height: 3),
                        Text(
                          '示例歌单 · ${widget.tracks.length} 首',
                          style: TextStyle(fontSize: 11, color: palette.muted),
                        ),
                      ],
                    ),
                  ),
                  Icon(LucideIcons.audio_lines, size: 18, color: palette.muted),
                ],
              ),
            ),
            Expanded(
              child: ListView.separated(
                key: const ValueKey('music_track_list'),
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                itemCount: widget.tracks.length,
                separatorBuilder: (_, __) => const SizedBox(height: 8),
                itemBuilder: (_, index) => _trackRow(index, palette),
              ),
            ),
            _miniPlayer(palette),
          ],
        ),
      ),
    );
  }

  Widget _trackRow(int index, HomePalette palette) {
    final track = widget.tracks[index];
    final selected = index == _currentIndex;
    return HomePressable(
      key: ValueKey('music_track_$index'),
      onTap: () => _openTrack(index),
      borderRadius: BorderRadius.circular(12),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
        decoration: BoxDecoration(
          color: selected ? palette.soft : palette.surface,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: selected ? palette.mark : palette.line),
        ),
        child: Row(
          children: [
            Container(
              width: 42,
              height: 42,
              decoration: BoxDecoration(
                color: selected ? HomePalette.accent : palette.soft,
                borderRadius: BorderRadius.circular(8),
              ),
              child: Icon(
                LucideIcons.audio_lines,
                size: 18,
                color: selected ? Colors.white : palette.muted,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    track.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                      color: palette.ink,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '${track.artist} · ${track.album}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 11, color: palette.muted),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            if (selected && _loading)
              SizedBox.square(
                dimension: 18,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  color: HomePalette.accent,
                ),
              )
            else
              Icon(
                selected && _playing
                    ? LucideIcons.audio_lines
                    : LucideIcons.play,
                size: 16,
                color: selected ? palette.accentText : palette.muted,
              ),
          ],
        ),
      ),
    );
  }

  Widget _miniPlayer(HomePalette palette) {
    final track = widget.tracks.isEmpty ? null : widget.tracks[_currentIndex];
    final progress = _duration.inMilliseconds > 0
        ? (_position.inMilliseconds / _duration.inMilliseconds).clamp(0.0, 1.0)
        : 0.0;
    return Container(
      key: const ValueKey('music_mini_player'),
      decoration: BoxDecoration(
        color: palette.surface,
        border: Border(top: BorderSide(color: palette.line)),
      ),
      padding: const EdgeInsets.fromLTRB(16, 8, 12, 10),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          LinearProgressIndicator(
            value: progress.toDouble(),
            minHeight: 2,
            color: HomePalette.accent,
            backgroundColor: palette.line,
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      track?.title ?? '暂无曲目',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: palette.ink,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      '${_format(_position)} / ${_format(_duration)}',
                      style: TextStyle(fontSize: 10, color: palette.muted),
                    ),
                  ],
                ),
              ),
              IconButton(
                key: const ValueKey('music_previous'),
                tooltip: '上一首',
                onPressed: widget.tracks.isEmpty ? null : _previous,
                icon: Icon(
                  LucideIcons.skip_back,
                  size: 19,
                  color: palette.ink,
                ),
              ),
              IconButton(
                key: const ValueKey('music_play_pause'),
                tooltip: _playing ? '暂停' : '播放',
                onPressed: widget.tracks.isEmpty || _loading ? null : _togglePlay,
                icon: Icon(
                  _playing ? LucideIcons.pause : LucideIcons.play,
                  size: 22,
                  color: HomePalette.accent,
                ),
              ),
              IconButton(
                key: const ValueKey('music_next'),
                tooltip: '下一首',
                onPressed: widget.tracks.isEmpty ? null : _next,
                icon: Icon(
                  LucideIcons.skip_forward,
                  size: 19,
                  color: palette.ink,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  static String _format(Duration value) {
    final minutes = value.inMinutes.remainder(60).toString().padLeft(2, '0');
    final seconds = value.inSeconds.remainder(60).toString().padLeft(2, '0');
    return '$minutes:$seconds';
  }
}
