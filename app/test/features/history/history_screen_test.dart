import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:asuna/core/api/api_client.dart';
import 'package:asuna/core/clock.dart';
import 'package:asuna/core/connectivity/connectivity_controller.dart';
import 'package:asuna/data/db/app_database.dart';
import 'package:asuna/data/models/history.dart';
import 'package:asuna/data/repositories/cached.dart';
import 'package:asuna/data/repositories/history_repository.dart';
import 'package:asuna/features/history/history_providers.dart';
import 'package:asuna/features/history/history_screen.dart';
import 'package:asuna/ui/theme/sao_theme.dart';
import 'package:asuna/ui/widgets/panel.dart';
import 'package:asuna/ui/widgets/selection_bar.dart';

/// A pinned "now" so cache ages render deterministically.
class _FixedClock implements Clock {
  _FixedClock(this.fixed);

  final DateTime fixed;

  @override
  DateTime now() => fixed;
}

/// The browser never needs the network in these tests, but the fake
/// repository still has to satisfy [HistoryRepository]'s constructor.
class _Offline implements OnlineStatus {
  @override
  bool get isOnline => false;
}

/// Fake of the concrete repository (subclassing is fine: the screen only ever
/// calls [days] and [day]): every read returns the queued snapshot and records
/// the request.
class _FakeHistoryRepository extends HistoryRepository {
  _FakeHistoryRepository(AppDatabase db, Clock clock)
    : super(
        api: ApiClient(dio: Dio(BaseOptions(baseUrl: 'http://x'))),
        db: db,
        online: _Offline(),
        clock: clock,
      );

  Cached<List<String>> daysResult = const Cached(value: []);
  Cached<List<HistoryEntry>> dayResult = const Cached(value: []);

  int daysCalls = 0;
  final List<String> dayRequests = [];

  @override
  Future<Cached<List<String>>> days({bool refresh = false}) async {
    daysCalls++;
    return daysResult;
  }

  @override
  Future<Cached<List<HistoryEntry>>> day(
    String date, {
    bool refresh = false,
  }) async {
    dayRequests.add(date);
    return dayResult;
  }
}

HistoryEntry entry({
  String time = '09:00',
  int tier = 1,
  String source = 'remote',
  String input = 'hi',
  String response = 'yo',
  FileRef? file,
  String? voice,
}) => HistoryEntry(
  time: time,
  tier: tier,
  source: source,
  input: input,
  response: response,
  file: file,
  voice: voice,
);

