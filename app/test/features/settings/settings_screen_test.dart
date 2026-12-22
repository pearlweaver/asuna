import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http_mock_adapter/http_mock_adapter.dart';
import 'package:asuna/core/api/api_client.dart';
import 'package:asuna/core/auth/auth_controller.dart';
import 'package:asuna/core/auth/local_token_source.dart';
import 'package:asuna/core/auth/token_store.dart';
import 'package:asuna/core/clock.dart';
import 'package:asuna/core/notifications/notification_backend.dart';
import 'package:asuna/core/notifications/notification_service.dart';
import 'package:asuna/core/settings/settings_repository.dart';
import 'package:asuna/data/db/app_database.dart';
import 'package:asuna/features/settings/settings_providers.dart';
import 'package:asuna/features/settings/settings_screen.dart';
import 'package:asuna/ui/theme/sao_theme.dart';

/// No device-local token: the gate is the only way in, as on Android.
class _NoLocalToken implements LocalTokenSource {
  @override
  Future<String?> read() async => null;
}

/// Remembers how often the service asked the platform for pending
/// notifications, so the notification toggle can prove it synced.
class _NotificationBackend implements NotificationBackend {
  int pendingCalls = 0;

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
  Future<List<PendingNotification>> pending() async {
    pendingCalls++;
    return const [];
  }

  @override
  Future<void> cancel(int id) async {}
}

