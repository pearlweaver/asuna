import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:asuna/data/db/app_database.dart';
import 'package:asuna/data/db/daos/kv_dao.dart';

/// Which theme the app should use.
///
/// App-level on purpose: the settings repository must not depend on Flutter's
/// `ThemeMode`, which lives in the UI layer.
enum AppThemeMode { system, light, dark }

/// User-facing app settings, immutable so a saved snapshot can be shared.
class AppSettings {
  const AppSettings({
    this.serverUrl = defaultServerUrl,
    this.themeMode = AppThemeMode.system,
    this.ttsAutoplay = true,
    this.notificationsEnabled = true,
  });

  /// Default URL of the daemon: local, plain HTTP on the loopback interface.
  static const String defaultServerUrl = 'http://127.0.0.1:8443';

  final String serverUrl;
  final AppThemeMode themeMode;
  final bool ttsAutoplay;
  final bool notificationsEnabled;

  AppSettings copyWith({
    String? serverUrl,
    AppThemeMode? themeMode,
    bool? ttsAutoplay,
    bool? notificationsEnabled,
  }) => AppSettings(
    serverUrl: serverUrl ?? this.serverUrl,
    themeMode: themeMode ?? this.themeMode,
    ttsAutoplay: ttsAutoplay ?? this.ttsAutoplay,
    notificationsEnabled: notificationsEnabled ?? this.notificationsEnabled,
  );
}

/// Loads and saves [AppSettings] in the database's key/value table.
///
/// [load] reads every key, falling back to the defaults in [AppSettings] for
/// keys that were never written; [save] writes them all.
class SettingsRepository {
  SettingsRepository({required this._kv});

  static const String _serverUrlKey = 'settings.serverUrl';
  static const String _themeModeKey = 'settings.themeMode';
  static const String _ttsAutoplayKey = 'settings.ttsAutoplay';
  static const String _notificationsEnabledKey =
      'settings.notificationsEnabled';

  final KvDao _kv;

  AppSettings _current = const AppSettings();

  /// The most recently loaded or saved settings.
  ///
  /// Before the first [load] this is [AppSettings]' defaults.
  AppSettings get current => _current;

  /// Reads all persisted settings, replacing [current].
  Future<void> load() async {
    final serverUrl = await _kv.read(_serverUrlKey);
    final themeMode = await _kv.read(_themeModeKey);
    final ttsAutoplay = await _kv.read(_ttsAutoplayKey);
    final notificationsEnabled = await _kv.read(_notificationsEnabledKey);
    final defaults = const AppSettings();
    _current = AppSettings(
      serverUrl: serverUrl ?? defaults.serverUrl,
      themeMode:
          AppThemeMode.values.asNameMap()[themeMode] ?? defaults.themeMode,
      ttsAutoplay: _parseBool(ttsAutoplay, fallback: defaults.ttsAutoplay),
      notificationsEnabled: _parseBool(
        notificationsEnabled,
        fallback: defaults.notificationsEnabled,
      ),
    );
  }

  /// Persists [settings] and makes them [current].
  Future<void> save(AppSettings settings) async {
    await _kv.write(_serverUrlKey, settings.serverUrl);
    await _kv.write(_themeModeKey, settings.themeMode.name);
    await _kv.write(_ttsAutoplayKey, '${settings.ttsAutoplay}');
    await _kv.write(
      _notificationsEnabledKey,
      '${settings.notificationsEnabled}',
    );
    _current = settings;
  }

  bool _parseBool(String? value, {required bool fallback}) =>
      value == null ? fallback : bool.tryParse(value) ?? fallback;
}

/// The app-wide settings repository, backed by the database's key/value DAO.
final settingsRepositoryProvider = Provider<SettingsRepository>(
  (ref) => SettingsRepository(kv: ref.watch(databaseProvider).kvDao),
);
