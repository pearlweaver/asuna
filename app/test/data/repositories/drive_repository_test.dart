import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http_mock_adapter/http_mock_adapter.dart';
import 'package:perla/core/api/api_client.dart';
import 'package:perla/core/api/api_exception.dart';
import 'package:perla/core/clock.dart';
import 'package:perla/core/connectivity/connectivity_controller.dart';
import 'package:perla/data/db/app_database.dart';
import 'package:perla/data/repositories/drive_repository.dart';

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
  late List<RequestOptions> requests;

  setUp(() {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    dio = Dio(BaseOptions(baseUrl: 'http://127.0.0.1:8443'));
    adapter = DioAdapter(dio: dio);
    online = _Online(true);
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
  tearDown(() => db.close());

  DriveRepository repo({void Function()? onUnauthorized}) => DriveRepository(
    api: ApiClient(dio: dio),
    db: db,
    online: online,
    clock: _Clock(),
    onUnauthorized: onUnauthorized,
  );

  Map<String, dynamic> file(String name) => {
    'name': name,
    'is_dir': false,
    'size': 3,
    'modified': '2026-12-21T09:00:00',
  };

  Map<String, dynamic> folder(String name) => {
    'name': name,
    'is_dir': true,
    'size': null,
    'modified': '2026-12-21T09:00:00',
  };

  void stubListing(
    String path, {
    bool hidden = false,
    List<Map<String, dynamic>> entries = const [],
  }) {
    adapter.onGet(
      '/api/drive/list',
      queryParameters: {'path': path, 'hidden': hidden ? '1' : '0'},
      (s) => s.reply(200, {'ok': true, 'path': path, 'entries': entries}),
    );
  }

  test('online listing is cached and served offline without a call', () async {
    stubListing('', entries: [file('notes.txt'), folder('docs')]);
    final live = await repo().list('');
    expect(live.value.entries.map((e) => e.name), ['notes.txt', 'docs']);
    expect(live.value.entries.last.isDir, isTrue);
    expect(live.hasLiveConnection, isTrue);

    online.online = false;
    // A 401 would surface if the repository called the API while offline.
    adapter.onGet(
      '/api/drive/list',
      queryParameters: {'path': '', 'hidden': '0'},
      (s) => s.reply(401, {'error': 'unauthorized'}),
    );
    final cached = await repo().list('');
    expect(cached.value.entries.map((e) => e.name), ['notes.txt', 'docs']);
    expect(cached.fetchedAt, DateTime(2026, 12, 21, 10));
    expect(cached.hasLiveConnection, isFalse);
  });

  test('the hidden flag is sent to the daemon', () async {
    stubListing('docs', hidden: true, entries: [file('.env')]);
    final listing = await repo().list('docs', hidden: true);
    expect(listing.value.path, 'docs');
    expect(listing.value.entries.single.name, '.env');
  });

  test('a network error falls back to the cache', () async {
    stubListing('docs', entries: [file('a.txt')]);
    await repo().list('docs');
    adapter.onGet(
      '/api/drive/list',
      queryParameters: {'path': 'docs', 'hidden': '0'},
      (s) => s.throws(0, DioException(requestOptions: RequestOptions())),
    );
    final cached = await repo().list('docs', refresh: true);
    expect(cached.value.entries.single.name, 'a.txt');
  });

  test('a 401 serves the cache and reports unauthorized', () async {
    var unauthorized = 0;
    final hooked = repo(onUnauthorized: () => unauthorized++);
    stubListing('docs', entries: [file('a.txt')]);
    await hooked.list('docs');
    adapter.onGet(
      '/api/drive/list',
      queryParameters: {'path': 'docs', 'hidden': '0'},
      (s) => s.reply(401, {'error': 'unauthorized'}),
    );
    final cached = await hooked.list('docs', refresh: true);
    expect(cached.value.entries.single.name, 'a.txt');
    expect(cached.hasLiveConnection, isFalse);
    expect(unauthorized, 1);
  });

  test('a 401 without a cache rethrows and reports unauthorized', () async {
    var unauthorized = 0;
    final hooked = repo(onUnauthorized: () => unauthorized++);
    adapter.onGet(
      '/api/drive/list',
      queryParameters: {'path': 'docs', 'hidden': '0'},
      (s) => s.reply(401, {'error': 'unauthorized'}),
    );
    await expectLater(
      hooked.list('docs', refresh: true),
      throwsA(isA<ApiException>()),
    );
    expect(unauthorized, 1);
  });

  test('view returns the file content', () async {
    adapter.onGet(
      '/api/drive/view',
      queryParameters: {'path': 'notes.txt'},
      (s) => s.reply(200, {
        'ok': true,
        'filename': 'notes.txt',
        'content': 'hello',
      }),
    );
    expect(await repo().view('notes.txt'), 'hello');
  });

  test('download returns the raw bytes', () async {
    adapter.onGet(
      '/api/drive/download?path=notes.bin',
      (s) => s.reply(
        200,
        Uint8List.fromList([1, 2, 3]),
        headers: {
          Headers.contentTypeHeader: ['application/octet-stream'],
        },
      ),
    );
    expect(await repo().download('notes.bin'), [1, 2, 3]);
  });

  test(
    'mkdir posts parent and name then refreshes the parent listing',
    () async {
      adapter.onPost(
        '/api/drive/mkdir',
        data: {'path': 'docs', 'name': 'new'},
        (s) => s.reply(200, {'ok': true, 'path': 'docs/new'}),
      );
      stubListing('docs');
      await repo().mkdir('docs/new');
      expect(await db.driveDao.listing('docs'), isNotNull);
    },
  );

  test('delete posts the path then refreshes its parent listing', () async {
    adapter.onPost(
      '/api/drive/delete',
      data: {'path': 'docs/old.txt'},
      (s) => s.reply(200, {
        'ok': true,
        'trash': {
          'trash_name': 'old.txt',
          'name': 'old.txt',
          'path': 'docs/old.txt',
        },
      }),
    );
    stubListing('docs');
    final trashName = await repo().delete('docs/old.txt');
    expect(trashName, 'old.txt');
    expect(await db.driveDao.listing('docs'), isNotNull);
  });

  test(
    'restore posts the trash name then refreshes the restored parent',
    () async {
      adapter.onPost(
        '/api/drive/restore',
        data: {'trash_name': 'old.txt'},
        (s) => s.reply(200, {'ok': true, 'path': 'docs/old.txt'}),
      );
      stubListing('docs');
      await repo().restore('old.txt');
      expect(await db.driveDao.listing('docs'), isNotNull);
    },
  );

  test('copy and move post both paths and refresh the destination', () async {
    adapter.onPost(
      '/api/drive/copy',
      data: {'path': 'a.txt', 'dest': 'docs'},
      (s) => s.reply(200, {'ok': true, 'path': 'docs/a.txt'}),
    );
    stubListing('docs');
    await repo().copy('a.txt', 'docs');
    expect(await db.driveDao.listing('docs'), isNotNull);

    adapter.onPost(
      '/api/drive/move',
      data: {'path': 'docs/a.txt', 'dest': ''},
      (s) => s.reply(200, {'ok': true, 'path': 'a.txt'}),
    );
    stubListing('');
    await repo().move('docs/a.txt', '');
    expect(await db.driveDao.listing(''), isNotNull);
  });

  test('upload posts JSON data URLs and refreshes the directory', () async {
    adapter.onPost(
      '/api/drive/upload',
      data: {
        'path': 'docs',
        'files': [
          {
            'filename': 'a.bin',
            'data': 'data:application/octet-stream;base64,AQID',
          },
        ],
      },
      (s) => s.reply(200, {
        'ok': true,
        'saved': ['docs/a.bin'],
        'errors': null,
      }),
    );
    stubListing('docs');
    await repo().upload('docs', 'a.bin', [1, 2, 3]);
    final uploadRequest = requests.lastWhere(
      (r) => r.path == '/api/drive/upload',
    );
    final body = uploadRequest.data as Map<String, dynamic>;
    final files = body['files'] as List;
    expect(body['path'], 'docs');
    expect(files.single['filename'], 'a.bin');
    expect(files.single['data'], 'data:application/octet-stream;base64,AQID');
    expect(await db.driveDao.listing('docs'), isNotNull);
  });

  test('addToChat posts the path and returns the reply text', () async {
    adapter.onPost(
      '/api/drive/add-to-chat',
      data: {'path': 'notes.txt'},
      (s) => s.reply(200, {'ok': true, 'text': 'attached'}),
    );
    expect(await repo().addToChat('notes.txt'), 'attached');
  });

  test('a failed mutation throws the daemon error', () async {
    adapter.onPost(
      '/api/drive/mkdir',
      data: {'path': '', 'name': 'x'},
      (s) => s.reply(200, {'ok': false, 'error': 'already exists'}),
    );
    await expectLater(
      repo().mkdir('x'),
      throwsA(
        isA<ApiException>().having(
          (e) => e.message,
          'message',
          'already exists',
        ),
      ),
    );
  });

  test('refreshListing re-fetches and updates the cached listing', () async {
    stubListing('docs', entries: [file('a.txt')]);
    await repo().list('docs', refresh: true);
    stubListing('docs', entries: [file('a.txt'), folder('b')]);
    await repo().refreshListing('docs');
    final row = await db.driveDao.listing('docs');
    expect(row!.entriesJson, contains('"name":"b"'));
  });
}
