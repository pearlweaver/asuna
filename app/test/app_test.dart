// test/app_test.dart
import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http_mock_adapter/http_mock_adapter.dart';

import 'package:asuna/app.dart';
import 'package:asuna/core/api/api_client.dart';
import 'package:asuna/core/audio/clip_player.dart';
import 'package:asuna/core/auth/auth_controller.dart';
import 'package:asuna/core/auth/local_token_source.dart';
import 'package:asuna/core/auth/token_store.dart';
import 'package:asuna/core/clock.dart';
import 'package:asuna/core/connectivity/connectivity_controller.dart';
import 'package:asuna/core/notifications/notification_backend.dart';
import 'package:asuna/core/notifications/notification_service.dart';
import 'package:asuna/core/providers.dart';
import 'package:asuna/core/settings/settings_repository.dart';
import 'package:asuna/core/voice/voice_recorder.dart';
import 'package:asuna/data/db/app_database.dart';
import 'package:asuna/data/queue/send_item.dart';
import 'package:asuna/data/queue/send_queue.dart';
import 'package:asuna/data/repositories/actions_repository.dart';
import 'package:asuna/data/repositories/drive_repository.dart';
import 'package:asuna/data/repositories/history_repository.dart';
import 'package:asuna/data/repositories/reminders_repository.dart';
import 'package:asuna/features/actions/actions_providers.dart';
import 'package:asuna/features/chat/chat_controller.dart';
import 'package:asuna/features/chat/chat_screen.dart';
import 'package:asuna/features/drive/drive_providers.dart';
import 'package:asuna/features/gate/gate_screen.dart';
import 'package:asuna/features/history/history_providers.dart';
import 'package:asuna/features/reminders/reminders_providers.dart';
import 'package:asuna/ui/layout/shell.dart';
import 'package:asuna/ui/layout/shell_controller.dart';

/// No device-local token: the gate is the only way in, as on Android.
const _noLocalToken = NoLocalTokenSource();

class _NoopNotificationBackend implements NotificationBackend {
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

class _NoopClipPlayer implements ClipPlayer {
  @override
  Future<void> playClip(String clipPath) async {}

  @override
  Future<void> stop() async {}
}

/// Pins "now" so the seeded cached history day is the one chat loads.
class _FixedClock implements Clock {
  const _FixedClock(this.time);

  final DateTime time;

