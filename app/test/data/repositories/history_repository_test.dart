import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http_mock_adapter/http_mock_adapter.dart';
import 'package:asuna/core/api/api_client.dart';
import 'package:asuna/core/api/api_exception.dart';
import 'package:asuna/core/clock.dart';
import 'package:asuna/core/connectivity/connectivity_controller.dart';
import 'package:asuna/data/db/app_database.dart';
import 'package:asuna/data/repositories/history_repository.dart';

class _Online implements OnlineStatus {
  _Online(this.online);

  bool online;

  @override
  bool get isOnline => online;
}

class _Clock implements Clock {
  @override
  DateTime now() => DateTime(2026, 12, 21, 10);
}

void main() {
  const date = '2026-12-21';
  late AppDatabase db;
  late Dio dio;
  late DioAdapter adapter;
  late _Online online;

  setUp(() {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    dio = Dio(BaseOptions(baseUrl: 'http://127.0.0.1:8443'));
    adapter = DioAdapter(dio: dio);
    online = _Online(true);
  });
  tearDown(() => db.close());

  HistoryRepository repo({void Function()? onUnauthorized}) =>
      HistoryRepository(
        api: ApiClient(dio: dio),
        db: db,
        online: online,
        clock: _Clock(),
        onUnauthorized: onUnauthorized,
      );

  Map<String, dynamic> entry({
    String input = 'hi',
    String response = 'yo',
    Map<String, dynamic>? file,
    String? voice,
  }) => {
    'time': '09:00',
    'tier': 1,
    'source': 'remote',
    'input': input,
    'response': response,
    'file': file,
    'voice': voice,
  };

  void stubDay(List<Map<String, dynamic>> entries) {
    adapter.onGet(
      '/api/history/day',
      queryParameters: {'date': date},
      (s) => s.reply(200, {'date': date, 'entries': entries}),
    );
  }

  test('online fetch is written to the cache', () async {
    stubDay([entry()]);
    final day = await repo().day(date, refresh: true);
    expect(day.value.single.input, 'hi');
    expect(day.hasLiveConnection, isTrue);

    online.online = false;
    final cached = await repo().day(date);
    expect(cached.value.single.response, 'yo');
    expect(cached.fetchedAt, DateTime(2026, 12, 21, 10));
    expect(cached.hasLiveConnection, isFalse);
  });

  test('a network error falls back to the cache', () async {
    stubDay([entry()]);
    await repo().day(date, refresh: true);
    adapter.onGet(
      '/api/history/day',
      queryParameters: {'date': date},
      (s) => s.throws(0, DioException(requestOptions: RequestOptions())),
    );
    final cached = await repo().day(date, refresh: true);
    expect(cached.value.single.input, 'hi');
  });

  test(
    'a 401 serves the cache and reports the session as unauthorized',
    () async {
      var unauthorized = 0;
      final hooked = repo(onUnauthorized: () => unauthorized++);
      stubDay([entry(input: 'first', response: 'cached')]);
      await hooked.day(date, refresh: true);
      adapter.onGet(
        '/api/history/day',
        queryParameters: {'date': date},
        (s) => s.reply(401, {'error': 'unauthorized'}),
      );
      final cached = await hooked.day(date, refresh: true);
      expect(cached.value.single.input, 'first');
      expect(cached.hasLiveConnection, isFalse);
      expect(unauthorized, 1);
    },
  );

  test('a 401 without a cache rethrows and reports unauthorized', () async {
    var unauthorized = 0;
    final hooked = repo(onUnauthorized: () => unauthorized++);
    adapter.onGet(
      '/api/history/day',
      queryParameters: {'date': date},
      (s) => s.reply(401, {'error': 'unauthorized'}),
    );
    await expectLater(
      hooked.day(date, refresh: true),
      throwsA(
        isA<ApiException>().having(
          (e) => e.isUnauthorized,
          'isUnauthorized',
          true,
        ),
      ),
    );
    expect(unauthorized, 1);
  });

  test('offline reads the cache without calling the API', () async {
    stubDay([entry()]);
    await repo().day(date, refresh: true);
    online.online = false;
    // A 401 would surface if the repository called the API while offline.
    adapter.onGet(
      '/api/history/day',
      queryParameters: {'date': date},
      (s) => s.reply(401, {'error': 'unauthorized'}),
    );
    final cached = await repo().day(date);
    expect(cached.value.single.input, 'hi');
  });

  test('file and voice references survive the cache round-trip', () async {
    stubDay([
      entry(file: {'filename': 'image.png', 'id': 'abc123'}, voice: 'turn.wav'),
    ]);
    await repo().day(date, refresh: true);
    online.online = false;
    final cached = await repo().day(date);
    expect(cached.value.single.file?.filename, 'image.png');
    expect(cached.value.single.file?.id, 'abc123');
    expect(cached.value.single.voice, 'turn.wav');
  });

  test('days are cached in kv with their fetch time', () async {
    adapter.onGet(
      '/api/history/days',
      (s) => s.reply(200, {
        'days': ['2026-12-21', '2026-12-20'],
      }),
    );
    final live = await repo().days(refresh: true);
    expect(live.value, ['2026-12-21', '2026-12-20']);
    expect(live.hasLiveConnection, isTrue);

    online.online = false;
    adapter.onGet(
      '/api/history/days',
      (s) => s.reply(401, {'error': 'unauthorized'}),
    );
    final cached = await repo().days();
    expect(cached.value, ['2026-12-21', '2026-12-20']);
    expect(cached.fetchedAt, DateTime(2026, 12, 21, 10));
    expect(cached.hasLiveConnection, isFalse);
  });

  test('a network error falls back to the cached days', () async {
    adapter.onGet(
      '/api/history/days',
      (s) => s.reply(200, {
        'days': ['2026-12-21'],
      }),
    );
    await repo().days(refresh: true);
    adapter.onGet(
      '/api/history/days',
      (s) => s.throws(0, DioException(requestOptions: RequestOptions())),
    );
    expect((await repo().days(refresh: true)).value, ['2026-12-21']);
  });
}
