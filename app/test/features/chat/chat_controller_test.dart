import 'dart:io';

import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http_mock_adapter/http_mock_adapter.dart';
import 'package:asuna/core/api/api_client.dart';
import 'package:asuna/core/api/api_exception.dart';
import 'package:asuna/core/clock.dart';
import 'package:asuna/core/notifications/notification_service.dart';
import 'package:asuna/core/widgets/home_widget_bridge.dart';
import 'package:asuna/data/db/app_database.dart';
import 'package:asuna/data/models/history.dart';
import 'package:asuna/data/queue/send_item.dart';
import 'package:asuna/data/queue/send_queue.dart';
import 'package:asuna/data/repositories/cached.dart';
import 'package:asuna/data/repositories/history_repository.dart';
import 'package:asuna/features/chat/chat_controller.dart';
import 'package:asuna/features/chat/chat_message.dart';

/// Records what the home-screen widget would show.
class _WidgetPublisher implements HomeWidgetPublisher {
  final List<String> statuses = [];
  final List<String> replies = [];

  @override
  Future<void> publish({String? status, String? lastReply}) async {
    if (status != null) statuses.add(status);
    if (lastReply != null) replies.add(lastReply);
  }
}

class _Clock implements Clock {
  _Clock([DateTime? now]) : _now = now ?? DateTime(2026, 12, 21, 10);

  final DateTime _now;

  @override
  DateTime now() => _now;
}

/// Fake of the narrow [HistoryReader] seam (R7): no concrete repo needed.
class _History implements HistoryReader {
  _History([List<HistoryEntry>? entries]) : entries = entries ?? [];

  final List<HistoryEntry> entries;
  final List<String> days = [];

  /// When set, [day] throws it instead of returning [entries].
  Object? error;

  @override
  Future<Cached<List<HistoryEntry>>> day(
    String date, {
    bool refresh = false,
  }) async {
    days.add(date);
    final error = this.error;
    if (error != null) throw error;
    return Cached(value: entries);
  }
}

/// Fake of the narrow [ReplyNotifier] seam (R7).
class _Notifier implements ReplyNotifier {
  final List<String> replies = [];
  final List<String> prompts = [];

  @override
  Future<void> notifyReply(String text, {int tier = 1}) async {
    replies.add(text);
  }

  @override
  Future<void> notifyPrompt(String text, {required String hint}) async {
    prompts.add('$text · $hint');
  }
}

