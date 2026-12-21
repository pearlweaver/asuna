import '../app_database.dart';

/// Small key/value store used for cached metadata such as fetch timestamps.
///
/// This is a plain class composed over [AppDatabase] instead of a drift
/// `@DriftAccessor`: the pinned method name [delete] clashes with
/// `DatabaseAccessor.delete`, which Dart rejects at compile time.
class KvDao {
  KvDao(this._db);

  final AppDatabase _db;

  Future<String?> read(String key) async {
    final row = await (_db.select(
      _db.kvEntries,
    )..where((t) => t.key.equals(key))).getSingleOrNull();
    return row?.value;
  }

  Future<void> write(String key, String value) async {
    await _db
        .into(_db.kvEntries)
        .insertOnConflictUpdate(
          KvEntriesCompanion.insert(key: key, value: value),
        );
  }

  Future<void> delete(String key) async {
    await (_db.delete(_db.kvEntries)..where((t) => t.key.equals(key))).go();
  }
}
