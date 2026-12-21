import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// Persistence for the daemon-issued session token.
///
/// The token is the app's only credential across restarts, so production
/// uses [SecureTokenStore]; [InMemoryTokenStore] keeps tests hermetic.
abstract class TokenStore {
  Future<String?> read();

  Future<void> write(String token);

  Future<void> clear();
}

/// [TokenStore] backed by the platform keystore via `flutter_secure_storage`.
class SecureTokenStore implements TokenStore {
  SecureTokenStore({FlutterSecureStorage? storage})
    : _storage = storage ?? const FlutterSecureStorage();

  /// Key the session token is stored under.
  static const String key = 'perla.sessionToken';

  final FlutterSecureStorage _storage;

  @override
  Future<String?> read() => _storage.read(key: key);

  @override
  Future<void> write(String token) => _storage.write(key: key, value: token);

  @override
  Future<void> clear() => _storage.delete(key: key);
}

/// Volatile [TokenStore] for tests and previews.
class InMemoryTokenStore implements TokenStore {
  String? _token;

  @override
  Future<String?> read() async => _token;

  @override
  Future<void> write(String token) async {
    _token = token;
  }

  @override
  Future<void> clear() async {
    _token = null;
  }
}
