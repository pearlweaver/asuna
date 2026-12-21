import 'package:drift/drift.dart';

/// One cached conversation turn of a history day.
///
/// The data class is named [HistoryEntryRow] so the domain layer stays free to
/// use `HistoryEntry`.
@DataClassName('HistoryEntryRow')
class HistoryEntries extends Table {
  TextColumn get day => text()();
  IntColumn get ordinal => integer()();
  TextColumn get time => text()();
  IntColumn get tier => integer()();
  TextColumn get source => text()();
  TextColumn get input => text()();
  TextColumn get response => text()();
  TextColumn get fileJson => text().nullable()();
  TextColumn get voice => text().nullable()();

  @override
  Set<Column> get primaryKey => {day, ordinal};
}

/// A cached reminder as listed by the daemon.
@DataClassName('ReminderRow')
class CachedReminders extends Table {
  TextColumn get bucket => text()();
  TextColumn get id => text()();
  TextColumn get due => text()();
  TextColumn get repeatToken => text().nullable()();
  // Named `body` in Dart because `text` would clash with [Table.text]; the SQL
  // column keeps its natural name.
  TextColumn get body => text().named('text')();
  BoolColumn get overdue => boolean()();
  TextColumn get delivered => text().nullable()();

  @override
  Set<Column> get primaryKey => {bucket, id};
}

/// A cached directory listing of the daemon's drive.
@DataClassName('DriveListingRow')
class DriveListings extends Table {
  TextColumn get path => text()();
  TextColumn get entriesJson => text()();
  DateTimeColumn get fetchedAt => dateTime()();

  @override
  Set<Column> get primaryKey => {path};
}

/// A message waiting to be sent to the daemon.
@DataClassName('OutboxRow')
class OutboxItems extends Table {
  TextColumn get id => text()();
  TextColumn get message => text()();
  IntColumn get tier => integer()();
  DateTimeColumn get createdAt => dateTime()();
  IntColumn get attempts => integer().withDefault(const Constant(0))();
  TextColumn get lastError => text().nullable()();
  TextColumn get status => text()();

  @override
  Set<Column> get primaryKey => {id};
}

/// Generic key/value storage for small pieces of cached state.
@DataClassName('KvRow')
class KvEntries extends Table {
  TextColumn get key => text()();
  TextColumn get value => text()();

  @override
  Set<Column> get primaryKey => {key};
}
