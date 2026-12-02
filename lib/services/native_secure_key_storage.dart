import 'platform_channel.dart';
import 'secure_key_storage.dart';

/// Android implementation of [SecureKeyStorage]:
/// `fqapp/secure_keys` → `SecureKeyPlugin` (AndroidKeyStore AES-GCM).
///
/// Key material never leaves the OS-protected store: nothing here writes
/// plaintext keys to preferences or to the app support directory.
class NativeSecureKeyStorage implements SecureKeyStorage {
  const NativeSecureKeyStorage({SecureKeyStorage? mobile})
    : _backend = mobile ?? const MethodChannelSecureKeyStorage();

  final SecureKeyStorage _backend;

  /// Android always has an OS-backed store.
  bool get isSupported => true;

  @override
  Future<String?> read(String key) => _backend.read(key);

  @override
  Future<void> write(String key, String value) => _backend.write(key, value);

  @override
  Future<void> delete(String key) => _backend.delete(key);
}

/// Android backend: one MethodChannel into the app's own Kotlin code, so no
/// third-party plugin is involved and the app module keeps compiling with
/// Built-in Kotlin.
class MethodChannelSecureKeyStorage implements SecureKeyStorage {
  const MethodChannelSecureKeyStorage();

  static const _channel = AppMethodChannel('fqapp/secure_keys');

  @override
  Future<String?> read(String key) =>
      _channel.invokeMethod<String>('read', {'key': key});

  @override
  Future<void> write(String key, String value) =>
      _channel.invokeMethod<void>('write', {'key': key, 'value': value});

  @override
  Future<void> delete(String key) =>
      _channel.invokeMethod<void>('delete', {'key': key});
}

/// What the app uses in production: the platform-native store. The legacy
/// `flutter_secure_storage` import source was removed after every in-field
/// install migrated; see `DEVELOPMENT.md` →「本机密钥库」.
SecureKeyStorage defaultSecureKeyStorage() => const NativeSecureKeyStorage();
