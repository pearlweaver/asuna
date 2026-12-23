import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http_mock_adapter/http_mock_adapter.dart';
import 'package:asuna/core/api/api_client.dart';
import 'package:asuna/core/api/api_exception.dart';
import 'package:asuna/core/api/endpoints.dart';

import '../../helpers/fake_api.dart';

void main() {
  late Dio dio;
  late DioAdapter adapter;
  late ApiClient api;
  late List<RequestOptions> requests;

  setUp(() {
    dio = Dio(BaseOptions(baseUrl: 'http://127.0.0.1:8443'));
    adapter = DioAdapter(dio: dio);
    api = fakeApi(adapter, token: 'tok');
    requests = <RequestOptions>[];
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) {
          requests.add(options);
          handler.next(options);
        },
      ),
    );
  });

  test('adds the bearer token and parses json', () async {
    adapter.onGet(
      '/api/history/days',
      (s) => s.reply(200, {
        'days': ['2026-12-21'],
      }),
    );
    final body = await api.getJson('/api/history/days');
    expect(body['days'], ['2026-12-21']);
    expect(requests.last.headers['Authorization'], 'Bearer tok');
    expect(
      dio.options.headers['Authorization'],
      isNull,
    ); // per-request, not global
  });

  test('getBytes decodes data: URLs locally, without a request', () async {
    final bytes = await api.getBytes(
      'data:image/png;base64,${base64Encode([1, 2, 3])}',
    );
    expect(bytes, [1, 2, 3]);
    expect(requests, isEmpty);
  });

  test('getJson forwards query parameters', () async {
    adapter.onGet(
      '/api/history/day',
      queryParameters: {'date': '2026-12-21'},
      (s) => s.reply(200, {'date': '2026-12-21'}),
    );
    final body = await api.getJson(
      Api.historyDay,
      query: {'date': '2026-12-21'},
    );
    expect(body['date'], '2026-12-21');
  });

  test('omits the authorization header when there is no token', () async {
    final anon = fakeApi(adapter);
    adapter.onGet('/api/health', (s) => s.reply(200, {'status': 'ok'}));
    await anon.getJson('/api/health');
    expect(requests.last.headers.containsKey('Authorization'), isFalse);
  });

  test('maps 401 to an unauthorized ApiException', () async {
    adapter.onGet(
      '/api/session/check',
      (s) => s.reply(401, {'error': 'unauthorized'}),
    );
    await expectLater(
      api.getJson('/api/session/check'),
      throwsA(
        isA<ApiException>().having(
          (e) => e.isUnauthorized,
          'isUnauthorized',
          true,
        ),
      ),
    );
  });

  test('surfaces the daemon error message', () async {
    adapter.onPost(
      '/api/gate',
      data: {'password': 'x'},
      (s) => s.reply(401, {'error': 'invalid password'}),
    );
    await expectLater(
      api.postJson('/api/gate', body: {'password': 'x'}),
      throwsA(
        isA<ApiException>().having(
          (e) => e.message,
          'message',
          'invalid password',
        ),
      ),
    );
  });

  test('falls back to a generic message when the daemon sends none', () async {
    adapter.onGet('/api/history/days', (s) => s.reply(500, {'detail': 'boom'}));
    await expectLater(
      api.getJson('/api/history/days'),
      throwsA(
        isA<ApiException>()
            .having((e) => e.statusCode, 'statusCode', 500)
            .having((e) => e.message, 'message', 'request failed'),
      ),
    );
  });

  test('maps a missing response to a network ApiException', () async {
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
    await expectLater(
      api.getJson('/api/health'),
      throwsA(
        isA<ApiException>().having((e) => e.isNetwork, 'isNetwork', true),
      ),
    );
  });

  test('turn calls carry the 1000s receive timeout', () async {
    adapter.onPost(
      '/api/text',
      data: {'message': 'hi'},
      (s) => s.reply(200, {'text': 'yo', 'tier': 1}),
    );
    await api.postJson(
      '/api/text',
      body: {'message': 'hi'},
      receiveTimeout: ApiClient.turnTimeout,
    );
    final req = requests.last;
    expect(req.receiveTimeout, const Duration(seconds: 1000));
    expect(req.connectTimeout, const Duration(seconds: 10));
  });

  test('ordinary calls default to the 30s receive timeout', () async {
    adapter.onGet('/api/health', (s) => s.reply(200, {'status': 'ok'}));
    await api.getJson('/api/health');
    expect(requests.last.receiveTimeout, const Duration(seconds: 30));
  });

  test('posts multipart form data', () async {
    final form = FormData.fromMap({
      'file': MultipartFile.fromBytes([1, 2, 3], filename: 'a.bin'),
    });
    adapter.onPost(
      '/api/voice',
      data: form,
      (s) => s.reply(200, {'text': 'ok'}),
    );
    final body = await api.postMultipart('/api/voice', form);
    expect(body['text'], 'ok');
  });

  test('getBytes returns the raw bytes', () async {
    adapter.onGet(
      '/api/drive/download',
      (s) => s.reply(
        200,
        Uint8List.fromList([1, 2, 3]),
        headers: {
          Headers.contentTypeHeader: ['application/octet-stream'],
        },
      ),
    );
    expect(await api.getBytes('/api/drive/download'), [1, 2, 3]);
  });

  test('drive builds drive paths', () {
    expect(Api.drive('list'), Api.driveList);
    expect(Api.drive('download'), '/api/drive/download');
  });
}
