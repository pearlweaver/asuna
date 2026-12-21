import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:perla/data/db/app_database.dart';

void main() {
  late AppDatabase db;
  setUp(() => db = AppDatabase.forTesting(NativeDatabase.memory()));
  tearDown(() => db.close());

  test('history day replace is idempotent and ordered', () async {
    final at = DateTime(2026, 12, 21, 10);
    await db.historyDao.replaceDay('2026-12-21', [
      const HistoryEntryRow(
        day: '2026-12-21',
        ordinal: 1,
        time: '09:01',
        tier: 1,
        source: 'remote',
        input: 'b',
        response: 'B',
      ),
      const HistoryEntryRow(
        day: '2026-12-21',
        ordinal: 0,
        time: '09:00',
        tier: 2,
        source: 'local',
        input: 'a',
        response: 'A',
      ),
    ], at);
    await db.historyDao.replaceDay('2026-12-21', [
      const HistoryEntryRow(
        day: '2026-12-21',
        ordinal: 0,
        time: '09:00',
        tier: 2,
        source: 'local',
        input: 'a',
        response: 'A',
      ),
    ], at);
    final rows = await db.historyDao.entriesForDay('2026-12-21');
    expect(rows.map((r) => r.input), ['a']);
    expect(await db.historyDao.fetchedAtFor('2026-12-21'), at);
  });

  test('outbox rows round-trip and list oldest first', () async {
    await db.outboxDao.insert(
      OutboxRow(
        id: '2',
        message: 'second',
        tier: 1,
        createdAt: DateTime(2026, 1, 1, 0, 1),
        attempts: 0,
        status: 'queued',
      ),
    );
    await db.outboxDao.insert(
      OutboxRow(
        id: '1',
        message: 'first',
        tier: 1,
        createdAt: DateTime(2026, 1, 1),
        attempts: 0,
        status: 'queued',
      ),
    );
    expect((await db.outboxDao.all()).map((r) => r.id), ['1', '2']);
  });

  test('kv entries read, overwrite and delete', () async {
    expect(await db.kvDao.read('missing'), isNull);
    await db.kvDao.write('a', '1');
    expect(await db.kvDao.read('a'), '1');
    await db.kvDao.write('a', '2');
    expect(await db.kvDao.read('a'), '2');
    await db.kvDao.delete('a');
    expect(await db.kvDao.read('a'), isNull);
  });

  test('reminders replace all and remember when they were fetched', () async {
    final at = DateTime(2026, 12, 21, 11);
    expect(await db.remindersDao.fetchedAt(), isNull);
    await db.remindersDao.replaceAll([
      const ReminderRow(
        bucket: 'today',
        id: 'b',
        due: '10:00',
        repeatToken: 'daily',
        body: 'walk',
        overdue: true,
        delivered: '2026-12-21T10:00:00.000',
      ),
      const ReminderRow(
        bucket: 'today',
        id: 'a',
        due: '09:00',
        body: 'tea',
        overdue: false,
      ),
    ], at);
    expect((await db.remindersDao.all()).map((r) => r.id).toSet(), {'a', 'b'});
    expect(await db.remindersDao.fetchedAt(), at);
    await db.remindersDao.replaceAll([
      const ReminderRow(
        bucket: 'today',
        id: 'a',
        due: '09:00',
        body: 'tea',
        overdue: false,
      ),
    ], at);
    expect((await db.remindersDao.all()).map((r) => r.id), ['a']);
  });

  test('drive listing upserts by path', () async {
    final at = DateTime(2026, 12, 21, 12);
    expect(await db.driveDao.listing('/'), isNull);
    await db.driveDao.upsertListing('/', '[{"name":"a"}]', at);
    await db.driveDao.upsertListing(
      '/',
      '[{"name":"b"}]',
      at.add(const Duration(minutes: 1)),
    );
    final row = await db.driveDao.listing('/');
    expect(row!.entriesJson, '[{"name":"b"}]');
    expect(row.fetchedAt, at.add(const Duration(minutes: 1)));
  });

  test('outbox update rewrites the row and delete removes it', () async {
    await db.outboxDao.insert(
      OutboxRow(
        id: '1',
        message: 'hi',
        tier: 2,
        createdAt: DateTime(2026, 1, 1),
        attempts: 0,
        status: 'queued',
        lastError: 'boom',
      ),
    );
    await db.outboxDao.update(
      OutboxRow(
        id: '1',
        message: 'hi',
        tier: 2,
        createdAt: DateTime(2026, 1, 1),
        attempts: 1,
        status: 'sent',
      ),
    );
    final row = (await db.outboxDao.all()).single;
    expect(row.attempts, 1);
    expect(row.status, 'sent');
    expect(row.lastError, isNull);
    await db.outboxDao.deleteById('1');
    expect(await db.outboxDao.all(), isEmpty);
  });
}
