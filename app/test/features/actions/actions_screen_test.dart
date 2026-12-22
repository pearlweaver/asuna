import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:asuna/core/api/api_client.dart';
import 'package:asuna/core/api/api_exception.dart';
import 'package:asuna/core/auth/auth_controller.dart';
import 'package:asuna/core/auth/local_token_source.dart';
import 'package:asuna/core/auth/token_store.dart';
import 'package:asuna/data/models/actions.dart';
import 'package:asuna/data/repositories/actions_repository.dart';
import 'package:asuna/features/actions/actions_providers.dart';
import 'package:asuna/features/actions/actions_screen.dart';
import 'package:asuna/ui/theme/sao_theme.dart';
import 'package:asuna/ui/widgets/sao_window.dart';

/// No device-local token: the session token is the only credential.
class _NoLocalToken implements LocalTokenSource {
  @override
  Future<String?> read() async => null;
}

/// Fake of the concrete repository: every call is recorded and answered from
/// the fields below, so the screen never touches the network.
class _FakeActionsRepository extends ActionsRepository {
  _FakeActionsRepository()
    : super(
        api: ApiClient(dio: Dio(BaseOptions(baseUrl: 'http://x'))),
      );

  List<ScopedCommand> commands = const [
    ScopedCommand(name: 'disk_usage', label: 'Disk usage'),
    ScopedCommand(name: 'uptime', label: 'Uptime'),
  ];
  ActionResult quickResult = const ActionResult(ok: true, output: 'done');
  ActionResult commandResult = const ActionResult(ok: true, output: 'output');
  Object? quickError;
  Object? commandsError;
  bool sessionValid = true;
  Object? sessionError;
  int restartCalls = 0;

  final List<({String action, String? target})> quickCalls = [];
  final List<({String name, String? target})> commandCalls = [];

  @override
  Future<List<ScopedCommand>> scopedCommands() async {
    final error = commandsError;
    if (error != null) throw error;
    return commands;
  }

  @override
  Future<ActionResult> quickAction(String action, {String? target}) async {
    quickCalls.add((action: action, target: target));
    final error = quickError;
    if (error != null) throw error;
    return quickResult;
  }

  @override
  Future<ActionResult> scopedCommand(String name, {String? target}) async {
    commandCalls.add((name: name, target: target));
    return commandResult;
  }

  @override
  Future<bool> checkSession() async {
    final error = sessionError;
    if (error != null) throw error;
    return sessionValid;
  }

  @override
  Future<void> restartService() async {
    restartCalls++;
  }
}

/// One transparent pixel, so Image.memory decodes without a real daemon.
final _png = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
);

