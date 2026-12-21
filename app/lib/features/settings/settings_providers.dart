import 'package:drift/drift.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:perla/core/settings/settings_repository.dart';
import 'package:perla/data/db/app_database.dart';

/// The live [AppSettings] snapshot shared across features.
///
/// The repository persists; this notifier publishes each save so watchers
/// (the settings screen, the app's theme) rebuild immediately.
class SettingsNotifier extends Notifier<AppSettings> {
  @override
  AppSettings build() => ref.watch(settingsRepositoryProvider).current;

  /// Persists [next] and publishes it to every watcher.
  Future<void> save(AppSettings next) async {
    await ref.read(settingsRepositoryProvider).save(next);
    state = next;
  }

  /// Re-reads the persisted settings, e.g. after another screen changed them.
  Future<void> reload() async {
    await ref.read(settingsRepositoryProvider).load();
    state = ref.read(settingsRepositoryProvider).current;
  }
}

/// The app-wide settings snapshot.
final settingsNotifierProvider =
    NotifierProvider<SettingsNotifier, AppSettings>(SettingsNotifier.new);

/// Which theme the app should use, derived from the live settings.
final themeModeProvider = Provider<AppThemeMode>(
  (ref) => ref.watch(settingsNotifierProvider).themeMode,
);

/// What the offline cache currently holds, for the settings screen.
class CacheInfo {
  const CacheInfo({required this.historyDays, this.lastSync});

  /// Number of cached history days.
  final int historyDays;

  /// Most recent fetch time across the cached history, reminders and drive
  /// listings; null when nothing has ever been cached.
  final DateTime? lastSync;
}

/// Reads the cache footprint straight from the database.
final cacheInfoProvider = FutureProvider<CacheInfo>((ref) async {
  final db = ref.watch(databaseProvider);

  final dayCount = db.historyEntries.day.count(distinct: true);
  final row = await (db.selectOnly(
    db.historyEntries,
  )..addColumns([dayCount])).getSingle();

  DateTime? latest;
  void keep(DateTime? at) {
    if (at != null && (latest == null || at.isAfter(latest!))) latest = at;
  }

  final markers = await (db.select(
    db.kvEntries,
  )..where((t) => t.key.like('history.fetchedAt.%'))).get();
  for (final marker in markers) {
    keep(DateTime.tryParse(marker.value));
  }
  keep(DateTime.tryParse(await db.kvDao.read('reminders.fetchedAt') ?? ''));
  for (final listing in await db.select(db.driveListings).get()) {
    keep(listing.fetchedAt);
  }

  return CacheInfo(historyDays: row.read(dayCount) ?? 0, lastSync: latest);
});

/// Deletes the cached daemon data: history, reminders and drive listings.
///
/// The outbox holds client-originated work, not cache, so it is never
/// touched; neither are the settings stored in the key/value table.
Future<void> clearCache(AppDatabase db) async {
  await db.transaction(() async {
    await db.delete(db.historyEntries).go();
    await db.delete(db.cachedReminders).go();
    await db.delete(db.driveListings).go();
    // Fetch markers belong to the deleted caches: without them the UI would
    // report a sync that no longer has data behind it.
    await (db.delete(
      db.kvEntries,
    )..where((t) => t.key.like('history.fetchedAt.%'))).go();
    await (db.delete(
      db.kvEntries,
    )..where((t) => t.key.equals('reminders.fetchedAt'))).go();
  });
}
