import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:asuna/core/api/api_client.dart';
import 'package:asuna/core/clock.dart';
import 'package:asuna/core/connectivity/connectivity_controller.dart';
import 'package:asuna/core/notifications/notification_backend.dart';
import 'package:asuna/core/notifications/notification_service.dart';
import 'package:asuna/core/settings/settings_repository.dart';
import 'package:asuna/data/db/app_database.dart';
import 'package:asuna/data/models/actions.dart';
import 'package:asuna/data/models/reminders.dart';
import 'package:asuna/data/repositories/cached.dart';
import 'package:asuna/data/repositories/reminders_repository.dart';
import 'package:asuna/features/reminders/reminders_providers.dart';
import 'package:asuna/features/reminders/reminders_screen.dart';
import 'package:asuna/ui/theme/sao_theme.dart';
import 'package:asuna/ui/widgets/sao_window.dart';

/// A pinned "now" so the default due time renders deterministically.
class _FixedClock implements Clock {
  _FixedClock(this.fixed);

  final DateTime fixed;

  @override
  DateTime now() => fixed;
}

/// The fakes never reach the network, but the repository constructor needs a
/// reachability seam.
class _Offline implements OnlineStatus {
  @override
  bool get isOnline => false;
}

/// Fake of the concrete repository: every read and mutation returns the queued
/// result and records the request, so the screen never touches the network.
class _FakeRemindersRepository extends RemindersRepository {
  _FakeRemindersRepository(AppDatabase db, Clock clock)
    : super(
        api: ApiClient(dio: Dio(BaseOptions(baseUrl: 'http://x'))),
        db: db,
        online: _Offline(),
        clock: clock,
      );

  Cached<ReminderBuckets> loadResult = const Cached(
    value: ReminderBuckets(pending: [], missed: [], delivered: []),
  );
  ActionResult createResult = const ActionResult(ok: true, output: 'r9');
  ActionResult editResult = const ActionResult(ok: true, output: 'aa');
  ActionResult cancelResult = const ActionResult(ok: true, output: 'aa');

  int loadCalls = 0;
  final List<({String text, String due, String? repeat})> creates = [];
  final List<({String id, String? text, String? due, String? repeat})> edits = [];
  final List<String> cancels = [];

  @override
  Future<Cached<ReminderBuckets>> load({bool refresh = false}) async {
    loadCalls++;
    return loadResult;
  }

  @override
  Future<ActionResult> create({
    required String text,
    required String due,
    String? repeat,
  }) async {
    creates.add((text: text, due: due, repeat: repeat));
    return createResult;
  }

  @override
  Future<ActionResult> edit({
    required String id,
    String? text,
    String? due,
    String? repeat,
  }) async {
    edits.add((id: id, text: text, due: due, repeat: repeat));
    return editResult;
  }

  @override
  Future<ActionResult> cancel(String id) async {
    cancels.add(id);
    return cancelResult;
  }
}

/// The platform stub behind the fake service; it is never used.
class _NoopBackend implements NotificationBackend {
  @override
  bool get supportsScheduling => true;

  @override
  Future<void> init() async {}

  @override
  Future<void> zonedSchedule({
    required int id,
    required String title,
    required String body,
    required String payload,
    required DateTime when,
  }) async {}

  @override
  Future<void> show({
    required int id,
    required String title,
    required String body,
    String? payload,
  }) async {}

  @override
  Future<List<PendingNotification>> pending() async => const [];

  @override
  Future<void> cancel(int id) async {}
}

/// Records every resync the screen triggers.
class _FakeNotificationService extends NotificationService {
  _FakeNotificationService(Clock clock)
    : super(backend: _NoopBackend(), clock: clock);

  final List<ReminderBuckets> synced = [];

  @override
  Future<void> syncReminders(ReminderBuckets buckets) async {
    synced.add(buckets);
  }
}

Reminder reminder(
  String id, {
  String due = '2026-12-21T18:00',
  String text = 'water plants',
  bool overdue = false,
  String? delivered,
}) => Reminder(
  id: id,
  due: due,
  text: text,
  overdue: overdue,
  delivered: delivered,
);

