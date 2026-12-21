import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http_mock_adapter/http_mock_adapter.dart';
import 'package:perla/core/api/api_client.dart';
import 'package:perla/data/repositories/actions_repository.dart';

void main() {
  late Dio dio;
  late DioAdapter adapter;

  setUp(() {
    dio = Dio(BaseOptions(baseUrl: 'http://127.0.0.1:8443'));
    adapter = DioAdapter(dio: dio);
  });

  ActionsRepository repo() => ActionsRepository(api: ApiClient(dio: dio));

  test('scoped commands parse the daemon list', () async {
    adapter.onGet(
      '/api/scoped-commands',
      (s) => s.reply(200, {
        'ok': true,
        'commands': [
          {'name': 'status_service', 'label': 'Service status'},
          {'name': 'restart_service', 'label': 'Restart service'},
        ],
      }),
    );
    final commands = await repo().scopedCommands();
    expect(commands.map((c) => c.name), ['status_service', 'restart_service']);
    expect(commands.first.label, 'Service status');
  });

  test(
    'quick action posts the action and target and parses the message',
    () async {
      adapter.onPost(
        '/api/quick-action',
        data: {'action': 'open_app', 'target': 'firefox'},
        (s) => s.reply(200, {'ok': true, 'error': null, 'message': 'opened'}),
      );
      final result = await repo().quickAction('open_app', target: 'firefox');
      expect(result.ok, isTrue);
      expect(result.output, 'opened');
      expect(result.error, isNull);
    },
  );

  test('a screenshot image is carried in the ActionResult output', () async {
    adapter.onPost(
      '/api/quick-action',
      data: {'action': 'screenshot'},
      (s) => s.reply(200, {
        'ok': true,
        'error': null,
        'image': '/api/screenshot/shot.png',
      }),
    );
    expect(
      (await repo().quickAction('screenshot')).output,
      '/api/screenshot/shot.png',
    );
  });

  test('scoped command posts name and target and parses the output', () async {
    adapter.onPost(
      '/api/scoped-command',
      data: {'name': 'status_service', 'target': 'perla-companion'},
      (s) => s.reply(200, {'ok': true, 'output': 'active', 'error': null}),
    );
    final result = await repo().scopedCommand(
      'status_service',
      target: 'perla-companion',
    );
    expect(result.ok, isTrue);
    expect(result.output, 'active');
  });

  test('restart service posts to the internal route', () async {
    adapter.onPost(
      '/api/internal/restart',
      (s) => s.reply(200, {
        'ok': true,
        'message': 'Restarting companion service...',
      }),
    );
    await repo().restartService();
  });

  test(
    'check session is true when the daemon answers and false on 401',
    () async {
      adapter.onGet('/api/session/check', (s) => s.reply(200, {'ok': true}));
      expect(await repo().checkSession(), isTrue);
      adapter.onGet(
        '/api/session/check',
        (s) => s.reply(401, {'error': 'unauthorized'}),
      );
      expect(await repo().checkSession(), isFalse);
    },
  );
}
