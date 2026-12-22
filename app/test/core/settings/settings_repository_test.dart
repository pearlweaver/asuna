import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:asuna/core/settings/settings_repository.dart';
import 'package:asuna/data/db/app_database.dart';

void main() {
  test('defaults, then round-trip', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final repo = SettingsRepository(kv: db.kvDao);
    await repo.load();
    expect(repo.current.serverUrl, 'http://127.0.0.1:8443');
    expect(repo.current.themeMode, AppThemeMode.system);
    await repo.save(
      repo.current.copyWith(
        serverUrl: 'http://100.64.0.2:8443',
        themeMode: AppThemeMode.dark,
      ),
    );
    final again = SettingsRepository(kv: db.kvDao);
    await again.load();
    expect(again.current.serverUrl, 'http://100.64.0.2:8443');
    expect(again.current.themeMode, AppThemeMode.dark);
  });

  test('boolean settings default to on and round-trip when off', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final repo = SettingsRepository(kv: db.kvDao);
    await repo.load();
    expect(repo.current.ttsAutoplay, isTrue);
    expect(repo.current.notificationsEnabled, isTrue);
    await repo.save(
      repo.current.copyWith(ttsAutoplay: false, notificationsEnabled: false),
    );
    final again = SettingsRepository(kv: db.kvDao);
    await again.load();
    expect(again.current.ttsAutoplay, isFalse);
    expect(again.current.notificationsEnabled, isFalse);
  });
}
