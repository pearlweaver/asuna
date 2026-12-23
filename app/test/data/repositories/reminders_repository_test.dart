import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http_mock_adapter/http_mock_adapter.dart';
import 'package:asuna/core/api/api_client.dart';
import 'package:asuna/core/api/api_exception.dart';
import 'package:asuna/core/clock.dart';
import 'package:asuna/core/connectivity/connectivity_controller.dart';
import 'package:asuna/data/db/app_database.dart';
import 'package:asuna/data/repositories/reminders_repository.dart';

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

  RemindersRepository repo({void Function()? onUnauthorized}) =>
      RemindersRepository(
        api: ApiClient(dio: dio),
        db: db,
        online: online,
        clock: _Clock(),
        onUnauthorized: onUnauthorized,
      );

  Map<String, dynamic> buckets() => {
    'pending': [
      {
        'id': 'r1',
        'due': '2026-12-21T11:00',
        'repeat': 'daily',
        'text': 'walk',
        'overdue': true,
      },
    ],
    'missed': [
      {
        'id': 'r2',
        'due': '2026-12-20T09:00',
        'text': 'late',
        'delivered': '2026-12-20T10:00',
      },
    ],
    'delivered': [
      {
        'id': 'r3',
        'due': '2026-12-20T08:00',
        'text': 'done',
        'delivered': '2026-12-20T08:01',
      },
    ],
  };

  void stubLoad(Map<String, dynamic> body) {
    adapter.onGet('/api/reminders', (s) => s.reply(200, body));
  }

  test(
    'online load caches the buckets and offline load maps them back',
    () async {
      stubLoad(buckets());
      final live = await repo().load(refresh: true);
      expect(live.value.pending.single.text, 'walk');
      expect(live.hasLiveConnection, isTrue);

      online.online = false;
      // A 401 would surface if the repository called the API while offline.
      adapter.onGet(
        '/api/reminders',
        (s) => s.reply(401, {'error': 'unauthorized'}),
      );
      final cached = await repo().load();
      expect(cached.value.pending.single.id, 'r1');
      expect(cached.value.pending.single.text, 'walk'); // ReminderRow.body
      expect(cached.value.pending.single.repeat, 'daily');
      expect(cached.value.pending.single.overdue, isTrue);
      expect(cached.value.missed.single.id, 'r2');
      expect(cached.value.delivered.single.delivered, '2026-12-20T08:01');
      expect(cached.fetchedAt, DateTime(2026, 12, 21, 10));
    },
  );

  test('a network error falls back to the cache', () async {
    stubLoad(buckets());
    await repo().load(refresh: true);
    adapter.onGet(
      '/api/reminders',
      (s) => s.throws(0, DioException(requestOptions: RequestOptions())),
    );
    expect((await repo().load(refresh: true)).value.pending, isNotEmpty);
  });

  test('a 401 serves the cache and reports unauthorized', () async {
    var unauthorized = 0;
    final hooked = repo(onUnauthorized: () => unauthorized++);
    stubLoad(buckets());
    await hooked.load(refresh: true);
    adapter.onGet(
      '/api/reminders',
      (s) => s.reply(401, {'error': 'unauthorized'}),
    );
    final cached = await hooked.load(refresh: true);
    expect(cached.value.pending.single.id, 'r1');
    expect(cached.hasLiveConnection, isFalse);
    expect(unauthorized, 1);
  });

  test('a 401 without a cache rethrows and reports unauthorized', () async {
    var unauthorized = 0;
    final hooked = repo(onUnauthorized: () => unauthorized++);
    adapter.onGet(
      '/api/reminders',
      (s) => s.reply(401, {'error': 'unauthorized'}),
    );
    await expectLater(
      hooked.load(refresh: true),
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

  test(
    'create posts the action payload and parses the daemon result',
    () async {
      adapter.onPost(
        '/api/reminders',
        data: {
          'action': 'create',
          'text': 'tea',
          'due': '2026-12-21T10:00',
          'repeat': 'daily',
        },
        (s) => s.reply(200, {'ok': true, 'id': 'r9', 'error': null}),
      );
      final result = await repo().create(
        text: 'tea',
        due: '2026-12-21T10:00',
        repeat: 'daily',
      );
      expect(result.ok, isTrue);
      expect(result.output, 'r9');
      expect(result.error, isNull);
    },
  );

  test('create surfaces a daemon-level failure in the ActionResult', () async {
    adapter.onPost(
      '/api/reminders',
      data: {'action': 'create', 'text': 'tea', 'due': 'tomorrow'},
      (s) => s.reply(200, {'ok': false, 'id': null, 'error': 'invalid due'}),
    );
    final result = await repo().create(text: 'tea', due: 'tomorrow');
    expect(result.ok, isFalse);
    expect(result.error, 'invalid due');
  });

  test('a daemon HTTP error becomes an ActionResult error', () async {
    adapter.onPost(
      '/api/reminders',
      data: {'action': 'create', 'text': 'tea', 'due': 'tomorrow'},
      (s) => s.reply(400, {'error': 'bad request'}),
    );
    final result = await repo().create(text: 'tea', due: 'tomorrow');
    expect(result.ok, isFalse);
    expect(result.error, 'bad request');
  });

  test('edit posts the id and only the fields it was given', () async {
    adapter.onPost(
      '/api/reminders',
      data: {'action': 'edit', 'id': 'r1', 'text': 'walk the dog'},
      (s) => s.reply(200, {'ok': true, 'id': 'r1', 'error': null}),
    );
    final result = await repo().edit(id: 'r1', text: 'walk the dog');
    expect(result.ok, isTrue);
    expect(result.output, 'r1');
    expect(result.error, isNull);
  });

  test('edit sends an empty repeat to clear the recurrence', () async {
    adapter.onPost(
      '/api/reminders',
      data: {
        'action': 'edit',
        'id': 'r1',
        'due': '2026-12-22T09:00',
        'repeat': '',
      },
      (s) => s.reply(200, {'ok': true, 'id': 'r1', 'error': null}),
    );
    final result = await repo().edit(
      id: 'r1',
      due: '2026-12-22T09:00',
      repeat: '',
    );
    expect(result.ok, isTrue);
  });

  test('edit surfaces a daemon-level failure in the ActionResult', () async {
    adapter.onPost(
      '/api/reminders',
      data: {'action': 'edit', 'id': 'nope', 'text': 'x'},
      (s) =>
          s.reply(200, {'ok': false, 'id': null, 'error': 'No pending reminder'}),
    );
    final result = await repo().edit(id: 'nope', text: 'x');
    expect(result.ok, isFalse);
    expect(result.error, 'No pending reminder');
  });

  test('edit still rethrows a 401 so auth can recover', () async {
    adapter.onPost(
      '/api/reminders',
      data: {'action': 'edit', 'id': 'r1', 'text': 'x'},
      (s) => s.reply(401, {'error': 'unauthorized'}),
    );
    await expectLater(
      repo().edit(id: 'r1', text: 'x'),
      throwsA(isA<ApiException>().having((e) => e.statusCode, 'status', 401)),
    );
  });

  test('cancel posts the id and returns the daemon result', () async {
    adapter.onPost(
      '/api/reminders',
      data: {'action': 'cancel', 'id': 'r1'},
      (s) => s.reply(200, {'ok': true, 'id': 'r1', 'error': null}),
    );
    final result = await repo().cancel('r1');
    expect(result.ok, isTrue);
    expect(result.output, 'r1');
  });

  test('create still rethrows a 401 so auth can recover', () async {
    adapter.onPost(
      '/api/reminders',
      data: {'action': 'cancel', 'id': 'r1'},
      (s) => s.reply(401, {'error': 'unauthorized'}),
    );
    await expectLater(
      repo().cancel('r1'),
      throwsA(isA<ApiException>().having((e) => e.statusCode, 'status', 401)),
    );
  });
}