void main() {
  late Dio dio;
  late DioAdapter adapter;
  late AppDatabase db;
  late SendQueue queue;
  late _History history;
  late _Notifier notifier;
  late _WidgetPublisher widgetPublisher;
  late ChatController controller;
  late bool visible;

  setUp(() {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    dio = Dio(BaseOptions(baseUrl: 'http://x'));
    adapter = DioAdapter(dio: dio);
    queue = SendQueue(
      api: ApiClient(dio: dio),
      outbox: db.outboxDao,
      clock: _Clock(),
    );
    history = _History();
    notifier = _Notifier();
    visible = true;
    widgetPublisher = _WidgetPublisher();
    controller = ChatController(
      queue: queue,
      history: history,
      notifier: notifier,
      clock: _Clock(),
      isVisible: () => visible,
      widgetPublisher: widgetPublisher,
    );
    queue.setOnline(true);
    queue.setForeground(true);
  });

  tearDown(() async {
    controller.dispose();
    await queue.disposeQueue();
    await db.close();
  });

  Future<void> waitIdle() => pumpEventQueue();

  List<ChatMessage> messages(int tier) => controller.state.messagesFor(tier);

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

  test('a call entry collects its lines and finalises in place', () {
    final entryId = controller.startCallEntry(tier: 2, callId: 'call-1234');
    controller.appendCallLine(entryId, role: MessageRole.user, text: 'hello');
    controller.appendCallLine(
      entryId,
      role: MessageRole.assistant,
      text: 'hi',
      interrupted: true,
    );

    expect(messages(1), isEmpty, reason: 'the call stays on its own tier');
    final entry = messages(2).single.call!;
    expect(entry.callId, 'call-1234');
    expect(entry.endedAt, isNull);
    expect(entry.lines.map((line) => line.rendered), [
      'You: hello',
      'Asuna: hi [interrupted]',
    ]);

    controller.finishCallEntry(entryId);
    expect(messages(2).single.call!.endedAt, isNotNull);
  });

  test('finishing an empty call entry drops it', () {
    final entryId = controller.startCallEntry(tier: 1, callId: 'call-5678');
    expect(messages(1), hasLength(1));

    controller.finishCallEntry(entryId);

    expect(messages(1), isEmpty);
  });

  test('a call summary shows its duration and start hour', () {
    final entry = CallEntry(
      callId: 'call-9012',
      startedAt: DateTime(2026, 12, 21, 10, 5),
      endedAt: DateTime(2026, 12, 21, 10, 9, 30),
    );
    expect(entry.summary, 'Voice call · 4 min · 10:05');

    final short = CallEntry(
      callId: 'call-3456',
      startedAt: DateTime(2026, 12, 21, 10, 5),
      endedAt: DateTime(2026, 12, 21, 10, 5, 42),
    );
    expect(short.summary, 'Voice call · 42 s · 10:05');
  });

  test('a reply also reaches the home-screen widget', () async {
    adapter.onPost(
      '/api/text',
      data: {'message': 'hi', 'tier': 1},
      (s) => s.reply(200, {'text': 'widget me', 'tier': 1}),
    );
    await controller.sendText('hi');
    await waitIdle();
    expect(widgetPublisher.replies, ['widget me']);
  });

  test('a reply appends an assistant message to the right tier', () async {
    adapter.onPost(
      '/api/text',
      data: {'message': 'hi', 'tier': 1},
      (s) => s.reply(200, {'text': 'yo', 'tier': 1}),
    );

    await controller.sendText('hi');
    await waitIdle();

    final tier1 = messages(1);
    expect(tier1.map((m) => m.role), [MessageRole.user, MessageRole.assistant]);
    expect(tier1.map((m) => m.text), ['hi', 'yo']);
    expect(tier1.first.status, MessageStatus.sent);
    expect(tier1.last.status, MessageStatus.sent);
  });

  test(
    'a question sets state.prompt and the answered turn appends the reply',
    () async {
      adapter.onPost(
        '/api/text',
        data: {'message': 'hi', 'tier': 1},
        (s) => s.reply(200, questionPayload()),
      );
      // The exact body is the assertion: http_mock_adapter only matches a
      // request whose payload equals this map (R20).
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
        (s) => s.reply(200, {'text': 'done', 'tier': 1}),
      );

      await controller.sendText('hi');
      await waitIdle();

      final prompt = controller.state.prompt;
      expect(prompt, isA<QuestionPrompt>());
      expect((prompt! as QuestionPrompt).requestId, 'que_1');

      await controller.answerQuestion([
        ['yes'],
      ]);
      await waitIdle();

      expect(controller.state.prompt, isNull);
      expect(messages(1).last.role, MessageRole.assistant);
      expect(messages(1).last.text, 'done');
    },
  );

  test('a failed item shows an error chip on the user message', () async {
    adapter.onPost(
      '/api/text',
      data: {'message': 'hi', 'tier': 1},
      (s) => s.throws(0, DioException(requestOptions: RequestOptions())),
    );

    await controller.sendText('hi');
    await waitIdle();

    final user = messages(1).single;
    expect(user.role, MessageRole.user);
    expect(user.status, MessageStatus.failed);
    expect(controller.state.lastError, contains('check history'));
  });

  test(
    'tiers are isolated: a tier 2 reply never lands in the tier 1 transcript',
    () async {
      adapter.onPost(
        '/api/text',
        data: {'message': 'two', 'tier': 2},
        (s) => s.reply(200, {'text': 'reply two', 'tier': 2}),
      );

      await controller.sendText('two', tier: 2);
      await waitIdle();

      expect(messages(2).map((m) => m.text), ['two', 'reply two']);
      expect(messages(1), isEmpty);
    },
  );

  test('loadToday seeds each tier from today\'s history in order, skipping empties', () async {
    history.entries.addAll([
      HistoryEntry(
        time: '09:00',
        tier: 1,
        source: 'text',
        input: 'hello',
        response: 'hi there',
      ),
      HistoryEntry(
        time: '09:05',
        tier: 2,
        source: 'voice',
        input: '',
        response: 'only reply',
      ),
      HistoryEntry(
        time: '09:10',
        tier: 1,
        source: 'text',
        input: 'again',
        response: '',
      ),
      HistoryEntry(
        time: '09:15',
        tier: 1,
        source: 'text',
        input: '',
        response: '',
      ),
    ]);

    await controller.loadToday();

    expect(history.days, ['2026-12-21']);
    expect(messages(1).map((m) => '${m.role.name}:${m.text}'), [
      'user:hello',
      'assistant:hi there',
      'user:again',
    ]);
    expect(messages(2).map((m) => '${m.role.name}:${m.text}'), [
      'assistant:only reply',
    ]);
    expect(messages(1).first.at, DateTime(2026, 12, 21, 9));
    expect(messages(1).first.status, MessageStatus.sent);
  });

  test('loadToday keeps the transcript when history fails', () async {
    history.entries.add(
      HistoryEntry(
        time: '09:00',
        tier: 1,
        source: 'text',
        input: 'kept',
        response: '',
      ),
    );
    await controller.loadToday();
    expect(messages(1), hasLength(1));

    history.error = const ApiException(message: 'offline');
    await controller.loadToday();

    expect(controller.state.lastError, 'offline');
    expect(messages(1).single.text, 'kept');
  });

  test('sendVoice queues the clip and settles its bubble on the reply', () async {
    final file = File(
      '${Directory.systemTemp.path}/chat_voice_${DateTime.now().microsecondsSinceEpoch}.webm',
    );
    await file.writeAsBytes([1, 2, 3]);
    addTearDown(file.deleteSync);
    adapter.onPost(
      '/api/voice',
      data: Matchers.any,
      (s) => s.reply(200, {'text': 'heard you', 'tier': 1}),
    );

    await controller.sendVoice(file.path);
    await waitIdle();

    expect(messages(1).map((m) => m.text), ['Voice message', 'heard you']);
    expect(messages(1).first.status, MessageStatus.sent);
  });

  test('a blank voice turn drops the bubble and adds no answer', () async {
    final file = File(
      '${Directory.systemTemp.path}/chat_voice_blank_${DateTime.now().microsecondsSinceEpoch}.m4a',
    );
    await file.writeAsBytes([1, 2, 3]);
    addTearDown(file.deleteSync);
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

    // Even while the app is unfocused, a blank turn is not worth alerting.
    visible = false;
    await controller.sendVoice(file.path);
    await waitIdle();

    expect(messages(1), isEmpty);
    expect(notifier.replies, isEmpty);
  });

  test(
    'a reply notifies through ReplyNotifier only while not visible',
    () async {
      adapter.onPost(
        '/api/text',
        data: {'message': 'one', 'tier': 1},
        (s) => s.reply(200, {'text': 'first', 'tier': 1}),
      );
      adapter.onPost(
        '/api/text',
        data: {'message': 'two', 'tier': 1},
        (s) => s.reply(200, {'text': 'second', 'tier': 1}),
      );

      visible = false;
      await controller.sendText('one');
      await waitIdle();

      visible = true;
      await controller.sendText('two');
      await waitIdle();

      expect(notifier.replies, ['first']);
    },
  );

  test('a reply with no text never notifies', () async {
    adapter.onPost(
      '/api/text',
      data: {'message': 'draw it', 'tier': 1},
      (s) => s.reply(200, {'text': '', 'image': '/api/image/1', 'tier': 1}),
    );

    visible = false;
    await controller.sendText('draw it');
    await waitIdle();

    expect(notifier.replies, isEmpty);
  });

  test('a prompt notifies with an action hint while not visible', () async {
    adapter.onPost(
      '/api/text',
      data: {'message': 'ask me', 'tier': 1},
      (s) => s.reply(200, questionPayload()),
    );

    visible = false;
    await controller.sendText('ask me');
    await waitIdle();

    expect(controller.state.prompt, isA<QuestionPrompt>());
    expect(notifier.prompts, ['Q? · Open Asuna to answer']);
  });

  test('a prompt stays silent while visible', () async {
    adapter.onPost(
      '/api/text',
      data: {'message': 'ask me', 'tier': 1},
      (s) => s.reply(200, questionPayload()),
    );

    await controller.sendText('ask me');
    await waitIdle();

    expect(controller.state.prompt, isA<QuestionPrompt>());
    expect(notifier.prompts, isEmpty);
  });

  test(
    'interrupt clears the prompt and marks in-flight messages interrupted',
    () async {
      adapter.onPost(
        '/api/text',
        data: {'message': 'hi', 'tier': 1},
        (s) => s.reply(200, questionPayload()),
      );
      adapter.onPost(
        '/api/interrupt',
        data: {'tier': 1},
        (s) => s.reply(200, {'ok': true}),
      );

      await controller.sendText('hi');
      await waitIdle();
      expect(controller.state.prompt, isA<QuestionPrompt>());

      await controller.interrupt(1);
      await waitIdle();

      expect(controller.state.prompt, isNull);
      expect(messages(1).single.status, MessageStatus.interrupted);
    },
  );

  test('rejecting a confirm appends a cancelled assistant message', () async {
    adapter.onPost(
      '/api/text',
      data: {'message': 'delete it', 'tier': 1},
      (s) =>
          s.reply(200, {'text': 'Sure?', 'confirm_required': true, 'tier': 1}),
    );

    await controller.sendText('delete it');
    await waitIdle();
    expect(controller.state.prompt, isA<ConfirmPrompt>());

    await controller.confirm(false);
    await waitIdle();

    expect(controller.state.prompt, isNull);
    expect(messages(1).last.role, MessageRole.assistant);
    expect(messages(1).last.text, 'cancelled');
  });

  test('confirming resends the turn and appends its reply', () async {
    adapter.onPost(
      '/api/text',
      data: {'message': 'delete it', 'tier': 1},
      (s) =>
          s.reply(200, {'text': 'Sure?', 'confirm_required': true, 'tier': 1}),
    );
    adapter.onPost(
      '/api/text',
      data: {'message': 'delete it', 'tier': 1, 'confirm': true},
      (s) => s.reply(200, {'text': 'done', 'tier': 1}),
    );

    await controller.sendText('delete it');
    await waitIdle();
    expect(controller.state.prompt, isA<ConfirmPrompt>());

    await controller.confirm(true);
    await waitIdle();

    expect(controller.state.prompt, isNull);
    expect(messages(1).last.text, 'done');
  });

  test('retry re-pends a failed message and the reply settles it', () async {
    adapter.onPost(
      '/api/text',
      data: {'message': 'hi', 'tier': 1},
      (s) => s.throws(0, DioException(requestOptions: RequestOptions())),
    );

    await controller.sendText('hi');
    await waitIdle();
    final id = messages(1).single.id;
    expect(messages(1).single.status, MessageStatus.failed);

    adapter.reset();
    adapter.onPost(
      '/api/text',
      data: {'message': 'hi', 'tier': 1},
      (s) => s.reply(200, {'text': 'yo', 'tier': 1}),
    );

    await controller.retry(id);
    await waitIdle();

    expect(messages(1).map((m) => m.text), ['hi', 'yo']);
    expect(controller.state.lastError, isNull);
  });

  test('dismiss drops the failed message and its outbox row', () async {
    adapter.onPost(
      '/api/text',
      data: {'message': 'doomed', 'tier': 1},
      (s) => s.throws(0, DioException(requestOptions: RequestOptions())),
    );

    await controller.sendText('doomed');
    await waitIdle();
    final failed = messages(1).single;
    expect(failed.status, MessageStatus.failed);
    expect(await db.outboxDao.all(), hasLength(1));

    await controller.dismiss(failed.id);
    await waitIdle();

    expect(messages(1), isEmpty);
    expect(await db.outboxDao.all(), isEmpty);
    expect(controller.state.lastError, isNull);
  });

  test('sendText carries image and text attachments to the queue', () async {
    adapter.onPost(
      '/api/text',
      data: {
        'message': 'look',
        'tier': 2,
        'images': ['data:image/png;base64,AA'],
        'text_files': [
          {'filename': 'a.txt', 'data': 'data:text/plain;base64,QQ=='},
        ],
      },
      (s) => s.reply(200, {'text': 'seen', 'tier': 2}),
    );

    await controller.sendText(
      'look',
      tier: 2,
      imageDataUrls: ['data:image/png;base64,AA'],
      textFiles: [
        const TextAttachment(
          filename: 'a.txt',
          dataUrl: 'data:text/plain;base64,QQ==',
        ),
      ],
    );
    await waitIdle();

    expect(messages(2).first.imageUrl, 'data:image/png;base64,AA');
    expect(messages(2).first.tier, 2);
  });

  test('a permission prompt delegates the exact answer to the queue', () async {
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
      (s) => s.reply(200, {'text': 'ok', 'tier': 1}),
    );

    await controller.sendText('hi');
    await waitIdle();
    expect(controller.state.prompt, isA<PermissionPrompt>());

    await controller.answerPermission('once');
    await waitIdle();

    expect(controller.state.prompt, isNull);
    expect(messages(1).last.text, 'ok');
  });

  test(
    'interrupt cancels a queued item instead of marking it as sent',
    () async {
      final posted = <String>[];
      dio.interceptors.add(
        InterceptorsWrapper(
          onRequest: (options, handler) {
            final data = options.data;
            if (data is Map && data['message'] is String) {
              posted.add(data['message'] as String);
            }
            handler.next(options);
          },
        ),
      );
      adapter.onPost(
        '/api/text',
        data: {'message': 'one', 'tier': 1},
        (s) => s.reply(200, questionPayload()),
      );
      adapter.onPost(
        '/api/text',
        data: {'message': 'two', 'tier': 1},
        (s) => s.reply(200, {'text': 'second reply', 'tier': 1}),
      );
      adapter.onPost(
        '/api/interrupt',
        data: {'tier': 1},
        (s) => s.reply(200, {'ok': true}),
      );

      await controller.sendText('one');
      await waitIdle();
      await controller.sendText('two');
      await waitIdle();
      expect(messages(1).last.status, MessageStatus.pending);

      await controller.interrupt(1);
      await waitIdle();

      expect(posted, ['one']);
      expect(messages(1).last.status, MessageStatus.interrupted);
      expect(messages(1).any((m) => m.text == 'second reply'), isFalse);
    },
  );
}
