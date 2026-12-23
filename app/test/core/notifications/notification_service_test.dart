import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:asuna/core/clock.dart';
import 'package:asuna/core/notifications/notification_backend.dart';
import 'package:asuna/core/notifications/notification_service.dart';
import 'package:asuna/data/models/reminders.dart';

/// Fixed clock, pinned to the same instant the brief's snippet uses.
class _Clock implements Clock {
  _Clock([DateTime? now]) : _now = now ?? DateTime(2026, 12, 21, 10);

  final DateTime _now;

  @override
  DateTime now() => _now;
}

class _Backend implements NotificationBackend {
  _Backend({this.supportsScheduling = true});

  @override
  final bool supportsScheduling;

  final scheduled = <int, DateTime>{};
  final scheduledPayloads = <int, String>{};
  final shown = <String>[];
  final shownPayloads = <String?>[];
  final shownTitles = <String>[];
  final shownIds = <int>[];
  final cancelled = <int>[];
  final extras = <PendingNotification>[];
  bool failShows = false;

  @override
  Future<void> init() async {}

  @override
  Future<void> zonedSchedule({
    required int id,
    required String title,
    required String body,
    required String payload,
    required DateTime when,
  }) async {
    scheduled[id] = when;
    scheduledPayloads[id] = payload;
  }

  @override
  Future<void> show({
    required int id,
    required String title,
    required String body,
    String? payload,
  }) async {
    if (failShows) throw StateError('notifications unavailable');
    shown.add(body);
    shownTitles.add(title);
    shownIds.add(id);
    shownPayloads.add(payload);
  }

  @override
  Future<List<PendingNotification>> pending() async => [
    for (final e in scheduled.entries)
      PendingNotification(id: e.key, payload: 'reminder:${e.key}'),
    ...extras,
  ];

  @override
  Future<void> cancel(int id) async {
    cancelled.add(id);
    scheduled.remove(id);
  }
}

Reminder _r(String id, String due) =>
    Reminder(id: id, due: due, text: 't', overdue: false);

ReminderBuckets _buckets(List<Reminder> pending) =>
    ReminderBuckets(pending: pending, missed: [], delivered: []);

