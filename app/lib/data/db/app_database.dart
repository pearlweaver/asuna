import 'package:drift/drift.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'daos/drive_dao.dart';
import 'daos/history_dao.dart';
import 'daos/kv_dao.dart';
import 'daos/outbox_dao.dart';
import 'daos/reminders_dao.dart';
import 'tables.dart';

part 'app_database.g.dart';

/// The app's SQLite database: a cache of daemon data plus the send outbox.
@DriftDatabase(
  tables: [
    HistoryEntries,
    CachedReminders,
    DriveListings,
    OutboxItems,
    KvEntries,
  ],
)
class AppDatabase extends _$AppDatabase {
  AppDatabase(super.e);

  /// An isolated database for tests, usually over an in-memory executor.
  AppDatabase.forTesting(QueryExecutor e) : this(e);

  late final KvDao kvDao = KvDao(this);
  late final HistoryDao historyDao = HistoryDao(this);
  late final RemindersDao remindersDao = RemindersDao(this);
  late final DriveDao driveDao = DriveDao(this);
  late final OutboxDao outboxDao = OutboxDao(this);

  @override
  int get schemaVersion => 1;
}

/// The app-wide database.
///
/// Startup opens the database and overrides this provider in the root
/// `ProviderScope`; tests override it with an in-memory [AppDatabase].
final databaseProvider = Provider<AppDatabase>(
  (ref) => throw UnimplementedError(
    'databaseProvider must be overridden with an AppDatabase',
  ),
);
