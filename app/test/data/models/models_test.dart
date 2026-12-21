import 'package:flutter_test/flutter_test.dart';
import 'package:perla/data/models/actions.dart';
import 'package:perla/data/models/drive.dart';
import 'package:perla/data/models/history.dart';
import 'package:perla/data/models/reminders.dart';

void main() {
  test('history entry with file reference', () {
    final e = HistoryEntry.fromJson({
      'time': '14:02',
      'tier': 1,
      'source': 'remote',
      'input': 'in',
      'response': 'out',
      'file': {'filename': 'a.txt', 'id': '0123456789abcdef0123456789abcdef'},
      'voice': null,
    });
    expect(e.file!.filename, 'a.txt');
  });
  test('reminder buckets', () {
    final b = ReminderBuckets.fromJson({
      'pending': [
        {
          'id': 'a1b2',
          'due': '2026-12-21T18:00',
          'repeat': null,
          'text': 'call mom',
          'overdue': false,
        },
      ],
      'missed': [],
      'delivered': [],
    });
    expect(b.pending.single.text, 'call mom');
  });
  test('drive listing parses entries and tolerates null size', () {
    final l = DriveListing.fromJson({
      'path': 'docs',
      'entries': [
        {
          'name': 'a.txt',
          'is_dir': false,
          'size': 42,
          'modified': '2026-12-21T10:00:00',
        },
        {'name': 'sub', 'is_dir': true, 'size': null, 'modified': null},
      ],
    });
    expect(l.path, 'docs');
    expect(l.entries.first.size, 42);
    expect(l.entries.last.isDir, isTrue);
    expect(l.entries.last.size, 0);
  });
  test('scoped command and action result', () {
    final c = ScopedCommand.fromJson({'name': 'status', 'label': 'Status'});
    expect(c.name, 'status');
    expect(c.label, 'Status');
    final r = ActionResult.fromJson({'ok': true, 'output': 'done'});
    expect(r.ok, isTrue);
    expect(r.output, 'done');
    expect(r.error, isNull);
  });
  test('missing keys parse to defaults', () {
    final e = HistoryEntry.fromJson({});
    expect(e.time, '');
    expect(e.tier, 0);
    expect(e.file, isNull);
    expect(e.voice, isNull);
    expect(ReminderBuckets.fromJson({}).pending, isEmpty);
    expect(DriveListing.fromJson({}).entries, isEmpty);
  });
}
