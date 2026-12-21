import 'package:drift/drift.dart';

import '../app_database.dart';

/// Cache of the daemon's reminder list.
class RemindersDao {
  RemindersDao(this._db);

  final AppDatabase _db;

  static const _fetchedAtKey = 'reminders.fetchedAt';

  /// Replaces the whole cached list with [rows], recording [fetchedAt].
  Future<void> replaceAll(List<ReminderRow> rows, DateTime fetchedAt) {
    return _db.transaction(() async {
      await _db.delete(_db.cachedReminders).go();
      await _db.batch((b) => b.insertAll(_db.cachedReminders, rows));
      await _db.kvDao.write(_fetchedAtKey, fetchedAt.toIso8601String());
    });
  }

  Future<List<ReminderRow>> all() {
    return (_db.select(_db.cachedReminders)..orderBy([
          (t) => OrderingTerm.asc(t.bucket),
          (t) => OrderingTerm.asc(t.id),
        ]))
        .get();
  }

  Future<DateTime?> fetchedAt() async {
    final raw = await _db.kvDao.read(_fetchedAtKey);
    return raw == null ? null : DateTime.parse(raw);
  }
}
