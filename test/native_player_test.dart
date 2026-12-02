import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/audio_preferences.dart';
import 'package:fqapp/services/native_player.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _methods = MethodChannel('fqapp/native_player');
const _eventMethods = MethodChannel('fqapp/native_player/events');
const _codec = StandardMethodCodec();

void main() {
  late List<MethodCall> calls;
  Completer<Map<String, dynamic>>? createGate;
  Completer<void>? disposeGate;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    calls = [];
    createGate = null;
    disposeGate = null;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_eventMethods, (_) async => null);
    messenger.setMockMethodCallHandler(_methods, (call) async {
      calls.add(call);
      if (call.method == 'create') {
        return createGate?.future ?? Future.value({'playerId': 71});
      }
      if (call.method == 'dispose') await disposeGate?.future;
      return null;
    });
  });

  void nativeTest(
    String name,
    Future<void> Function(WidgetTester, NativePlayer) body,
  ) {
    testWidgets(name, (tester) async {
      final player = NativePlayer();
      try {
        await body(tester, player);
      } finally {
        if (createGate != null && !createGate!.isCompleted) {
          createGate!.complete({'playerId': 71});
        }
        if (disposeGate != null && !disposeGate!.isCompleted) {
          disposeGate!.complete();
        }
        await player.dispose();
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        await messenger.handlePlatformMessage(_eventMethods.name, null, (_) {});
        await tester.pump(const Duration(seconds: 31));
        messenger.setMockMethodCallHandler(_methods, null);
        messenger.setMockMethodCallHandler(_eventMethods, null);
      }
    });
  }

  testWidgets('audio players request the built-in rate engine on create', (
    tester,
  ) async {
    AudioPreferences.instance.resetForTest();
    final player = NativePlayer(audioOnly: true);
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_eventMethods, (_) async => null);
    messenger.setMockMethodCallHandler(_methods, (call) async {
      calls.add(call);
      return call.method == 'create' ? {'playerId': 71} : null;
    });
    try {
      final creation = player.create('https://example.invalid/listen.mp3', '');
      await tester.pump();
      await _sendEvent({'playerId': 71, 'type': 'created', 'value': 9});
      await tester.pump();
      expect(await creation, 9);
      final arguments =
          calls.firstWhere((call) => call.method == 'create').arguments
              as Map<Object?, Object?>;
      expect(arguments['audioOnly'], true);
      expect(arguments['audioRateEngine'], 'builtIn');
    } finally {
      await player.dispose();
      await tester.pump();
      await messenger.handlePlatformMessage(_eventMethods.name, null, (_) {});
      await tester.pump(const Duration(seconds: 31));
      messenger.setMockMethodCallHandler(_methods, null);
      messenger.setMockMethodCallHandler(_eventMethods, null);
      AudioPreferences.instance.resetForTest();
    }
  });

  // 视频播放器不带这两个键：老客户端的 create 参数与视频变速行为都不变。
  nativeTest('video players never send the audio rate engine', (
    tester,
    player,
  ) async {
    await _createPlayer(tester, player);
    final arguments =
        calls.firstWhere((call) => call.method == 'create').arguments
            as Map<Object?, Object?>;
    expect(arguments.containsKey('audioOnly'), false);
    expect(arguments.containsKey('audioRateEngine'), false);
  });
}

Future<void> _createPlayer(WidgetTester tester, NativePlayer player) async {
  final creation = player.create('https://example.invalid/video.mp4', '');
  await tester.pump();
  await _sendEvent({'playerId': 71, 'type': 'created', 'value': 9});
  await _sendEvent({'playerId': 71, 'type': 'duration', 'value': 120000});
  await tester.pump();
  await creation;
}

Future<void> _sendEvent(Map<String, dynamic> event) =>
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(
          _eventMethods.name,
          _codec.encodeSuccessEnvelope(event),
          (_) {},
        );