void main() {
  late AppDatabase db;
  late _FixedClock clock;
  late _FakeHistoryRepository repo;

  setUp(() {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    clock = _FixedClock(DateTime(2026, 12, 21, 10));
    repo = _FakeHistoryRepository(db, clock);
  });

  tearDown(() => db.close());

  Future<void> pumpHistory(
    WidgetTester tester, {
    Size size = const Size(1200, 800),
    void Function(FileRef file)? onOpenFile,
    void Function(String voice)? onReplayVoice,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          historyRepositoryProvider.overrideWithValue(repo),
          clockProvider.overrideWithValue(clock),
        ],
        child: MaterialApp(
          theme: Sao.dark,
          home: HistoryScreen(
            onOpenFile: onOpenFile,
            onReplayVoice: onReplayVoice,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  final dayRow = find.byKey(const ValueKey('history-day-2026-12-21'));

  testWidgets('days list opens a day and renders exchange blocks', (
    tester,
  ) async {
    repo.daysResult = const Cached(value: ['2026-12-21']);
    repo.dayResult = Cached(value: [entry()]);
    await pumpHistory(tester);

    expect(find.text('HISTORY'), findsOneWidget);
    expect(
      tester.widget<SaoSelectionRow>(dayRow).selected,
      isFalse,
      reason: 'nothing is open before the user picks a day',
    );

    await tester.tap(dayRow);
    await tester.pumpAndSettle();

    expect(repo.dayRequests, ['2026-12-21']);
    expect(find.text('hi'), findsOneWidget);
    expect(find.text('yo'), findsOneWidget);
    expect(find.text('09:00'), findsOneWidget);
    expect(find.text('T1'), findsOneWidget);
    expect(find.text('REMOTE'), findsOneWidget);
    expect(find.byType(SaoPanel), findsOneWidget);

    final input = tester.widget<Text>(find.text('hi'));
    expect(input.style?.fontStyle, FontStyle.italic);
    expect(input.style?.color, Sao.dark.extension<SaoColors>()!.muted);

    final selected = tester.widget<SaoSelectionRow>(dayRow);
    expect(selected.selected, isTrue);
    expect(selected.showConnector, isTrue);
  });

  testWidgets('days render newest first', (tester) async {
    repo.daysResult = const Cached(
      value: ['2026-12-20', '2026-12-21', '2026-12-19'],
    );
    await pumpHistory(tester);

    final labels = tester
        .widgetList<SaoSelectionRow>(find.byType(SaoSelectionRow))
        .map((row) => row.label)
        .toList();
    expect(labels, ['2026-12-21', '2026-12-20', '2026-12-19']);
  });

  testWidgets('live data carries no cached banner', (tester) async {
    repo.daysResult = const Cached(value: ['2026-12-21']);
    repo.dayResult = Cached(value: [entry()]);
    await pumpHistory(tester);

    expect(find.byKey(const ValueKey('history-days-cached')), findsNothing);

    await tester.tap(dayRow);
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('history-cached')), findsNothing);
  });

  testWidgets('cached data is labelled with its age', (tester) async {
    repo.daysResult = Cached(
      value: ['2026-12-21'],
      fetchedAt: DateTime(2026, 12, 21, 9, 30),
    );
    repo.dayResult = Cached(
      value: [entry()],
      fetchedAt: DateTime(2026, 12, 21, 9, 35),
    );
    await pumpHistory(tester);

    expect(
      find.descendant(
        of: find.byKey(const ValueKey('history-days-cached')),
        matching: find.text('as of 09:30'),
      ),
      findsOneWidget,
    );

    await tester.tap(dayRow);
    await tester.pumpAndSettle();

    expect(
      find.descendant(
        of: find.byKey(const ValueKey('history-cached')),
        matching: find.text('as of 09:35'),
      ),
      findsOneWidget,
    );
  });

  testWidgets('the detail header marks today', (tester) async {
    repo.daysResult = const Cached(value: ['2026-12-21', '2026-12-20']);
    repo.dayResult = Cached(value: [entry()]);
    await pumpHistory(tester);

    await tester.tap(dayRow);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('history-today')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('history-day-2026-12-20')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('history-today')), findsNothing);
  });

  testWidgets('narrow layout pushes the day and the back ring returns', (
    tester,
  ) async {
    repo.daysResult = const Cached(value: ['2026-12-21']);
    repo.dayResult = Cached(value: [entry()]);
    await pumpHistory(tester, size: const Size(400, 800));

    await tester.tap(dayRow);
    await tester.pumpAndSettle();

    expect(find.text('hi'), findsOneWidget);
    expect(find.byKey(const ValueKey('history-back')), findsOneWidget);
    expect(
      find.text('HISTORY'),
      findsNothing,
      reason: 'detail covers the list',
    );

    await tester.tap(find.byKey(const ValueKey('history-back')));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('history-back')), findsNothing);
    expect(find.text('HISTORY'), findsOneWidget);
  });

  testWidgets('file and voice affordances render only when carried', (
    tester,
  ) async {
    FileRef? opened;
    String? replayed;
    repo.daysResult = const Cached(value: ['2026-12-21']);
    repo.dayResult = Cached(
      value: [
        entry(
          file: const FileRef(filename: 'image.png', id: 'abc'),
          voice: 'turn.wav',
        ),
        entry(input: 'plain', response: 'nothing'),
      ],
    );
    await pumpHistory(
      tester,
      onOpenFile: (file) => opened = file,
      onReplayVoice: (voice) => replayed = voice,
    );

    await tester.tap(dayRow);
    await tester.pumpAndSettle();

    expect(find.text('image.png'), findsOneWidget);
    expect(find.byKey(const ValueKey('history-file-abc')), findsOneWidget);
    expect(
      find.byKey(const ValueKey('history-voice-turn.wav')),
      findsOneWidget,
    );

    await tester.tap(find.byKey(const ValueKey('history-file-abc')));
    await tester.tap(find.byKey(const ValueKey('history-voice-turn.wav')));
    await tester.pump();

    expect(opened?.filename, 'image.png');
    expect(opened?.id, 'abc');
    expect(replayed, 'turn.wav');
  });

  testWidgets('the refresh ring reloads the open day', (tester) async {
    repo.daysResult = const Cached(value: ['2026-12-21']);
    repo.dayResult = Cached(value: [entry()]);
    await pumpHistory(tester);

    await tester.tap(dayRow);
    await tester.pumpAndSettle();
    expect(repo.dayRequests, ['2026-12-21']);

    await tester.tap(find.byKey(const ValueKey('history-refresh')));
    await tester.pumpAndSettle();

    expect(repo.dayRequests, ['2026-12-21', '2026-12-21']);
  });

  testWidgets('empty day list says so', (tester) async {
    await pumpHistory(tester);
    expect(find.text('NO HISTORY'), findsOneWidget);
  });

  testWidgets('an empty day says so', (tester) async {
    repo.daysResult = const Cached(value: ['2026-12-21']);
    repo.dayResult = const Cached(value: []);
    await pumpHistory(tester);

    await tester.tap(dayRow);
    await tester.pumpAndSettle();
    expect(find.text('NO EXCHANGES'), findsOneWidget);
  });
}
