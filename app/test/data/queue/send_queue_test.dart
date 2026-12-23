import 'dart:io';

import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http_mock_adapter/http_mock_adapter.dart';
import 'package:asuna/core/api/api_client.dart';
import 'package:asuna/core/clock.dart';
import 'package:asuna/data/db/app_database.dart';
import 'package:asuna/data/queue/send_item.dart';
import 'package:asuna/data/queue/send_queue.dart';

class _Clock implements Clock {
  @override
  DateTime now() => DateTime(2026, 12, 21);
}

void main() {
  late Dio dio;
  late DioAdapter adapter;
  late SendQueue queue;
  late AppDatabase db;
  late List<String> sentMessages;
  late List<FormData> sentForms;
  late int unauthorized;

  setUp(() {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    dio = Dio(BaseOptions(baseUrl: 'http://x'));
    adapter = DioAdapter(dio: dio);
    sentMessages = [];
    sentForms = [];
    unauthorized = 0;
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) {
          final data = options.data;
          if (data is Map && data['message'] is String) {
            sentMessages.add(data['message'] as String);
          }
          if (data is FormData) sentForms.add(data);
          handler.next(options);
        },
      ),
    );
    queue = SendQueue(
      api: ApiClient(dio: dio),
      outbox: db.outboxDao,
      clock: _Clock(),
      onUnauthorized: () => unauthorized++,
    );
  });

  tearDown(() async {
    await queue.disposeQueue();
    await db.close();
  });

  Future<void> waitIdle() => pumpEventQueue();

  /// Polls [condition] instead of sleeping a fixed delay: the guard timers
  /// run on wall-clock time, so a loaded machine can take longer than any
  /// guessed delay.
  Future<void> waitUntil(bool Function() condition) async {
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (!condition() && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  SendItem item(String id, {String message = 'hi', int tier = 1}) => SendItem(
    id: id,
    message: message,
    tier: tier,
    imageDataUrls: const [],
    textFiles: const [],
  );

  Map<String, dynamic> questionPayload() => {
    'question_required': true,
    'request_id': 'que_1',
    'questions': [
      {
        'key': 'k',
        'question': 'Q?',
        'description': '',
        'multiple': false,
        'custom': true,
        'options': <Object>[],
      },
    ],
    'tier': 1,
  };

  test('a queued message is sent and removed from the outbox', () async {
    adapter.onPost(
      '/api/text',
      data: {'message': 'hi', 'tier': 1},
      (s) =>
          s.reply(200, {'text': 'yo', 'tier': 1, 'question_required': false}),
    );
    queue.setOnline(true);
    queue.setForeground(true);
    await queue.enqueue(item('1'));
    await waitIdle();
    expect(await db.outboxDao.all(), isEmpty);
  });

  test(
    'a question pauses the item and answering resumes the same turn',
    () async {
      adapter.onPost(
        '/api/text',
        data: {'message': 'hi', 'tier': 1},
        (s) => s.reply(200, questionPayload()),
      );
      adapter.onPost(
        '/api/question',
        data: {
          'tier': 1,
          'request_id': 'que_1',
          'answers': [
            ['yes'],
          ],
          'dismiss': false,
        },
        (s) => s.reply(200, {
          'text': 'done',
          'tier': 1,
          'question_required': false,
        }),
      );
      queue.setOnline(true);
      queue.setForeground(true);
      await queue.enqueue(item('1'));
      await waitIdle();
      expect(queue.activePrompt, isA<QuestionPrompt>());
      await queue.answerQuestion([
        ['yes'],
      ]);
      await waitIdle();
      expect(queue.activePrompt, isNull);
      expect(await db.outboxDao.all(), isEmpty);
    },
  );

  test(
    'a stale prompt (404) fails the item without stranding the queue',
    () async {
      adapter.onPost(
        '/api/text',
        data: {'message': 'hi', 'tier': 1},
        (s) => s.reply(200, questionPayload()),
      );
      adapter.onPost(
        '/api/question',
        data: {
          'tier': 1,
          'request_id': 'que_1',
          'answers': [
            ['yes'],
          ],
          'dismiss': false,
        },
        (s) => s.reply(404, {'error': 'question not found'}),
      );
      adapter.onPost(
        '/api/text',
        data: {'message': 'next', 'tier': 1},
        (s) => s.reply(200, {'text': 'yo', 'tier': 1}),
      );
      queue.setOnline(true);
      queue.setForeground(true);
      await queue.enqueue(item('1'));
      await queue.enqueue(item('2', message: 'next'));
      await waitIdle();
      await queue.answerQuestion([
        ['yes'],
      ]);
      await waitIdle();
      final rows = await db.outboxDao.all();
      expect(rows.single.id, '1');
      expect(rows.single.status, 'failed');
      expect(rows.single.lastError, 'question not found');
      expect(queue.activePrompt, isNull);
    },
  );

  test('a network error is marked failed, never auto-resent', () async {
    adapter.onPost(
      '/api/text',
      data: {'message': 'hi', 'tier': 1},
      (s) => s.throws(0, DioException(requestOptions: RequestOptions())),
    );
    queue.setOnline(true);
    queue.setForeground(true);
    await queue.enqueue(item('1'));
    await waitIdle();
    final row = (await db.outboxDao.all()).single;
    expect(row.status, 'failed');
    expect(row.lastError, contains('check history'));
    expect(row.attempts, 1);
  });

  test('recover marks a sending row as interrupted', () async {
    await db.outboxDao.insert(
      OutboxRow(
        id: '1',
        message: 'hi',
        tier: 1,
        createdAt: DateTime(2026),
        attempts: 0,
        status: 'sending',
      ),
    );
    await queue.recover();
    final row = (await db.outboxDao.all()).single;
    expect(row.status, 'failed');
    expect(row.lastError, 'app was closed mid-turn - check history');
  });

  test('recover marks an awaitingPrompt row as interrupted', () async {
    await db.outboxDao.insert(
      OutboxRow(
        id: '1',
        message: 'hi',
        tier: 1,
        createdAt: DateTime(2026),
        attempts: 1,
        status: 'awaitingPrompt',
      ),
    );
    await queue.recover();
    final row = (await db.outboxDao.all()).single;
    expect(row.status, 'failed');
    expect(row.lastError, 'app was closed mid-turn - check history');
  });

  test('nothing drains while offline or backgrounded', () async {
    queue.setOnline(false);
    queue.setForeground(true);
    await queue.enqueue(item('1'));
    await waitIdle();
    expect((await db.outboxDao.all()).single.status, 'queued');

    queue.setForeground(false);
    queue.setOnline(true);
    await waitIdle();
    expect((await db.outboxDao.all()).single.status, 'queued');

    adapter.onPost(
      '/api/text',
      data: {'message': 'hi', 'tier': 1},
      (s) => s.reply(200, {'text': 'yo', 'tier': 1}),
    );
    queue.setForeground(true);
    await waitIdle();
    expect(await db.outboxDao.all(), isEmpty);
  });

  test('a permission prompt pauses and the reply resumes the turn', () async {
    adapter.onPost(
      '/api/text',
      data: {'message': 'hi', 'tier': 1},
      (s) => s.reply(200, {
        'permission_required': true,
        'request_id': 'per_1',
        'permission': 'bash',
        'patterns': ['rm -rf build'],
        'command': 'rm -rf build',
        'directories': ['/tmp'],
        'tier': 1,
      }),
    );
    adapter.onPost(
      '/api/permission',
      data: {'tier': 1, 'request_id': 'per_1', 'reply': 'once'},
      (s) =>
          s.reply(200, {'text': 'ok', 'tier': 1, 'question_required': false}),
    );
    queue.setOnline(true);
    queue.setForeground(true);
    await queue.enqueue(item('1'));
    await waitIdle();
    expect(queue.activePrompt, isA<PermissionPrompt>());
    await queue.answerPermission('once');
    await waitIdle();
    expect(queue.activePrompt, isNull);
    expect(await db.outboxDao.all(), isEmpty);
  });

  test('items on one tier are sent in FIFO order', () async {
    adapter.onPost(
      '/api/text',
      data: {'message': 'first', 'tier': 1},
      (s) => s.reply(200, {'text': 'one', 'tier': 1}),
    );
    adapter.onPost(
      '/api/text',
      data: {'message': 'second', 'tier': 1},
      (s) => s.reply(200, {'text': 'two', 'tier': 1}),
    );
    queue.setOnline(true);
    queue.setForeground(true);
    await queue.enqueue(item('1', message: 'first'));
    await queue.enqueue(item('2', message: 'second'));
    await waitIdle();
    expect(sentMessages, ['first', 'second']);
    expect(await db.outboxDao.all(), isEmpty);
  });

  test('a prompt on one tier does not block another tier', () async {
    adapter.onPost(
      '/api/text',
      data: {'message': 'blocked', 'tier': 1},
      (s) => s.reply(200, questionPayload()),
    );
    adapter.onPost(
      '/api/text',
      data: {'message': 'free', 'tier': 2},
      (s) => s.reply(200, {'text': 'two', 'tier': 2}),
    );
    queue.setOnline(true);
    queue.setForeground(true);
    await queue.enqueue(item('1', message: 'blocked'));
    await queue.enqueue(item('2', message: 'free', tier: 2));
    await waitIdle();
    expect(queue.activePrompt, isA<QuestionPrompt>());
    final rows = await db.outboxDao.all();
    expect(rows.single.id, '1');
    expect(rows.single.status, 'awaitingPrompt');
  });

  test('retry sends a failed item again', () async {
    adapter.onPost(
      '/api/text',
      data: {'message': 'hi', 'tier': 1},
      (s) => s.throws(0, DioException(requestOptions: RequestOptions())),
    );
    queue.setOnline(true);
    queue.setForeground(true);
    await queue.enqueue(item('1'));
    await waitIdle();
    expect((await db.outboxDao.all()).single.status, 'failed');

    adapter.reset();
    adapter.onPost(
      '/api/text',
      data: {'message': 'hi', 'tier': 1},
      (s) => s.reply(200, {'text': 'yo', 'tier': 1}),
    );
    await queue.retry('1');
    await waitIdle();
    expect(await db.outboxDao.all(), isEmpty);
  });

  test('dismiss drops an item from the outbox', () async {
    adapter.onPost(
      '/api/text',
      data: {'message': 'hi', 'tier': 1},
      (s) => s.throws(0, DioException(requestOptions: RequestOptions())),
    );
    queue.setOnline(true);
    queue.setForeground(true);
    await queue.enqueue(item('1'));
    await waitIdle();
    await queue.dismiss('1');
    expect(await db.outboxDao.all(), isEmpty);
  });

  test(
    'a 401 fails the item and reports the session as unauthorized',
    () async {
      adapter.onPost(
        '/api/text',
        data: {'message': 'hi', 'tier': 1},
        (s) => s.reply(401, {'error': 'unauthorized'}),
      );
      queue.setOnline(true);
      queue.setForeground(true);
      await queue.enqueue(item('1'));
      await waitIdle();
      expect((await db.outboxDao.all()).single.status, 'failed');
      expect(unauthorized, 1);
    },
  );

  test('a confirm prompt re-sends the message with confirm on yes', () async {
    adapter.onPost(
      '/api/text',
      data: {'message': 'delete it', 'tier': 2},
      (s) => s.reply(200, {
        'text': 'Sure?',
        'confirm_required': true,
        'action': 'delete',
        'tier': 2,
      }),
    );
    adapter.onPost(
      '/api/text',
      data: {'message': 'delete it', 'tier': 2, 'confirm': true},
      (s) => s.reply(200, {'text': 'done', 'tier': 2}),
    );
    queue.setOnline(true);
    queue.setForeground(true);
    await queue.enqueue(item('1', message: 'delete it', tier: 2));
    await waitIdle();
    expect(queue.activePrompt, isA<ConfirmPrompt>());
    await queue.confirm(true);
    await waitIdle();
    expect(queue.activePrompt, isNull);
    expect(await db.outboxDao.all(), isEmpty);
  });

  test('rejecting a confirm finishes the item without a reply', () async {
    adapter.onPost(
      '/api/text',
      data: {'message': 'delete it', 'tier': 2},
      (s) =>
          s.reply(200, {'text': 'Sure?', 'confirm_required': true, 'tier': 2}),
    );
    queue.setOnline(true);
    queue.setForeground(true);
    await queue.enqueue(item('1', message: 'delete it', tier: 2));
    await waitIdle();
    expect(queue.activePrompt, isA<ConfirmPrompt>());
    await queue.confirm(false);
    await waitIdle();
    expect(queue.activePrompt, isNull);
    expect(await db.outboxDao.all(), isEmpty);
  });

  test('an unanswered question expires and fails the item', () async {
    adapter.onPost(
      '/api/text',
      data: {'message': 'hi', 'tier': 1},
      (s) => s.reply(200, questionPayload()),
    );
    final expiring = SendQueue(
      api: ApiClient(dio: dio),
      outbox: db.outboxDao,
      clock: _Clock(),
      questionGuard: const Duration(milliseconds: 10),
    );
    addTearDown(expiring.disposeQueue);
    expiring.setOnline(true);
    expiring.setForeground(true);
    await expiring.enqueue(item('1'));
    await waitIdle();
    expect(expiring.activePrompt, isA<QuestionPrompt>());

    await waitUntil(() => expiring.activePrompt == null);
    await waitIdle();
    expect(expiring.activePrompt, isNull);
    final row = (await db.outboxDao.all()).single;
    expect(row.status, 'failed');
    expect(row.lastError, 'prompt expired without an answer');
  });

  test('a reply is published on the event stream', () async {
    adapter.onPost(
      '/api/text',
      data: {'message': 'hi', 'tier': 1},
      (s) => s.reply(200, {'text': 'yo', 'tier': 1}),
    );
    final events = <QueueEvent>[];
    final sub = queue.events.listen(events.add);
    addTearDown(sub.cancel);
    queue.setOnline(true);
    queue.setForeground(true);
    await queue.enqueue(item('1'));
    await waitIdle();
    expect(events.whereType<ReplyReceived>().single.reply.text, 'yo');
    expect(events.whereType<ItemUpdated>().last.item.status, SendStatus.done);
  });

  test('recover re-drains a queued row from a previous run', () async {
    await db.outboxDao.insert(
      OutboxRow(
        id: '1',
        message: 'old',
        tier: 1,
        createdAt: DateTime(2026),
        attempts: 0,
        status: 'queued',
      ),
    );
    adapter.onPost(
      '/api/text',
      data: {'message': 'old', 'tier': 1},
      (s) => s.reply(200, {'text': 'yo', 'tier': 1}),
    );
    queue.setOnline(true);
    queue.setForeground(true);
    await queue.recover();
    await waitIdle();
    expect(await db.outboxDao.all(), isEmpty);
  });

  test('interrupt clears a parked prompt for its tier', () async {
    adapter.onPost(
      '/api/text',
      data: {'message': 'hi', 'tier': 1},
      (s) => s.reply(200, questionPayload()),
    );
    adapter.onPost(
      '/api/interrupt',
      data: {'tier': 1},
      (s) => s.reply(200, {'ok': true, 'interrupted': true, 'tier': 1}),
    );
    queue.setOnline(true);
    queue.setForeground(true);
    await queue.enqueue(item('1'));
    await waitIdle();
    expect(queue.activePrompt, isA<QuestionPrompt>());
    await queue.interrupt(1);
    await waitIdle();
    expect(queue.activePrompt, isNull);
    expect(await db.outboxDao.all(), isEmpty);
  });

  test(
    'an answered permission does not expire while the resume is in flight',
    () async {
      adapter.onPost(
        '/api/text',
        data: {'message': 'hi', 'tier': 1},
        (s) => s.reply(200, {
          'permission_required': true,
          'request_id': 'per_1',
          'permission': 'bash',
          'patterns': <Object>[],
          'directories': <Object>[],
          'tier': 1,
        }),
      );
      adapter.onPost(
        '/api/permission',
        data: {'tier': 1, 'request_id': 'per_1', 'reply': 'once'},
        (s) => s.reply(200, {
          'text': 'slow reply',
          'tier': 1,
        }, delay: const Duration(milliseconds: 200)),
      );
      final guarded = SendQueue(
        api: ApiClient(dio: dio),
        outbox: db.outboxDao,
        clock: _Clock(),
        permissionGuard: const Duration(milliseconds: 50),
      );
      addTearDown(guarded.disposeQueue);
      final events = <QueueEvent>[];
      final sub = guarded.events.listen(events.add);
      addTearDown(sub.cancel);
      guarded.setOnline(true);
      guarded.setForeground(true);
      await guarded.enqueue(item('1'));
      await waitIdle();
      expect(guarded.activePrompt, isA<PermissionPrompt>());

      // The resume POST takes 200 ms - well past the 50 ms guard - so an
      // answer that is in flight must not be expired under it.
      await guarded.answerPermission('once');
      await waitIdle();
      expect(guarded.activePrompt, isNull);
      expect(events.whereType<ReplyReceived>().single.reply.text, 'slow reply');
      expect(events.whereType<ItemFailed>(), isEmpty);
      expect(await db.outboxDao.all(), isEmpty);
    },
  );

  test('a voice item is posted to the voice route as multipart', () async {
    final file = File(
      '${Directory.systemTemp.path}/send_queue_voice_${DateTime.now().microsecondsSinceEpoch}.webm',
    );
    await file.writeAsBytes([1, 2, 3]);
    addTearDown(() => file.deleteSync());
    adapter.onPost(
      '/api/voice',
      data: Matchers.any,
      (s) => s.reply(200, {'text': 'heard', 'tier': 1}),
    );
    queue.setOnline(true);
    queue.setForeground(true);
    await queue.enqueue(
      SendItem(
        id: '1',
        message: '',
        tier: 1,
        imageDataUrls: const [],
        textFiles: const [],
        voiceFilePath: file.path,
      ),
    );
    await waitIdle();
    expect(await db.outboxDao.all(), isEmpty);
  });

  test('an m4a voice item keeps its filename in the audio part', () async {
    final file = File(
      '${Directory.systemTemp.path}/send_queue_voice_${DateTime.now().microsecondsSinceEpoch}.m4a',
    );
    await file.writeAsBytes([1, 2, 3]);
    addTearDown(() => file.deleteSync());
    adapter.onPost(
      '/api/voice',
      data: Matchers.any,
      (s) => s.reply(200, {'text': 'heard', 'tier': 2}),
    );
    queue.setOnline(true);
    queue.setForeground(true);
    await queue.enqueue(
      SendItem(id: '1', message: '', tier: 2, voiceFilePath: file.path),
    );
    await waitIdle();

    final form = sentForms.single;
    expect(form.files.single.key, 'audio');
    expect(form.files.single.value.filename, endsWith('.m4a'));
    expect(
      form.fields.singleWhere((field) => field.key == 'tier').value,
      '2',
    );
    expect(await db.outboxDao.all(), isEmpty);
  });

  test('a blank voice reply drops the item without a reply', () async {
    final file = File(
      '${Directory.systemTemp.path}/send_queue_blank_${DateTime.now().microsecondsSinceEpoch}.m4a',
    );
    await file.writeAsBytes([1, 2, 3]);
    addTearDown(() => file.deleteSync());
    adapter.onPost(
      '/api/voice',
      data: Matchers.any,
      (s) => s.reply(200, {
        'transcript': '',
        'text': null,
        'clip': null,
        'voice': null,
        'tier': 1,
        'blank': true,
      }),
    );
    final events = <QueueEvent>[];
    final sub = queue.events.listen(events.add);
    addTearDown(sub.cancel);
    queue.setOnline(true);
    queue.setForeground(true);
    await queue.enqueue(
      SendItem(id: '1', message: '', tier: 1, voiceFilePath: file.path),
    );
    await waitIdle();

    expect(events.whereType<ReplyReceived>(), isEmpty);
    expect(events.whereType<BlankTurn>().single.itemId, '1');
    expect(await db.outboxDao.all(), isEmpty);
  });

  test('a cancelled queued item is never sent', () async {
    queue.setOnline(false);
    queue.setForeground(true);
    await queue.enqueue(item('1'));
    await waitIdle();
    expect((await db.outboxDao.all()).single.status, 'queued');

    expect(await queue.cancelQueued('1'), isTrue);
    expect(await db.outboxDao.all(), isEmpty);

    adapter.onPost(
      '/api/text',
      data: {'message': 'hi', 'tier': 1},
      (s) => s.reply(200, {'text': 'yo', 'tier': 1}),
    );
    queue.setOnline(true);
    await waitIdle();
    expect(sentMessages, isEmpty);
  });

  test('cancelling an in-flight item is refused', () async {
    adapter.onPost(
      '/api/text',
      data: {'message': 'hi', 'tier': 1},
      (s) => s.reply(200, {
        'text': 'yo',
        'tier': 1,
      }, delay: const Duration(milliseconds: 100)),
    );
    queue.setOnline(true);
    queue.setForeground(true);
    await queue.enqueue(item('1'));
    await waitIdle();

    expect(await queue.cancelQueued('1'), isFalse);
    await Future<void>.delayed(const Duration(milliseconds: 150));
    await waitIdle();
    expect(await db.outboxDao.all(), isEmpty);
  });
}