void main() {
  late DioAdapter adapter;
  late AuthController auth;
  late InMemoryTokenStore tokenStore;
  late AppDatabase db;
  late SettingsRepository settings;
  late _NotificationBackend backend;

  setUp(() async {
    final dio = Dio(BaseOptions(baseUrl: 'http://x'));
    adapter = DioAdapter(dio: dio);
    tokenStore = InMemoryTokenStore();
    auth = AuthController(
      api: ApiClient(dio: adapter.dio),
      store: tokenStore,
      localToken: _NoLocalToken(),
      isOnline: () => true,
      onChanged: (_) {},
    );
    db = AppDatabase.forTesting(NativeDatabase.memory());
    settings = SettingsRepository(kv: db.kvDao);
    await settings.load();
    backend = _NotificationBackend();
  });

  tearDown(() => db.close());

  Future<void> pumpSettings(WidgetTester tester) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          databaseProvider.overrideWithValue(db),
          settingsRepositoryProvider.overrideWithValue(settings),
          authControllerProvider.overrideWithValue(auth),
          notificationServiceProvider.overrideWithValue(
            NotificationService(backend: backend, clock: const SystemClock()),
          ),
        ],
        child: MaterialApp(theme: Sao.dark, home: const SettingsScreen()),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('server URL edits persist', (tester) async {
    await pumpSettings(tester);

    await tester.enterText(
      find.byKey(const ValueKey('settings-server-url')),
      'http://100.64.0.2:8443',
    );
    await tester.tap(find.byKey(const ValueKey('save-server')));
    await tester.pumpAndSettle();

    expect(settings.current.serverUrl, 'http://100.64.0.2:8443');
  });

  testWidgets('sign out clears the session token', (tester) async {
    await tokenStore.write('session-token');
    await pumpSettings(tester);

    final signOut = find.byKey(const ValueKey('sign-out'));
    await tester.ensureVisible(signOut);
    await tester.tap(signOut);
    await tester.pumpAndSettle();
    // Signing out now asks first.
    await tester.tap(find.byKey(const ValueKey('window-confirm')));
    await tester.pumpAndSettle();

    expect(await tokenStore.read(), isNull);
  });

  testWidgets('gate password unlocks through the daemon', (tester) async {
    adapter.onPost(
      '/api/gate',
      data: {'password': 'pw'},
      (s) => s.reply(200, {'token': 'session'}),
    );
    await pumpSettings(tester);

    await tester.enterText(
      find.byKey(const ValueKey('settings-gate-password')),
      'pw',
    );
    final unlock = find.byKey(const ValueKey('unlock-now'));
    await tester.ensureVisible(unlock);
    await tester.tap(unlock);
    await tester.pumpAndSettle();

    expect(auth.state.token, 'session');
  });

  testWidgets('elevation token enables full mode', (tester) async {
    adapter.onPost(
      '/api/elevate',
      data: {'token': 'full'},
      (s) => s.reply(200, {'expires_in': 600}),
    );
    await pumpSettings(tester);

    await tester.enterText(
      find.byKey(const ValueKey('settings-elevation-token')),
      'full',
    );
    final elevate = find.byKey(const ValueKey('enable-full-mode'));
    await tester.ensureVisible(elevate);
    await tester.tap(elevate);
    await tester.pumpAndSettle();

    expect(auth.state.elevated, isTrue);
  });

  testWidgets('theme choice persists and updates themeModeProvider', (
    tester,
  ) async {
    await pumpSettings(tester);
    final container = ProviderScope.containerOf(
      tester.element(find.byType(SettingsScreen)),
    );
    expect(container.read(themeModeProvider), AppThemeMode.system);

    final dark = find.byKey(const ValueKey('theme-dark'));
    await tester.ensureVisible(dark);
    await tester.tap(dark);
    await tester.pumpAndSettle();

    expect(settings.current.themeMode, AppThemeMode.dark);
    expect(container.read(themeModeProvider), AppThemeMode.dark);
  });

  testWidgets('TTS toggle persists and flips the trailing label', (
    tester,
  ) async {
    await pumpSettings(tester);
    final row = find.byKey(const ValueKey('tts-autoplay'));
    expect(find.descendant(of: row, matching: find.text('ON')), findsOneWidget);

    await tester.ensureVisible(row);
    await tester.tap(row);
    await tester.pumpAndSettle();

    expect(settings.current.ttsAutoplay, isFalse);
    expect(
      find.descendant(of: row, matching: find.text('OFF')),
      findsOneWidget,
    );
  });

  testWidgets('turning notifications off withdraws reminder notifications', (
    tester,
  ) async {
    await pumpSettings(tester);
    final row = find.byKey(const ValueKey('notifications'));

    await tester.ensureVisible(row);
    await tester.tap(row);
    await tester.pumpAndSettle();

    expect(settings.current.notificationsEnabled, isFalse);
    expect(backend.pendingCalls, 1);
  });

  testWidgets('clear cache drops cached data but keeps the outbox', (
    tester,
  ) async {
    await settings.save(
      settings.current.copyWith(serverUrl: 'http://keep.me:8443'),
    );
    await db.historyDao.replaceDay('2026-12-20', [
      HistoryEntryRow(
        day: '2026-12-20',
        ordinal: 0,
        time: '10:00',
        tier: 1,
        source: 'text',
        input: 'hello',
        response: 'hi',
      ),
    ], DateTime(2026, 12, 20, 10));
    await db.remindersDao.replaceAll([
      ReminderRow(
        bucket: 'pending',
        id: 'aa',
        due: '2026-12-21T10:00',
        body: 'water',
        overdue: false,
      ),
    ], DateTime(2026, 12, 20, 10, 30));
    await db.driveDao.upsertListing('/', '[]', DateTime(2026, 12, 20, 9));
    await db.outboxDao.insert(
      OutboxRow(
        id: 'o1',
        message: 'queued message',
        tier: 2,
        createdAt: DateTime(2026, 12, 20, 11),
        attempts: 0,
        status: 'queued',
      ),
    );

    await pumpSettings(tester);
    expect(find.textContaining('History: 1 day'), findsOneWidget);
    expect(find.textContaining('last sync 10:30'), findsOneWidget);

    final clear = find.byKey(const ValueKey('clear-cache'));
    await tester.ensureVisible(clear);
    await tester.tap(clear);
    await tester.pumpAndSettle();
    // Clearing the cache now asks first.
    await tester.tap(find.byKey(const ValueKey('window-confirm')));
    await tester.pumpAndSettle();

    expect(await db.historyDao.entriesForDay('2026-12-20'), isEmpty);
    expect(await db.remindersDao.all(), isEmpty);
    expect(await db.driveDao.listing('/'), isNull);
    expect(await db.kvDao.read('history.fetchedAt.2026-12-20'), isNull);
    expect(await db.outboxDao.all(), hasLength(1));
    expect(await db.kvDao.read('settings.serverUrl'), 'http://keep.me:8443');
    expect(find.textContaining('History: 0 days'), findsOneWidget);
  });
}