void main() {
  late AppDatabase db;
  late _FixedClock clock;
  late _FakeRemindersRepository repo;
  late _FakeNotificationService notifications;

  setUp(() {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    clock = _FixedClock(DateTime(2026, 12, 21, 10));
    repo = _FakeRemindersRepository(db, clock);
    notifications = _FakeNotificationService(clock);
    repo.loadResult = Cached(
      value: ReminderBuckets(
        pending: [reminder('aa')],
        missed: const [],
        delivered: const [],
      ),
    );
  });

  tearDown(() => db.close());

  Future<void> pumpReminders(
    WidgetTester tester, {
    bool notificationsEnabled = true,
  }) async {
    final settings = SettingsRepository(kv: db.kvDao);
    await settings.save(
      AppSettings(notificationsEnabled: notificationsEnabled),
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          remindersRepositoryProvider.overrideWithValue(repo),
          notificationServiceProvider.overrideWithValue(notifications),
          remindersClockProvider.overrideWithValue(clock),
          settingsRepositoryProvider.overrideWithValue(settings),
        ],
        child: MaterialApp(theme: Sao.dark, home: const RemindersScreen()),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('pending reminders render with due times and overdue marking', (
    tester,
  ) async {
    repo.loadResult = Cached(
      value: ReminderBuckets(
        pending: [
          reminder('aa', due: '2026-12-21T18:00', text: 'water plants'),
          reminder(
            'bb',
            due: '2026-12-21T09:00',
            text: 'late thing',
            overdue: true,
          ),
        ],
        missed: [reminder('cc', due: '2026-12-20T09:00', text: 'missed one')],
        delivered: [
          reminder(
            'dd',
            due: '2026-12-20T08:00',
            text: 'done one',
            delivered: '2026-12-20T08:01',
          ),
        ],
      ),
    );
    await pumpReminders(tester);

    expect(find.text('PENDING'), findsOneWidget);
    expect(find.text('MISSED'), findsOneWidget);
    expect(find.text('DELIVERED'), findsOneWidget);
    expect(find.text('water plants'), findsOneWidget);
    expect(find.text('late thing'), findsOneWidget);
    expect(find.text('missed one'), findsOneWidget);
    expect(find.text('done one'), findsOneWidget);

    expect(find.text('12-21 18:00'), findsOneWidget);
    final normalDue = tester.widget<Text>(find.text('12-21 18:00'));
    expect(normalDue.style?.color, SaoColors.dark.muted);

    // Overdue pending rows are danger-toned and carry the warning glyph.
    final overdueLabel = tester.widget<Text>(find.text('late thing'));
    expect(overdueLabel.style?.color, SaoColors.dark.danger);
    final overdueDue = tester.widget<Text>(find.text('12-21 09:00'));
    expect(overdueDue.style?.color, SaoColors.dark.danger);
    expect(find.byKey(const ValueKey('reminder-overdue-bb')), findsOneWidget);
    expect(find.byKey(const ValueKey('reminder-overdue-aa')), findsNothing);

    // Upcoming pending rows keep the normal text colour.
    final normalLabel = tester.widget<Text>(find.text('water plants'));
    expect(normalLabel.style?.color, SaoColors.dark.text);

    // Live data carries no cached banner.
    expect(find.byKey(const ValueKey('reminders-cached')), findsNothing);
  });

  testWidgets('create, edit and cancel controls render on every platform', (
    tester,
  ) async {
    await pumpReminders(tester);

    expect(find.byKey(const ValueKey('reminder-create')), findsOneWidget);
    expect(find.byKey(const ValueKey('reminder-edit-aa')), findsOneWidget);
    expect(find.byKey(const ValueKey('reminder-cancel-aa')), findsOneWidget);
    expect(
      find.byKey(const ValueKey('reminders-desktop-only')),
      findsNothing,
    );
    expect(find.text('NEW REMINDER'), findsOneWidget);
  });

  testWidgets('editing prefills the composer and saves the changes', (
    tester,
  ) async {
    await pumpReminders(tester);

    await tester.tap(find.byKey(const ValueKey('reminder-edit-aa')));
    await tester.pumpAndSettle();

    expect(find.text('EDIT REMINDER'), findsOneWidget);
    expect(find.byKey(const ValueKey('reminder-save')), findsOneWidget);
    expect(find.byKey(const ValueKey('reminder-create')), findsNothing);
    expect(find.byKey(const ValueKey('reminder-edit-cancel')), findsOneWidget);
    TextField field(Key key) => tester.widget<TextField>(find.byKey(key));
    expect(field(const ValueKey('reminder-text')).controller!.text,
        'water plants');
    expect(find.text('2026-12-21 18:00'), findsOneWidget);

    await tester.enterText(
      find.byKey(const ValueKey('reminder-text')),
      'water the ferns',
    );
    await tester.tap(find.byKey(const ValueKey('reminder-save')));
    await tester.pumpAndSettle();

    expect(repo.edits, hasLength(1));
    final edit = repo.edits.single;
    expect(edit.id, 'aa');
    expect(edit.text, 'water the ferns');
    expect(edit.due, '2026-12-21T18:00');
    expect(edit.repeat, isEmpty, reason: 'an empty repeat clears it');
    expect(repo.loadCalls, 2);

    // The composer is back to create mode.
    expect(find.text('NEW REMINDER'), findsOneWidget);
    expect(find.byKey(const ValueKey('reminder-create')), findsOneWidget);
  });

  testWidgets('an edit can change the due time and repeat', (tester) async {
    repo.loadResult = Cached(
      value: ReminderBuckets(
        pending: [
          const Reminder(
            id: 'aa',
            due: '2026-12-21T18:00',
            repeat: 'daily',
            text: 'water plants',
          ),
        ],
        missed: const [],
        delivered: const [],
      ),
    );
    await pumpReminders(tester);

    await tester.tap(find.byKey(const ValueKey('reminder-edit-aa')));
    await tester.pumpAndSettle();
    expect(find.text('daily'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('reminder-due')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('reminder-due-date-field')),
      '2026-12-24',
    );
    await tester.enterText(
      find.byKey(const ValueKey('reminder-due-time-field')),
      '07:45',
    );
    await tester.tap(find.byKey(const ValueKey('window-confirm')));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('reminder-save')));
    await tester.pumpAndSettle();

    expect(repo.edits.single.due, '2026-12-24T07:45');
    expect(repo.edits.single.repeat, 'daily');
  });

  testWidgets('cancelling an edit restores the create composer', (
    tester,
  ) async {
    await pumpReminders(tester);

    await tester.tap(find.byKey(const ValueKey('reminder-edit-aa')));
    await tester.pumpAndSettle();
    expect(find.text('EDIT REMINDER'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('reminder-edit-cancel')));
    await tester.pumpAndSettle();

    expect(find.text('NEW REMINDER'), findsOneWidget);
    expect(find.byKey(const ValueKey('reminder-create')), findsOneWidget);
    final field = tester.widget<TextField>(
      find.byKey(const ValueKey('reminder-text')),
    );
    expect(field.controller!.text, isEmpty);
    expect(repo.edits, isEmpty);
  });

  testWidgets('a failed edit shows the daemon error and stays in edit mode', (
    tester,
  ) async {
    repo.editResult = const ActionResult(ok: false, error: 'No pending reminder');
    await pumpReminders(tester);

    await tester.tap(find.byKey(const ValueKey('reminder-edit-aa')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('reminder-save')));
    await tester.pumpAndSettle();

    expect(find.text('No pending reminder'), findsOneWidget);
    expect(find.text('EDIT REMINDER'), findsOneWidget);
    expect(repo.loadCalls, 1);
  });

  testWidgets('a successful load resyncs notifications', (tester) async {
    await pumpReminders(tester);

    expect(notifications.synced, hasLength(1));
    expect(notifications.synced.single.pending.single.id, 'aa');
  });

  testWidgets('with notifications off the load withdraws them', (tester) async {
    await pumpReminders(tester, notificationsEnabled: false);

    expect(notifications.synced, hasLength(1));
    expect(notifications.synced.single.pending, isEmpty);
  });

  testWidgets('cached data shows its age and disables create and cancel', (
    tester,
  ) async {
    repo.loadResult = Cached(
      value: ReminderBuckets(
        pending: [reminder('aa')],
        missed: const [],
        delivered: const [],
      ),
      fetchedAt: DateTime(2026, 12, 21, 9, 30),
    );
    await pumpReminders(tester);

    expect(find.byKey(const ValueKey('reminders-cached')), findsOneWidget);
    expect(find.text('as of 09:30'), findsOneWidget);

    GestureDetector gestureOf(Key key) => tester.widget<GestureDetector>(
      find.descendant(
        of: find.byKey(key),
        matching: find.byType(GestureDetector),
      ),
    );
    expect(
      gestureOf(const ValueKey('reminder-create')).onTap,
      isNull,
      reason: 'creating needs the daemon, so it is disabled offline',
    );
    expect(
      gestureOf(const ValueKey('reminder-cancel-aa')).onTap,
      isNull,
      reason: 'cancelling stays enabled only while online',
    );
    expect(
      gestureOf(const ValueKey('reminder-edit-aa')).onTap,
      isNull,
      reason: 'editing needs the daemon, so it is disabled offline',
    );
  });

  testWidgets('creating posts the form, then reloads and resyncs', (
    tester,
  ) async {
    await pumpReminders(tester);

    await tester.enterText(find.byKey(const ValueKey('reminder-text')), 'tea');
    await tester.enterText(
      find.byKey(const ValueKey('reminder-repeat')),
      'daily',
    );
    await tester.tap(find.byKey(const ValueKey('reminder-create')));
    await tester.pumpAndSettle();

    expect(repo.creates, hasLength(1));
    expect(repo.creates.single.text, 'tea');
    // The fixed clock is 10:00, so the due defaults to the next quarter hour.
    expect(repo.creates.single.due, '2026-12-21T10:15');
    expect(repo.creates.single.repeat, 'daily');
    expect(repo.loadCalls, 2);
    expect(notifications.synced, hasLength(2));

    // The form clears, and an empty repeat field posts null.
    await tester.enterText(
      find.byKey(const ValueKey('reminder-text')),
      'stand up',
    );
    await tester.tap(find.byKey(const ValueKey('reminder-create')));
    await tester.pumpAndSettle();

    expect(repo.creates.last.text, 'stand up');
    expect(repo.creates.last.repeat, isNull);
  });

  testWidgets('a failed create shows the daemon error and does not reload', (
    tester,
  ) async {
    repo.createResult = const ActionResult(ok: false, error: 'invalid due');
    await pumpReminders(tester);

    await tester.enterText(find.byKey(const ValueKey('reminder-text')), 'tea');
    await tester.tap(find.byKey(const ValueKey('reminder-create')));
    await tester.pumpAndSettle();

    expect(find.text('invalid due'), findsOneWidget);
    expect(repo.loadCalls, 1);
  });

  testWidgets('cancelling asks first, then posts the id and reloads', (
    tester,
  ) async {
    await pumpReminders(tester);

    await tester.tap(find.byKey(const ValueKey('reminder-cancel-aa')));
    await tester.pumpAndSettle();

    expect(find.byType(SaoWindow), findsOneWidget);
    expect(repo.cancels, isEmpty);

    await tester.tap(find.byKey(const ValueKey('window-confirm')));
    await tester.pumpAndSettle();

    expect(repo.cancels, ['aa']);
    expect(repo.loadCalls, 2);
    expect(notifications.synced, hasLength(2));
  });

  testWidgets('dismissing the confirm keeps the reminder', (tester) async {
    await pumpReminders(tester);

    await tester.tap(find.byKey(const ValueKey('reminder-cancel-aa')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('window-cancel')));
    await tester.pumpAndSettle();

    expect(repo.cancels, isEmpty);
    expect(repo.loadCalls, 1);
  });

  testWidgets('the refresh ring reloads the buckets', (tester) async {
    await pumpReminders(tester);
    expect(repo.loadCalls, 1);

    await tester.tap(find.byKey(const ValueKey('reminders-refresh')));
    await tester.pumpAndSettle();

    expect(repo.loadCalls, 2);
  });

  testWidgets('empty buckets say so', (tester) async {
    repo.loadResult = const Cached(
      value: ReminderBuckets(pending: [], missed: [], delivered: []),
    );
    await pumpReminders(tester);

    expect(find.text('NO REMINDERS'), findsOneWidget);
  });

  testWidgets('the due chip opens the SAO editor and applies a valid entry', (
    tester,
  ) async {
    await pumpReminders(tester);

    expect(find.text('2026-12-21 10:15'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('reminder-due')));
    await tester.pumpAndSettle();

    expect(find.byType(SaoWindow), findsOneWidget);
    TextField fieldOf(Key key) => tester.widget<TextField>(find.byKey(key));
    expect(
      fieldOf(const ValueKey('reminder-due-date-field')).controller!.text,
      '2026-12-21',
    );
    expect(
      fieldOf(const ValueKey('reminder-due-time-field')).controller!.text,
      '10:15',
    );

    await tester.enterText(
      find.byKey(const ValueKey('reminder-due-date-field')),
      '2026-12-24',
    );
    await tester.enterText(
      find.byKey(const ValueKey('reminder-due-time-field')),
      '07:45',
    );
    await tester.tap(find.byKey(const ValueKey('window-confirm')));
    await tester.pumpAndSettle();

    expect(find.byType(SaoWindow), findsNothing);
    expect(find.text('2026-12-24 07:45'), findsOneWidget);

    // The edited due is what a created reminder posts.
    await tester.enterText(find.byKey(const ValueKey('reminder-text')), 'tea');
    await tester.tap(find.byKey(const ValueKey('reminder-create')));
    await tester.pumpAndSettle();
    expect(repo.creates.single.due, '2026-12-24T07:45');
  });

  testWidgets('an invalid due entry shows an error and keeps the window open', (
    tester,
  ) async {
    await pumpReminders(tester);

    await tester.tap(find.byKey(const ValueKey('reminder-due')));
    await tester.pumpAndSettle();

    // 2026-02-30 is well-shaped but impossible; 25:00 is out of range.
    await tester.enterText(
      find.byKey(const ValueKey('reminder-due-date-field')),
      '2026-02-30',
    );
    await tester.enterText(
      find.byKey(const ValueKey('reminder-due-time-field')),
      '25:00',
    );
    await tester.tap(find.byKey(const ValueKey('window-confirm')));
    await tester.pumpAndSettle();

    final error = tester.widget<Text>(
      find.byKey(const ValueKey('reminder-due-error')),
    );
    expect(error.style?.color, SaoColors.dark.danger);
    expect(find.byType(SaoWindow), findsOneWidget);
    expect(find.text('2026-12-21 10:15'), findsOneWidget);

    // A well-shaped but impossible day is rejected too.
    await tester.enterText(
      find.byKey(const ValueKey('reminder-due-time-field')),
      '09:30',
    );
    await tester.tap(find.byKey(const ValueKey('window-confirm')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('reminder-due-error')), findsOneWidget);

    // Correcting the entry closes the window and updates the chip.
    await tester.enterText(
      find.byKey(const ValueKey('reminder-due-date-field')),
      '2026-12-22',
    );
    await tester.tap(find.byKey(const ValueKey('window-confirm')));
    await tester.pumpAndSettle();

    expect(find.byType(SaoWindow), findsNothing);
    expect(find.text('2026-12-22 09:30'), findsOneWidget);
  });
}
