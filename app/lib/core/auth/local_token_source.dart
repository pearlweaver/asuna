import 'dart:io';

/// A bearer token available without the gate password.
///
/// On Linux the daemon writes a device-local secret that only the same user
/// can read, so the app can authenticate silently; other platforms have no
/// such source.
abstract class LocalTokenSource {
  Future<String?> read();
}

/// No device-local token exists on this platform (Android).
class NoLocalTokenSource implements LocalTokenSource {
  const NoLocalTokenSource();

  @override
  Future<String?> read() async => null;
}

/// Reads the daemon's local token from `~/.config/perla/secrets/local-token`.///
/// The same file the daemon loads at startup (see its `auth.py`); a missing or
/// blank file simply means "no local token".
class LinuxLocalTokenSource implements LocalTokenSource {
  LinuxLocalTokenSource({String? path}) : _path = path ?? defaultPath;

  /// Path relative to the user's home directory.
  static const String relativePath = '.config/perla/secrets/local-token';

  /// `~/.config/perla/secrets/local-token`, or empty when `HOME` is unknown.
  static String get defaultPath {
    final home = Platform.environment['HOME'];
    if (home == null || home.isEmpty) return '';
    return '$home/$relativePath';
  }

  final String _path;

  @override
  Future<String?> read() async {
    if (_path.isEmpty) return null;
    final file = File(_path);
    try {
      if (!await file.exists()) return null;
      final token = (await file.readAsString()).trim();
      return token.isEmpty ? null : token;
    } on FileSystemException {
      return null;
    }
  }
}
