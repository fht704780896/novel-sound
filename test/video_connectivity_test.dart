import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/connectivity_status.dart';

void main() {
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  test('Android retains local-only playback when disconnected', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    expect(
      await videoNetworkIsOffline(
        probe: () async => (online: false, metered: false),
      ),
      isTrue,
    );
    expect(
      await videoNetworkIsOffline(
        probe: () async => (online: true, metered: true),
      ),
      isFalse,
    );
  });
}