  @override
  DateTime now() => time;
}

/// A transport-level failure, as if the daemon were unreachable.
DioException _networkError() => DioException(
  requestOptions: RequestOptions(path: '/api/health'),
  type: DioExceptionType.connectionError,
  error: 'connection refused',
);

void main() {
  // A day with a cached exchange, plus the same instant for every service.
  final clock = _FixedClock(DateTime.utc(2026, 12, 22, 10, 30));
  const date = '2026-12-22';

  late Dio dio;
  late DioAdapter adapter;
  late ApiClient api;
  late AppDatabase db;
  late SettingsRepository settings;
  late InMemoryTokenStore store;
  late ConnectivityController connectivity;
  late SendQueue queue;
  late HistoryRepository history;
  late NotificationService notifications;
  late int apiBuilds;

  setUp(() async {
    dio = Dio(BaseOptions(baseUrl: 'http://x'));
    adapter = DioAdapter(dio: dio);
    api = ApiClient(dio: dio);
    db = AppDatabase.forTesting(NativeDatabase.memory());
    settings = SettingsRepository(kv: db.kvDao);
    await settings.load();
    store = InMemoryTokenStore();
    connectivity = ConnectivityController(api: api);
    queue = SendQueue(api: api, outbox: db.outboxDao, clock: clock);
    history = HistoryRepository(
      api: api,
      db: db,
      online: connectivity,
      clock: clock,
    );
    notifications = NotificationService(
      backend: _NoopNotificationBackend(),
      clock: clock,
    );
    apiBuilds = 0;
  });

  tearDown(() async {
    connectivity.stop();
    await queue.disposeQueue();
    notifications.dispose();
    await db.close();
  });

  /// Pumps the whole app with every leaf dependency faked.
  Future<void> pumpApp(WidgetTester tester) {
    return tester.pumpWidget(
      ProviderScope(
        overrides: [
          apiClientProvider.overrideWith((ref) {
            apiBuilds++;
            return api;
          }),
          connectivityControllerProvider.overrideWithValue(connectivity),
          databaseProvider.overrideWithValue(db),
          settingsRepositoryProvider.overrideWithValue(settings),
          notificationServiceProvider.overrideWithValue(notifications),
          authControllerProvider.overrideWith(
            (ref) => AuthController(
              api: ref.watch(apiClientProvider),
              store: store,
              localToken: _noLocalToken,
              isOnline: () => connectivity.isOnline,
              onChanged: (state) =>
                  ref.read(authStateProvider.notifier).publish(state),
            ),
          ),
          sendQueueProvider.overrideWithValue(queue),
          historyRepositoryProvider.overrideWithValue(history),
          chatControllerProvider.overrideWith((ref) {
            final chat = ChatController(
              queue: queue,
              history: history,
              notifier: notifications,
              clock: clock,
            );
            ref.onDispose(chat.dispose);
            return chat;
          }),
          remindersRepositoryProvider.overrideWithValue(
            RemindersRepository(
              api: api,
              db: db,
              online: connectivity,
              clock: clock,
            ),
          ),
          driveRepositoryProvider.overrideWithValue(
            DriveRepository(
              api: api,
              db: db,
              online: connectivity,
              clock: clock,
            ),
          ),
          actionsRepositoryProvider.overrideWithValue(
            ActionsRepository(api: api),
          ),
          actionsBytesProvider.overrideWithValue(api.getBytes),
          driveOnlineProvider.overrideWithValue(connectivity),
          shellOnlineProvider.overrideWithValue(connectivity),
          isDesktopProvider.overrideWithValue(true),
          voiceRecorderProvider.overrideWithValue(
            const UnsupportedVoiceRecorder(),
          ),
          clipPlayerProvider.overrideWithValue(_NoopClipPlayer()),
        ],
        child: const AsunaApp(),
      ),
    );
  }

  /// Pumps [total] in steps: `pumpAndSettle` can never be used on the gate,
  /// whose ring rotation repeats forever.
  Future<void> pumpFor(WidgetTester tester, Duration total) async {
    const step = Duration(milliseconds: 100);
    for (var elapsed = Duration.zero; elapsed < total; elapsed += step) {
      await tester.pump(step);
    }
  }

  testWidgets('offline with cached data boots straight into the shell', (
    tester,
  ) async {
    adapter.onGet(RegExp('.*'), (s) => s.throws(0, _networkError()));
    await db.historyDao.replaceDay(date, [
      const HistoryEntryRow(
        day: date,
        ordinal: 0,
        time: '09:15',
        tier: 1,
        source: 'user',
        input: 'cached hello',
        response: 'cached reply',
      ),
    ], clock.now());

    await pumpApp(tester);
    await pumpFor(tester, const Duration(milliseconds: 800));

    expect(find.byType(GateScreen), findsNothing);
    expect(find.byType(Shell), findsOneWidget);
    expect(find.text('cached hello'), findsOneWidget);
    expect(find.text('cached reply'), findsOneWidget);
  });

  testWidgets('online without a token shows Link Start, unlocking enters the '
      'shell', (tester) async {
    // Last registered mock wins, so the catch-all goes first.
    adapter.onGet(RegExp('.*'), (s) => s.reply(200, <String, dynamic>{}));
    adapter.onGet('/api/health', (s) => s.reply(200, {'status': 'ok'}));
    adapter.onPost(
      '/api/gate',
      data: {'password': 'pw'},
      (s) => s.reply(200, {'token': 't'}),
    );

    await pumpApp(tester);
    await pumpFor(tester, const Duration(milliseconds: 400));

    expect(find.byType(GateScreen), findsOneWidget);
    expect(find.byType(Shell), findsNothing);

    await tester.enterText(find.byKey(const ValueKey('gate-password')), 'pw');
    await tester.tap(find.byKey(const ValueKey('gate-submit')));
    await pumpFor(tester, const Duration(milliseconds: 400));

    expect(find.byType(GateScreen), findsNothing);
    expect(find.byType(Shell), findsOneWidget);
    expect(await store.read(), 't');
  });

  testWidgets('an expired token does not lock the offline shell', (
    tester,
  ) async {
    adapter.onGet(RegExp('.*'), (s) => s.throws(0, _networkError()));
    await store.write('expired');

    await pumpApp(tester);
    await pumpFor(tester, const Duration(milliseconds: 800));

    expect(find.byType(GateScreen), findsNothing);
    expect(find.byType(Shell), findsOneWidget);
  });

  testWidgets('a server URL change from the shell settings rebuilds and '
      'restarts', (tester) async {
    tester.view.physicalSize = const Size(1200, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    var healthCalls = 0;
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) {
          if (options.path == '/api/health') healthCalls++;
          handler.next(options);
        },
      ),
    );
    adapter.onGet(RegExp('.*'), (s) => s.throws(0, _networkError()));

    await pumpApp(tester);
    await pumpFor(tester, const Duration(milliseconds: 400));
    final buildsBefore = apiBuilds;
    final healthBefore = healthCalls;

    await tester.tap(find.byKey(const ValueKey('settings-ring')));
    await pumpFor(tester, const Duration(milliseconds: 200));
    await tester.enterText(
      find.byKey(const ValueKey('settings-server-url')),
      'http://127.0.0.1:9443',
    );
    await tester.tap(find.byKey(const ValueKey('save-server')));
    await pumpFor(tester, const Duration(milliseconds: 600));

    expect(settings.current.serverUrl, 'http://127.0.0.1:9443');
    // The API graph was rebuilt and the startup sequence ran again.
    expect(apiBuilds, greaterThan(buildsBefore));
    expect(healthCalls, greaterThan(healthBefore));
  });

  testWidgets('the app sets light status bar icons and never inherits the '
      'yellow-underlined fallback text style', (tester) async {
    adapter.onGet(RegExp('.*'), (s) => s.reply(200, <String, dynamic>{}));
    adapter.onGet('/api/health', (s) => s.reply(200, {'status': 'ok'}));
    await store.write('t');
    await pumpApp(tester);
    await pumpFor(tester, const Duration(milliseconds: 400));

    final region = tester.widget<AnnotatedRegion<SystemUiOverlayStyle>>(
      find.byType(AnnotatedRegion<SystemUiOverlayStyle>),
    );
    expect(region.value.statusBarIconBrightness, Brightness.light);
    expect(region.value.statusBarBrightness, Brightness.dark);
    expect(region.value.systemNavigationBarIconBrightness, Brightness.light);

    // The T1 badge uses a hand-written TextStyle outside any Material; before
    // the app-wide DefaultTextStyle it kept MaterialApp's yellow double
    // underline. The amber border is the badge's own, intentional styling.
    final badge = tester.renderObject<RenderParagraph>(find.text('T1'));
    expect(badge.text.style?.decoration, isNot(TextDecoration.underline));
  });

  testWidgets('backgrounding pauses the queue and resuming drains it', (
    tester,
  ) async {
    adapter.onGet(RegExp('.*'), (s) => s.reply(200, <String, dynamic>{}));
    adapter.onGet('/api/health', (s) => s.reply(200, {'status': 'ok'}));
    adapter.onPost(
      '/api/text',
      data: {'message': 'later', 'tier': 1},
      (s) => s.reply(200, {'text': 'yo', 'tier': 1}),
    );
    await store.write('t');
    await pumpApp(tester);
    await pumpFor(tester, const Duration(milliseconds: 400));

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    await queue.enqueue(
      SendItem(
        id: '1',
        message: 'later',
        tier: 1,
        imageDataUrls: const [],
        textFiles: const [],
      ),
    );
    await pumpFor(tester, const Duration(milliseconds: 200));
    expect((await db.outboxDao.all()).single.status, 'queued');

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await pumpFor(tester, const Duration(milliseconds: 300));
    expect(await db.outboxDao.all(), isEmpty);
  });
}
