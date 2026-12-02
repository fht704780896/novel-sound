import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/native_secure_key_storage.dart';

/// The production factory now returns the native store directly: the legacy
/// `flutter_secure_storage` import source was removed after migration.
void main() {
  test('defaultSecureKeyStorage returns the native store', () {
    expect(defaultSecureKeyStorage(), isA<NativeSecureKeyStorage>());
  });
}
