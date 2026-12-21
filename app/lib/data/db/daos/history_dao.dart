import 'package:drift/drift.dart';

import '../app_database.dart';

/// Cache of the daemon's conversation history, one day at a time.
class HistoryDao {
  HistoryDao(this._db);

  final AppDatabase _db;

  static const _fetchedAtPrefix = 'history.fetchedAt.';

  /// Replaces every cached turn of [date] with [rows].
  ///
  /// Runs in a transaction so a failed insert never leaves the day half
  /// deleted; [fetchedAt] records when the daemon served the data.
  Future<void> replaceDay(
    String date,
    List<HistoryEntryRow> rows,
    DateTime fetchedAt,
  ) {
    return _db.transaction(() async {
      await (_db.delete(
        _db.historyEntries,
      )..where((t) => t.day.equals(date))).go();
      await _db.batch((b) => b.insertAll(_db.historyEntries, rows));
      await _db.kvDao.write(
        '$_fetchedAtPrefix$date',
        fetchedAt.toIso8601String(),
      );
    });
  }

  Future<List<HistoryEntryRow>> entriesForDay(String date) {
    return (_db.select(_db.historyEntries)
          ..where((t) => t.day.equals(date))
          ..orderBy([(t) => OrderingTerm.asc(t.ordinal)]))
        .get();
  }

  Future<DateTime?> fetchedAtFor(String date) async {
    final raw = await _db.kvDao.read('$_fetchedAtPrefix$date');
    return raw == null ? null : DateTime.parse(raw);
  }
}
