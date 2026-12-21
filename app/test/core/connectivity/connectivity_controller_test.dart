import 'dart:async';

import 'package:dio/dio.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http_mock_adapter/http_mock_adapter.dart';
import 'package:perla/core/api/api_client.dart';
import 'package:perla/core/connectivity/connectivity_controller.dart';

void main() {
  late Dio dio;
  late DioAdapter adapter;
  late ConnectivityController connectivity;

  ConnectivityController build({
    Duration interval = const Duration(seconds: 30),
    Duration healthTimeout = const Duration(seconds: 5),
  }) => ConnectivityController(
    api: ApiClient(dio: dio),
    interval: interval,
    healthTimeout: healthTimeout,
  );

  setUp(() {
    dio = Dio(BaseOptions(baseUrl: 'http://x'));
    adapter = DioAdapter(dio: dio);
    connectivity = build();
  });

  tearDown(() => connectivity.stop());

  test('health ok means online, an error means offline', () async {
    adapter.onGet('/api/health', (s) => s.reply(200, {'status': 'ok'}));
    await connectivity.checkNow();
    expect(connectivity.status, DaemonStatus.online);
    expect(connectivity.isOnline, isTrue);

    adapter.onGet('/api/health', (s) => s.reply(500, {'error': 'down'}));
    await connectivity.checkNow();
    expect(connectivity.status, DaemonStatus.offline);
    expect(connectivity.isOnline, isFalse);
  });

  test('starts unknown and swallows a network failure', () async {
    expect(connectivity.status, DaemonStatus.unknown);
    expect(connectivity.isOnline, isFalse);

    adapter.onGet(
      '/api/health',
      (s) => s.throws(
        0,
        DioException(
          requestOptions: RequestOptions(path: '/api/health'),
          type: DioExceptionType.connectionError,
          error: 'connection refused',
        ),
      ),
    );
    await expectLater(connectivity.checkNow(), completes);
    expect(connectivity.status, DaemonStatus.offline);
  });

  test('changes emits only when the status changes', () async {
    final events = <DaemonStatus>[];
    final sub = connectivity.changes.listen(events.add);
    addTearDown(sub.cancel);

    adapter.onGet('/api/health', (s) => s.reply(200, {'status': 'ok'}));
    await connectivity.checkNow();
    await connectivity.checkNow();
    await pumpEventQueue();
    expect(events, [DaemonStatus.online]);

    adapter.onGet('/api/health', (s) => s.reply(500, {'error': 'down'}));
    await connectivity.checkNow();
    await pumpEventQueue();
    expect(events, [DaemonStatus.online, DaemonStatus.offline]);
  });

  test('a check slower than healthTimeout counts as offline', () {
    fakeAsync((async) {
      final c = build(healthTimeout: const Duration(seconds: 5));
      adapter.onGet(
        '/api/health',
        (s) =>
            s.reply(200, {'status': 'ok'}, delay: const Duration(seconds: 10)),
      );

      unawaited(c.checkNow());
      async.elapse(const Duration(seconds: 5));
      expect(c.status, DaemonStatus.offline);

      // Let the late reply land: it must not flip the status back.
      async.elapse(const Duration(seconds: 5));
      expect(c.status, DaemonStatus.offline);
    });
  });

  test('start checks immediately then on every interval, stop cancels', () {
    fakeAsync((async) {
      var hits = 0;
      dio.interceptors.add(
        InterceptorsWrapper(
          onRequest: (options, handler) {
            hits++;
            handler.next(options);
          },
        ),
      );
      adapter.onGet('/api/health', (s) => s.reply(200, {'status': 'ok'}));
      final c = build(interval: const Duration(seconds: 30));

      c.start();
      async.elapse(Duration.zero);
      expect(hits, 1);
      expect(c.status, DaemonStatus.online);

      async.elapse(const Duration(seconds: 30));
      expect(hits, 2);

      async.elapse(const Duration(seconds: 30));
      expect(hits, 3);

      c.stop();
      async.elapse(const Duration(minutes: 5));
      expect(hits, 3);
    });
  });

  test('start twice does not double the polling', () {
    fakeAsync((async) {
      var hits = 0;
      dio.interceptors.add(
        InterceptorsWrapper(
          onRequest: (options, handler) {
            hits++;
            handler.next(options);
          },
        ),
      );
      adapter.onGet('/api/health', (s) => s.reply(200, {'status': 'ok'}));
      final c = build(interval: const Duration(seconds: 30));

      c.start();
      c.start();
      async.elapse(Duration.zero);
      expect(hits, 1);

      async.elapse(const Duration(seconds: 30));
      expect(hits, 2);
      c.stop();
    });
  });
}