void main() {
  late _FakeActionsRepository repo;
  late AuthController auth;
  late InMemoryTokenStore tokenStore;
  late List<String> imageRequests;
  Object? imageError;

  setUp(() {
    final dio = Dio(BaseOptions(baseUrl: 'http://x'));
    tokenStore = InMemoryTokenStore();
    auth = AuthController(
      api: ApiClient(dio: dio),
      store: tokenStore,
      localToken: _NoLocalToken(),
      isOnline: () => true,
      onChanged: (_) {},
    );
    repo = _FakeActionsRepository();
    imageRequests = [];
    imageError = null;
  });

  Future<void> pumpActions(
    WidgetTester tester, {
    VoidCallback? onOpenReminders,
    VoidCallback? onClearChat,
  }) async {
    // A tall surface keeps every group on screen, so taps need no scrolling.
    tester.view.physicalSize = const Size(1200, 2000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          actionsRepositoryProvider.overrideWithValue(repo),
          actionsBytesProvider.overrideWithValue((path) async {
            imageRequests.add(path);
            final error = imageError;
            if (error != null) throw error;
            return _png;
          }),
          authControllerProvider.overrideWithValue(auth),
        ],
        child: MaterialApp(
          theme: Sao.dark,
          home: ActionsScreen(
            onOpenReminders: onOpenReminders,
            onClearChat: onClearChat,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> tapRow(WidgetTester tester, Key key) async {
    await tester.tap(find.byKey(key));
    await tester.pumpAndSettle();
  }

  /// Closes the topmost window through its confirm action.
  Future<void> closeWindow(WidgetTester tester) async {
    await tester.tap(find.byKey(const ValueKey('window-confirm')));
    await tester.pumpAndSettle();
  }

  test('quick actions are the daemon allowlist, by exact name', () {
    expect(quickActions, [
      'lock',
      'shutdown',
      'restart',
      'suspend',
      'mute',
      'unmute',
      'mute_mic',
      'unmute_mic',
      'play_pause',
      'next_track',
      'prev_track',
      'open_app',
      'open_folder',
      'screenshot',
      'list_reminders',
    ]);
  });

  testWidgets('quick actions dispatch by exact action name', (tester) async {
    await pumpActions(tester);

    await tapRow(tester, const ValueKey('action-mute'));

    expect(repo.quickCalls.single, (action: 'mute', target: null));
    // The daemon's answer is shown in a window.
    expect(find.text('done'), findsOneWidget);
  });

  testWidgets('destructive actions ask in a SaoWindow first', (tester) async {
    await pumpActions(tester);

    await tapRow(tester, const ValueKey('action-shutdown'));

    expect(find.byType(SaoWindow), findsOneWidget);
    expect(find.text('Shut the machine down?'), findsOneWidget);
    expect(repo.quickCalls, isEmpty);

    await closeWindow(tester);

    expect(repo.quickCalls.single.action, 'shutdown');
  });

  testWidgets('dismissing the confirm does not dispatch', (tester) async {
    await pumpActions(tester);

    await tapRow(tester, const ValueKey('action-lock'));
    await tester.tap(find.byKey(const ValueKey('window-cancel')));
    await tester.pumpAndSettle();

    expect(repo.quickCalls, isEmpty);
  });

  testWidgets('open app asks for the target and passes it along', (
    tester,
  ) async {
    await pumpActions(tester);

    await tapRow(tester, const ValueKey('action-open_app'));
    await tester.enterText(
      find.byKey(const ValueKey('action-target-field')),
      'firefox',
    );
    await closeWindow(tester);

    expect(repo.quickCalls.single, (action: 'open_app', target: 'firefox'));
  });

  testWidgets('scoped commands come from the daemon and run by name', (
    tester,
  ) async {
    await pumpActions(tester);

    expect(find.text('Disk usage'), findsOneWidget);
    await tapRow(tester, const ValueKey('command-disk_usage'));

    expect(repo.commandCalls.single, (name: 'disk_usage', target: null));
    expect(find.text('output'), findsOneWidget);
  });

  testWidgets('service commands ask for a unit name before running', (
    tester,
  ) async {
    await pumpActions(tester);

    await tapRow(tester, const ValueKey('command-restart_service'));
    expect(find.byKey(const ValueKey('action-target-field')), findsOneWidget);
    expect(repo.commandCalls, isEmpty);

    await tester.enterText(
      find.byKey(const ValueKey('action-target-field')),
      'asuna-companion.service',
    );
    await closeWindow(tester);

    expect(repo.commandCalls.single, (
      name: 'restart_service',
      target: 'asuna-companion.service',
    ));
  });

  testWidgets('a service prompt refuses an empty unit name', (tester) async {
    await pumpActions(tester);

    await tapRow(tester, const ValueKey('command-status_service'));
    await closeWindow(tester);

    expect(find.byKey(const ValueKey('action-target-error')), findsOneWidget);
    expect(repo.commandCalls, isEmpty);
  });

  testWidgets('screenshot downloads the image bytes and shows them', (
    tester,
  ) async {
    repo.quickResult = const ActionResult(
      ok: true,
      output: '/api/screenshot/shot.png',
    );
    await pumpActions(tester);

    await tapRow(tester, const ValueKey('action-screenshot'));

    expect(imageRequests, ['/api/screenshot/shot.png']);
    final image = tester.widget<Image>(
      find.byKey(const ValueKey('action-screenshot-image')),
    );
    expect((image.image as MemoryImage).bytes, _png);
  });

  testWidgets('a failed screenshot download shows the error', (tester) async {
    repo.quickResult = const ActionResult(
      ok: true,
      output: '/api/screenshot/shot.png',
    );
    imageError = ApiException.network('offline');
    await pumpActions(tester);

    await tapRow(tester, const ValueKey('action-screenshot'));

    expect(imageRequests, ['/api/screenshot/shot.png']);
    expect(find.byKey(const ValueKey('action-screenshot-image')), findsNothing);
    expect(find.text('offline'), findsOneWidget);
  });

  testWidgets('a rejected action shows the daemon error verbatim', (
    tester,
  ) async {
    repo.quickResult = const ActionResult(
      ok: false,
      error: "'fireball' isn't a recognized quick action.",
    );
    await pumpActions(tester);

    await tapRow(tester, const ValueKey('action-mute'));

    expect(
      find.text("'fireball' isn't a recognized quick action."),
      findsOneWidget,
    );
  });

  testWidgets('a failed command list offers a retry', (tester) async {
    repo.commandsError = ApiException.network('offline');
    await pumpActions(tester);

    expect(find.text('Disk usage'), findsNothing);
    expect(find.byKey(const ValueKey('commands-retry')), findsOneWidget);

    repo.commandsError = null;
    await tapRow(tester, const ValueKey('commands-retry'));

    expect(find.text('Disk usage'), findsOneWidget);
  });

  testWidgets('list reminders routes to the reminders destination', (
    tester,
  ) async {
    var opened = 0;
    await pumpActions(tester, onOpenReminders: () => opened++);

    await tapRow(tester, const ValueKey('action-list_reminders'));

    expect(opened, 1);
    expect(repo.quickCalls, isEmpty);
  });

  testWidgets('check session reports the daemon answer', (tester) async {
    await pumpActions(tester);

    await tapRow(tester, const ValueKey('session-check'));
    expect(find.text('Session is valid.'), findsOneWidget);
    await closeWindow(tester);

    repo.sessionValid = false;
    await tapRow(tester, const ValueKey('session-check'));
    expect(find.textContaining('expired'), findsOneWidget);
  });

  testWidgets('a failed session check shows the daemon error', (tester) async {
    repo.sessionError = ApiException.network('offline');
    await pumpActions(tester);

    await tapRow(tester, const ValueKey('session-check'));

    expect(find.text('offline'), findsOneWidget);
  });

  testWidgets('a 401 from an action drops the session token', (tester) async {
    await tokenStore.write('session-token');
    await auth.bootstrap();
    repo.quickError = ApiException.unauthorized();
    await pumpActions(tester);

    await tapRow(tester, const ValueKey('action-mute'));

    expect(await tokenStore.read(), isNull);
    expect(find.text('unauthorized'), findsOneWidget);
  });

  testWidgets('restart companion service posts and reports', (tester) async {
    await pumpActions(tester);

    await tapRow(tester, const ValueKey('session-restart'));

    expect(repo.restartCalls, 1);
    expect(find.textContaining('Restart requested'), findsOneWidget);
  });

  testWidgets('clear chat invokes the injected view reset', (tester) async {
    var cleared = 0;
    await pumpActions(tester, onClearChat: () => cleared++);

    await tapRow(tester, const ValueKey('session-clear-chat'));

    expect(cleared, 1);
  });
}
