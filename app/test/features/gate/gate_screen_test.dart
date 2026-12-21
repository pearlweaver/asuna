import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http_mock_adapter/http_mock_adapter.dart';
import 'package:perla/core/api/api_client.dart';
import 'package:perla/core/auth/auth_controller.dart';
import 'package:perla/core/auth/local_token_source.dart';
import 'package:perla/core/auth/token_store.dart';
import 'package:perla/core/settings/settings_repository.dart';
import 'package:perla/data/db/app_database.dart';
import 'package:perla/features/gate/gate_providers.dart';
import 'package:perla/features/gate/gate_screen.dart';
import 'package:perla/ui/theme/sao_theme.dart';

/// No device-local token: the gate is the only way in, as on Android.
class _NoLocalToken implements LocalTokenSource {
  @override
  Future<String?> read() async => null;
}

void main() {
  late DioAdapter adapter;
  late AuthController auth;
  late AppDatabase db;
  late SettingsRepository settings;

  setUp(() async {
    final dio = Dio(BaseOptions(baseUrl: 'http://x'));
    adapter = DioAdapter(dio: dio);
    auth = AuthController(
      api: ApiClient(dio: adapter.dio),
      store: InMemoryTokenStore(),
      localToken: _NoLocalToken(),
      isOnline: () => true,
      onChanged: (_) {},
    );
    db = AppDatabase.forTesting(NativeDatabase.memory());
    settings = SettingsRepository(kv: db.kvDao);
    await settings.load();
  });

  tearDown(() => db.close());

  Future<void> pumpGate(WidgetTester tester, {VoidCallback? onOpenSettings}) {
    return tester.pumpWidget(
      MaterialApp(
        theme: Sao.dark,
        home: GateScreen(
          auth: auth,
          settings: settings,
          onOpenSettings: onOpenSettings,
        ),
      ),
    );
  }

  /// Runs the mocked HTTP round trip. `pumpAndSettle` can never be used here:
  /// the TechCircle rotation repeats forever, so the frame queue is never idle.
  Future<void> settleRequest(WidgetTester tester) async {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
  }

  testWidgets('password submit unlocks', (tester) async {
    adapter.onPost(
      '/api/gate',
      data: {'password': 'pw'},
      (s) => s.reply(200, {'token': 't'}),
    );
    await pumpGate(tester);

    await tester.enterText(find.byKey(const ValueKey('gate-password')), 'pw');
    await tester.tap(find.byKey(const ValueKey('gate-submit')));
    await settleRequest(tester);

    expect(auth.state.isAuthed, isTrue);
  });

  testWidgets('a wrong password shows the error', (tester) async {
    adapter.onPost(
      '/api/gate',
      data: {'password': 'nope'},
      (s) => s.reply(401, {'error': 'invalid password'}),
    );
    await pumpGate(tester);

    await tester.enterText(find.byKey(const ValueKey('gate-password')), 'nope');
    await tester.tap(find.byKey(const ValueKey('gate-submit')));
    await settleRequest(tester);

    expect(auth.state.isAuthed, isFalse);
    expect(find.text('Wrong password.'), findsOneWidget);
  });

  testWidgets('the settings ring shows only without a server URL', (
    tester,
  ) async {
    var opened = 0;
    await pumpGate(tester, onOpenSettings: () => opened++);
    expect(find.byKey(const ValueKey('gate-settings')), findsNothing);

    await settings.save(settings.current.copyWith(serverUrl: ''));
    await pumpGate(tester, onOpenSettings: () => opened++);

    await tester.tap(find.byKey(const ValueKey('gate-settings')));
    expect(opened, 1);
  });

  testWidgets('gateScreenProvider wires auth and settings', (tester) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          authControllerProvider.overrideWithValue(auth),
          settingsRepositoryProvider.overrideWithValue(settings),
        ],
        child: MaterialApp(
          theme: Sao.dark,
          home: Consumer(
            builder: (context, ref, _) => ref.watch(gateScreenProvider),
          ),
        ),
      ),
    );

    expect(find.byType(GateScreen), findsOneWidget);
    expect(tester.widget<GateScreen>(find.byType(GateScreen)).auth, same(auth));
  });
}
