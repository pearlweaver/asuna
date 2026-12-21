import 'package:drift/drift.dart';

import '../app_database.dart';

/// Persistent queue of messages waiting to reach the daemon.
///
/// This is a plain class composed over [AppDatabase] instead of a drift
/// `@DriftAccessor`: the pinned method name [update] clashes with
/// `DatabaseAccessor.update`, which Dart rejects at compile time.
class OutboxDao {
  OutboxDao(this._db);

  final AppDatabase _db;

  Future<void> insert(OutboxRow row) => _db.into(_db.outboxItems).insert(row);

  /// All queued rows, oldest first, so sends preserve their order.
  Future<List<OutboxRow>> all() {
    return (_db.select(
      _db.outboxItems,
    )..orderBy([(t) => OrderingTerm.asc(t.createdAt)])).get();
  }

  /// Rewrites [row] by primary key, including fields that are now null.
  Future<void> update(OutboxRow row) async {
    await _db.update(_db.outboxItems).replace(row);
  }

  Future<void> deleteById(String id) async {
    await (_db.delete(_db.outboxItems)..where((t) => t.id.equals(id))).go();
  }
}