void main() {
  test('sync cancels every previously scheduled reminder and reschedules the pending ones', () async {
    final backend = _Backend();
    final s = NotificationService(backend: backend, clock: _Clock());
    await s.syncReminders(_buckets([_r('aa', '2026-12-21T18:00')]));
    expect(backend.scheduled.length, 1);
    expect(backend.scheduledPayloads.values.single, 'reminder:aa');

    await s.syncReminders(_buckets([_r('bb', '2026-12-22T09:00')]));
    expect(backend.scheduled.keys, [
      NotificationService.notificationIdFor('bb'),
    ]);
    expect(backend.scheduled.values.single, DateTime(2026, 12, 22, 9));
  });

  test('reminder ids map to stable, distinct notification ids', () {
    expect(
      NotificationService.notificationIdFor('aa'),
      NotificationService.notificationIdFor('aa'),
    );
    expect(
      NotificationService.notificationIdFor('aa'),
      isNot(NotificationService.notificationIdFor('bb')),
    );
  });

  test(
    'without scheduling support, due reminders fire from an in-memory timer',
    () {
      fakeAsync((async) {
        final backend = _Backend(supportsScheduling: false);
        final s = NotificationService(backend: backend, clock: _Clock());
        s.syncReminders(_buckets([_r('aa', '2026-12-21T10:01')]));
        async.flushMicrotasks();
        async.elapse(const Duration(minutes: 2));
        expect(backend.shown, isNotEmpty);
      });
    },
  );

  test('without scheduling support at most one timer is armed, for the next reminder', () {
    fakeAsync((async) {
      final backend = _Backend(supportsScheduling: false);
      final s = NotificationService(backend: backend, clock: _Clock());
      s.syncReminders(
        _buckets([_r('aa', '2026-12-21T10:01'), _r('bb', '2026-12-21T10:05')]),
      );
      async.flushMicrotasks();
      expect(async.nonPeriodicTimerCount, 1);

      async.elapse(const Duration(minutes: 2));
      expect(backend.shown, hasLength(1));
      expect(async.nonPeriodicTimerCount, 1);

      async.elapse(const Duration(minutes: 4));
      expect(backend.shown, hasLength(2));
      expect(async.nonPeriodicTimerCount, 0);
    });
  });

  test('only reminders with a future due time are scheduled', () async {
    final backend = _Backend();
    final s = NotificationService(backend: backend, clock: _Clock());
    await s.syncReminders(
      _buckets([_r('aa', '2026-12-21T09:00'), _r('bb', '2026-12-21T18:00')]),
    );
    expect(backend.scheduled.keys, [
      NotificationService.notificationIdFor('bb'),
    ]);
  });

  test('sync only cancels pending notifications that are reminders', () async {
    final backend = _Backend();
    backend.extras.add(
      const PendingNotification(id: 4242, payload: 'something-else'),
    );
    final s = NotificationService(backend: backend, clock: _Clock());
    await s.syncReminders(_buckets([_r('aa', '2026-12-21T18:00')]));
    await s.syncReminders(_buckets([]));
    expect(backend.cancelled, [NotificationService.notificationIdFor('aa')]);
  });

  test(
    'reply notifications are titled Asuna, one line, capped at 180 chars',
    () async {
      final backend = _Backend();
      final s = NotificationService(backend: backend, clock: _Clock());
      final ReplyNotifier notifier = s;

      await notifier.notifyReply('first line\n\nsecond   line');
      expect(backend.shownTitles.single, 'Asuna');
      expect(backend.shown.single, 'first line second line');

      await notifier.notifyReply('x' * 200);
      expect(backend.shown.last, hasLength(180));
      expect(backend.shown.last.endsWith('…'), isTrue);

      await notifier.notifyReply('short');
      expect(backend.shown.last, 'short');
    },
  );

  test('a reply carries its tier for the notification reply handler',
      () async {
    final backend = _Backend();
    final notifier = NotificationService(backend: backend, clock: _Clock());

    await notifier.notifyReply('from tier one');
    await notifier.notifyReply('from tier two', tier: 2);
    expect(backend.shownPayloads, ['reply:1', 'reply:2']);

    await notifier.notifyPrompt('Which file?', hint: 'Open Asuna');
    expect(backend.shownPayloads.last, isNull,
        reason: 'a prompt is not answerable by replying with text');
  });

  test('blank replies never notify', () async {
    final backend = _Backend();
    final notifier = NotificationService(backend: backend, clock: _Clock());

    await notifier.notifyReply('');
    await notifier.notifyReply('  \n\t ');
    expect(backend.shown, isEmpty);
  });

  test('consecutive identical replies notify once', () async {
    final backend = _Backend();
    final notifier = NotificationService(backend: backend, clock: _Clock());

    await notifier.notifyReply('Mm.');
    await notifier.notifyReply('Mm.');
    expect(backend.shown, ['Mm.']);

    await notifier.notifyReply('Sure.');
    await notifier.notifyReply('Mm.');
    expect(backend.shown, ['Mm.', 'Sure.', 'Mm.']);
  });

  test('prompt notifications carry the text and the action hint', () async {
    final backend = _Backend();
    final notifier = NotificationService(backend: backend, clock: _Clock());

    await notifier.notifyPrompt('Which file?', hint: 'Open Asuna to answer');

    expect(backend.shown.single, 'Which file? · Open Asuna to answer');
    expect(
      backend.shownIds.single,
      isNot(NotificationService.notificationIdFor('aa')),
      reason: 'a prompt never collides with a reminder',
    );
  });

  test('a failing notification backend never throws', () async {
    final backend = _Backend()..failShows = true;
    final notifier = NotificationService(backend: backend, clock: _Clock());

    await notifier.notifyReply('still fine');
    await notifier.notifyPrompt('hint', hint: 'Open Asuna to answer');
    expect(backend.shown, isEmpty);
  });

  test('the notifications toggle gates reply notifications', () async {
    final backend = _Backend();
    final service = NotificationService(backend: backend, clock: _Clock());
    var enabled = false;
    final gated = GatedReplyNotifier(inner: service, enabled: () => enabled);

    await gated.notifyReply('muted');
    expect(backend.shown, isEmpty);

    enabled = true;
    await gated.notifyReply('heard');
    expect(backend.shown.single, 'heard');
  });
}
