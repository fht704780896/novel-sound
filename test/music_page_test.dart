import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:fqapp/models/music_track.dart';
import 'package:fqapp/pages/music_page.dart';
import 'package:fqapp/services/music_player.dart';

class _FakeMusicPlayer implements MusicPlayer {
  final _position = StreamController<Duration>.broadcast();
  final _duration = StreamController<Duration>.broadcast();
  final _playing = StreamController<bool>.broadcast();
  final _completed = StreamController<bool>.broadcast();
  final _error = StreamController<Object>.broadcast();

  final List<String> opened = [];
  int playCount = 0;
  int pauseCount = 0;

  @override
  Stream<Duration> get positionStream => _position.stream;

  @override
  Stream<Duration> get durationStream => _duration.stream;

  @override
  Stream<bool> get playingStream => _playing.stream;

  @override
  Stream<bool> get completedStream => _completed.stream;

  @override
  Stream<Object> get errorStream => _error.stream;

  @override
  Future<void> open(String url, String keyHex) async {
    opened.add(url);
  }

  @override
  Future<void> play() async {
    playCount++;
    _playing.add(true);
  }

  @override
  Future<void> pause() async {
    pauseCount++;
    _playing.add(false);
  }

  @override
  Future<void> seek(Duration position) async {
    _position.add(position);
  }

  void emitCompleted() => _completed.add(true);

  @override
  Future<void> dispose() async {
    await _position.close();
    await _duration.close();
    await _playing.close();
    await _completed.close();
    await _error.close();
  }
}

void main() {
  const tracks = [
    MusicTrack(
      id: 'a',
      title: '甲曲',
      artist: '甲',
      album: '示例',
      url: 'https://example.com/a.mp3',
    ),
    MusicTrack(
      id: 'b',
      title: '乙曲',
      artist: '乙',
      album: '示例',
      url: 'https://example.com/b.mp3',
    ),
  ];

  Future<void> pumpPage(WidgetTester tester, _FakeMusicPlayer player) async {
    await tester.pumpWidget(
      MaterialApp(home: MusicPage(tracks: tracks, playerFactory: () => player)),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('renders the catalog and opens a tapped track', (tester) async {
    final player = _FakeMusicPlayer();
    await pumpPage(tester, player);

    expect(find.byKey(const ValueKey('music_track_0')), findsOneWidget);
    expect(find.byKey(const ValueKey('music_track_1')), findsOneWidget);
    expect(find.text('乙曲'), findsOneWidget);
    expect(find.byKey(const ValueKey('music_mini_player')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('music_track_1')));
    await tester.pumpAndSettle();

    expect(player.opened, [tracks[1].url]);
    expect(player.playCount, 1);
  });

  testWidgets('play/pause button pauses the active track', (tester) async {
    final player = _FakeMusicPlayer();
    await pumpPage(tester, player);

    await tester.tap(find.byKey(const ValueKey('music_track_0')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('music_play_pause')));
    await tester.pumpAndSettle();

    expect(player.pauseCount, 1);
  });

  testWidgets('next button and completion both advance the track', (
    tester,
  ) async {
    final player = _FakeMusicPlayer();
    await pumpPage(tester, player);

    await tester.tap(find.byKey(const ValueKey('music_track_0')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('music_next')));
    await tester.pumpAndSettle();

    expect(player.opened, [tracks[0].url, tracks[1].url]);

    player.emitCompleted();
    await tester.pumpAndSettle();

    // 两首歌的列表循环回到第一首。
    expect(player.opened, [
      tracks[0].url,
      tracks[1].url,
      tracks[0].url,
    ]);
  });
}
