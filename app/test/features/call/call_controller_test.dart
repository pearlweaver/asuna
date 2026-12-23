// The call's state machine, with the three platform edges faked: the API (a
// mocked Dio), the microphone (a fake recorder feeding amplitude samples) and
// the avatar page (a fake channel). The rules under test are the web call's:
// the tier is pinned at start, a 403 pauses for elevation instead of switching
// tier, a 401 ends and re-locks, hang-up interrupts only a running turn,
// permission prompts are tap-only, and each side of a turn lands in the chat
// exactly once.
import 'dart:async';
import 'dart:io';
import 'dart:ui' show AppLifecycleState;

import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http_mock_adapter/http_mock_adapter.dart';
import 'package:asuna/core/api/api_client.dart';
import 'package:asuna/core/audio/clip_player.dart';
import 'package:asuna/core/auth/auth_controller.dart';
import 'package:asuna/core/auth/local_token_source.dart';
import 'package:asuna/core/auth/token_store.dart';
import 'package:asuna/core/clock.dart';
import 'package:asuna/core/notifications/notification_service.dart';
import 'package:asuna/core/voice/voice_recorder.dart';
import 'package:asuna/data/db/app_database.dart';
import 'package:asuna/data/models/history.dart';
import 'package:asuna/data/queue/send_queue.dart';
import 'package:asuna/data/repositories/cached.dart';
import 'package:asuna/data/repositories/history_repository.dart';
import 'package:asuna/features/call/avatar_webview.dart';
import 'package:asuna/features/call/call_background_service.dart';
import 'package:asuna/features/call/call_controller.dart';
import 'package:asuna/features/chat/chat_controller.dart';
import 'package:asuna/features/chat/chat_message.dart';

class _Clock implements Clock {
  @override
  DateTime now() => DateTime(2026, 12, 23, 10);
}

class _History implements HistoryReader {
  @override
  Future<Cached<List<HistoryEntry>>> day(
    String date, {
    bool refresh = false,
  }) async => const Cached(value: []);
}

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

class _NoLocalToken implements LocalTokenSource {
  @override
  Future<String?> read() async => null;
}

/// Records every request the controller makes, including multipart fields.
class _Requests extends Interceptor {
  final List<RequestOptions> calls = [];

  List<String> get paths => calls.map((call) => call.path).toList();

  RequestOptions last(String path) =>
      calls.lastWhere((call) => call.path == path);

  @override
  void onRequest(RequestOptions options, RequestInterceptorHandler handler) {
    calls.add(options);
    handler.next(options);
  }
}

class _FakeRecorder implements VoiceRecorder {
  final StreamController<double> _levels = StreamController.broadcast();

  int startCalls = 0;
  int stopCalls = 0;
  int cancelCalls = 0;
  bool denyPermission = false;
  String? nextPath = '/tmp/utterance.m4a';

  /// What each [start] asked of the recorder's audio focus.
  final List<bool> focusRequests = [];

  /// Holds [start] open, like a permission dialog waiting on the user.
  Completer<void>? startGate;

  @override
  bool get isSupported => true;

  @override
  Future<void> start({bool requestAudioFocus = true}) async {
    startCalls++;
    focusRequests.add(requestAudioFocus);
    final gate = startGate;
    if (gate != null) await gate.future;
    if (denyPermission) throw const MicrophonePermissionDenied();
  }

  @override
  Future<String?> stop() async {
    stopCalls++;
    return nextPath;
  }

  @override
  Future<void> cancel() async {
    cancelCalls++;
  }

  @override
  Stream<double> amplitudes({
    Duration interval = const Duration(milliseconds: 50),
  }) => _levels.stream;

  void level(double rms) => _levels.add(rms);

  Future<void> close() => _levels.close();
}

class _FakeAvatar implements CallAvatar {
  final StreamController<Map<String, dynamic>> _events =
      StreamController.broadcast();
  final List<String> commands = [];

  @override
  Stream<Map<String, dynamic>> get messages => _events.stream;

  void emit(Map<String, dynamic> message) => _events.add(message);

  @override
  void setToken(String token) => commands.add('token:$token');

  @override
  void setState(String state) => commands.add('state:$state');

  @override
  void play(String clipPath, String id) => commands.add('play:$clipPath:$id');

  @override
  void stop() => commands.add('stop');

  @override
  void emote(String name) => commands.add('emote:$name');

  Future<void> close() => _events.close();
}

class _FakeClipPlayer implements ClipPlayer {
  final List<String> clips = [];
  int stops = 0;
  Completer<void>? _pending;

  @override
  Future<void> playClip(String clipPath) {
    clips.add(clipPath);
    return (_pending = Completer<void>()).future;
  }

  void finish() => _pending?.complete();

  @override
  Future<void> stop() async {
    stops++;
  }
}

/// A clip player with no audio device: every play fails.
class _FailingClipPlayer implements ClipPlayer {
  final List<String> clips = [];

  @override
  Future<void> playClip(String clipPath) async {
    clips.add(clipPath);
    throw Exception('no audio device');
  }

  @override
  Future<void> stop() async {}
}

/// Stands in for the Android foreground service: records starts/stops and can
/// report itself unavailable or simulate the notification's Hang up button.
class _FakeCallService implements CallBackgroundService {
  bool available = true;
  bool running = false;
  int starts = 0;
  int stops = 0;
  final StreamController<void> _hangUps = StreamController<void>.broadcast();

  @override
  bool get isAvailable => available;

  @override
  Future<bool> start() async {
    starts++;
    if (!available) return false;
    running = true;
    return true;
  }

  @override
  Future<void> stop() async {
    stops++;
    running = false;
  }

  @override
  Stream<void> get hangUpRequests => _hangUps.stream;

  @override
  void dispose() {
    unawaited(_hangUps.close());
  }

  /// Presses the ongoing notification's Hang up button.
  void hangUp() => _hangUps.add(null);
}

/// Holds a request open so a test can act while the turn is in flight.
class _Hold extends Interceptor {
  Completer<void>? gate;

  @override
  void onRequest(RequestOptions options, RequestInterceptorHandler handler) {
    final gate = this.gate;
    if (gate != null && options.path == '/api/voice') {
      gate.future.then((_) => handler.next(options));
      return;
    }
    handler.next(options);
  }
}

void main() {
  late Dio dio;
  late DioAdapter adapter;
  late _Requests requests;
  late AppDatabase db;
  late SendQueue queue;
  late ChatController chat;
  late AuthController auth;
  late InMemoryTokenStore store;
  late _FakeRecorder recorder;
  late _FakeAvatar avatar;
  late _FakeClipPlayer clips;
  late _FakeCallService service;
  late _Notifier notifier;
  late bool visible;
  late CallController call;
  late Directory tempDir;

  /// Whether the call under test has calibrated yet: calibration is per
  /// call, not per turn, so only the first utterance feeds the room noise.
  var calibrated = false;

  setUp(() async {
    calibrated = false;
    tempDir = await Directory.systemTemp.createTemp('asuna_call_test');
    dio = Dio(BaseOptions(baseUrl: 'http://daemon'));
    adapter = DioAdapter(dio: dio);
    requests = _Requests();
    dio.interceptors.add(requests);
    db = AppDatabase.forTesting(NativeDatabase.memory());
    queue = SendQueue(
      api: ApiClient(dio: dio),
      outbox: db.outboxDao,
      clock: _Clock(),
    );
    chat = ChatController(
      queue: queue,
      history: _History(),
      notifier: _Notifier(),
      clock: _Clock(),
    );
    store = InMemoryTokenStore();
    await store.write('t1');
    auth = AuthController(
      api: ApiClient(dio: dio),
      store: store,
      localToken: _NoLocalToken(),
      isOnline: () => true,
      onChanged: (_) {},
    );
    await auth.bootstrap();
    recorder = _FakeRecorder();
    recorder.nextPath = '${tempDir.path}/utterance.m4a';
    await File(recorder.nextPath!).writeAsBytes(const [1, 2, 3]);
    avatar = _FakeAvatar();
    clips = _FakeClipPlayer();
    service = _FakeCallService();
    notifier = _Notifier();
    visible = true;
    call = CallController(
      api: ApiClient(dio: dio),
      auth: auth,
      chat: chat,
      recorder: recorder,
      avatar: avatar,
      fallbackPlayer: clips,
      backgroundService: service,
      notifier: notifier,
      isVisible: () => visible,
    );
  });

  tearDown(() async {
    call.dispose();
    service.dispose();
    chat.dispose();
    await queue.disposeQueue();
    await db.close();
    await recorder.close();
    await avatar.close();
    await tempDir.delete(recursive: true);
  });

  Future<void> pump() => pumpEventQueue();

  /// Pumps until [ready] holds. The upload path touches the real file system,
  /// so under a loaded test runner a fixed number of event-loop turns is not
  /// enough - a deadline keeps the wait deterministic without being slow.
  Future<void> waitFor(bool Function() ready, {String? reason}) async {
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (!ready()) {
      if (DateTime.now().isAfter(deadline)) {
        fail('timed out waiting for ${reason ?? 'condition'}');
      }
      await pump();
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
  }

  // --- driving the fake microphone ---------------------------------------

  /// Feeds [count] samples 50 ms apart; the detector's clock is the sample
  /// count, so this is exactly the sampler's cadence.
  Future<void> feed(double rms, int count) async {
    for (var i = 0; i < count; i++) {
      recorder.level(rms);
    }
    await pump();
  }

  /// 17 samples of room noise: calibration ends at t = 800 ms.
  Future<void> calibrate() => feed(0.004, 17);

  /// 400 ms of voice then 1.2 s of silence: one utterance is sent.
  Future<void> speakOneUtterance() async {
    if (!calibrated) {
      await calibrate();
      calibrated = true;
    }
    await feed(0.2, 8);
    await feed(0, 25);
  }

  void mockVoice([int status = 200, Map<String, dynamic>? body]) {
    adapter.onPost(
      '/api/voice',
      data: Matchers.any,
      (server) => server.reply(
        status,
        body ??
            {
              'transcript': 'hello there',
              'text': 'Hi! How can I help?',
              'clip': '/api/clip/12',
              'voice': '/api/voice/user.m4a',
              'tier': 1,
            },
      ),
    );
  }

  void mockText(Map<String, dynamic> body) {
    adapter.onPost(
      '/api/text',
      data: Matchers.any,
      (server) => server.reply(200, body),
    );
  }

  void mockQuestion(Map<String, dynamic> body) {
    adapter.onPost(
      '/api/question',
      data: Matchers.any,
      (server) => server.reply(200, body),
    );
  }

  void mockPermission(Map<String, dynamic> body) {
    adapter.onPost(
      '/api/permission',
      data: Matchers.any,
      (server) => server.reply(200, body),
    );
  }

  void mockInterrupt() {
    adapter.onPost(
      '/api/interrupt',
      data: Matchers.any,
      (server) => server.reply(200, {'ok': true}),
    );
  }

  Map<String, dynamic> replyBody({
    String text = 'Done.',
    String? clip,
  }) => {'text': text, 'clip': clip, 'tier': 1};

  // --- tier pinning --------------------------------------------------------

  test('start pins the tier it was opened from', () async {
    await call.start(tier: 2);
    expect(call.tier, 2);
    // Tier 2 without elevation parks the call on the elevation row.
    expect(call.state, CallState.pausedElevation);
  });

  test('start on an elevated Tier 2 call listens right away', () async {
    adapter.onPost(
      '/api/elevate',
      data: Matchers.any,
      (server) => server.reply(200, {'tier': 2, 'expires_in': 300}),
    );
    expect(await auth.elevate('tok'), isTrue);

    await call.start(tier: 2);
    expect(call.state, CallState.listening);
    expect(recorder.startCalls, 1);
  });

  test('a 403 pauses for elevation instead of switching tier', () async {
    adapter.onPost(
      '/api/elevate',
      data: Matchers.any,
      (server) => server.reply(200, {'tier': 2, 'expires_in': 300}),
    );
    await auth.elevate('tok');
    await call.start(tier: 2);

    mockVoice(403, {'error': 'elevation required'});
    await speakOneUtterance();
    await waitFor(
      () => call.state == CallState.pausedElevation,
      reason: 'the 403 to pause the call',
    );

    expect(call.tier, 2, reason: 'a 403 never switches tier');
    expect(call.prompt, isNull);
  });

  test('elevating from a paused call resumes listening on the same tier',
      () async {
    await call.start(tier: 2);
    expect(call.state, CallState.pausedElevation);

    adapter.onPost(
      '/api/elevate',
      data: Matchers.any,
      (server) => server.reply(200, {'tier': 2, 'expires_in': 300}),
    );
    expect(await call.elevate('tok'), isTrue);
    expect(call.state, CallState.listening);
    expect(call.tier, 2);
  });

  test('cancelling the elevation row ends the call', () async {
    await call.start(tier: 2);
    await call.cancelElevation();
    expect(call.state, CallState.ended);
  });

  // --- 401 ---------------------------------------------------------------

  test('a 401 ends the call and re-locks the session', () async {
    await call.start(tier: 1);
    mockVoice(401, {'error': 'unauthorized'});
    await speakOneUtterance();
    await waitFor(
      () => call.state == CallState.ended,
      reason: 'the 401 to end the call',
    );

    expect(clips.clips, contains('/api/clip/tag/bye'));
    expect(auth.state.token, isNull);
    expect(auth.state.gateVisible, isTrue);
  });

  test('an unreadable recording shows the error card instead of hanging',
      () async {
    await call.start(tier: 1);
    recorder.nextPath = '${tempDir.path}/missing.m4a';
    await speakOneUtterance();
    await waitFor(
      () => call.state == CallState.error,
      reason: 'the unreadable upload to fail',
    );

    expect(call.lastError, 'Could not read the recording.');
  });

  // --- hang-up -----------------------------------------------------------

  test('hanging up while a turn runs interrupts it', () async {
    mockInterrupt();
    final hold = _Hold();
    dio.interceptors.add(hold);
    await call.start(tier: 1);
    adapter.onPost(
      '/api/voice',
      data: Matchers.any,
      (server) => server.reply(200, {'text': 'late', 'tier': 1}),
    );
    await calibrate();
    await feed(0.2, 8);
    hold.gate = Completer<void>();
    await feed(0, 25);
    await waitFor(
      () => requests.paths.contains('/api/voice'),
      reason: 'the upload to start',
    );
    expect(call.state, CallState.thinking);

    await call.hangUp();
    expect(call.state, CallState.ended);
    await pump(); // the interrupt is fired, not awaited
    expect(requests.paths, contains('/api/interrupt'));
    expect(requests.last('/api/interrupt').data, {'tier': 1});

    hold.gate!.complete();
    await pump();
    expect(
      call.state,
      CallState.ended,
      reason: 'a late reply cannot resurrect a hung-up call',
    );
  });

  test('hanging up while listening sends no interrupt', () async {
    await call.start(tier: 1);
    await call.hangUp();

    expect(call.state, CallState.ended);
    expect(requests.paths, isNot(contains('/api/interrupt')));
    expect(recorder.cancelCalls, 1);
  });

  test('a call greets on start and says farewell on hang-up', () async {
    await call.start(tier: 1);
    expect(clips.clips, ['/api/clip/tag/greeting']);

    await call.hangUp();
    expect(clips.clips, ['/api/clip/tag/greeting', '/api/clip/tag/bye']);
  });

  test('a failing greeting or farewell is swallowed and the call lives on',
      () async {
    final failing = _FailingClipPlayer();
    final local = CallController(
      api: ApiClient(dio: dio),
      auth: auth,
      chat: chat,
      recorder: recorder,
      avatar: avatar,
      fallbackPlayer: failing,
    );
    addTearDown(local.dispose);

    await local.start(tier: 1);
    expect(local.state, CallState.listening, reason: 'the greeting failed');

    await local.hangUp();
    expect(local.state, CallState.ended, reason: 'the farewell failed too');
    expect(failing.clips, ['/api/clip/tag/greeting', '/api/clip/tag/bye']);
  });

  test('hanging up while speaking sends no interrupt', () async {
    await call.start(tier: 1);
    mockVoice();
    await speakOneUtterance();
    await waitFor(() => call.state == CallState.speaking);
    expect(call.state, CallState.speaking);

    await call.hangUp();
    expect(call.state, CallState.ended);
    expect(requests.paths, isNot(contains('/api/interrupt')));
    expect(avatar.commands, contains('stop'));
  });

  // --- prompts -----------------------------------------------------------

  test('a permission prompt is tap-only', () async {
    await call.start(tier: 1);
    mockVoice(200, {
      'transcript': 'delete it',
      'permission_required': true,
      'request_id': 'per_1',
      'permission': 'bash',
      'patterns': ['rm'],
      'directories': <String>[],
      'tier': 1,
    });
    await speakOneUtterance();
    await waitFor(() => call.prompt != null, reason: 'the permission card');

    expect(call.state, CallState.thinking);
    final prompt = call.prompt;
    expect(prompt, isA<CallPermissionPrompt>());
    expect((prompt! as CallPermissionPrompt).requestId, 'per_1');
    final startsAfterPrompt = recorder.startCalls;
    await feed(0.2, 8);
    expect(
      recorder.startCalls,
      startsAfterPrompt,
      reason: 'voice can never answer a permission prompt',
    );

    mockPermission(replyBody(text: 'Deleted.', clip: null));
    await call.answerPermission('once');
    expect(requests.last('/api/permission').data, {
      'tier': 1,
      'request_id': 'per_1',
      'reply': 'once',
    });
    expect(call.prompt, isNull);
  });

  test('a question routes its answers to /api/question', () async {
    await call.start(tier: 1);
    mockVoice(200, {
      'transcript': 'ask me',
      'question_required': true,
      'request_id': 'que_1',
      'questions': [
        {
          'key': 'k',
          'question': 'Which?',
          'description': '',
          'multiple': false,
          'custom': false,
          'options': [
            {'label': 'A', 'description': ''},
            {'label': 'B', 'description': ''},
          ],
        },
      ],
      'tier': 1,
    });
    await speakOneUtterance();
    await waitFor(() => call.prompt != null, reason: 'the question card');
    expect(call.prompt, isA<CallQuestionPrompt>());

    mockQuestion(replyBody(text: 'You picked A.', clip: null));
    await call.answerQuestion([
      ['A'],
    ]);
    expect(requests.last('/api/question').data, {
      'tier': 1,
      'request_id': 'que_1',
      'answers': [
        ['A'],
      ],
    });
    expect(call.lastReply, 'You picked A.');
  });

  test('confirm re-posts the action to /api/text with confirm', () async {
    await call.start(tier: 1);
    mockVoice(200, {
      'transcript': 'remove the file',
      'confirm_required': true,
      'text': 'About to delete. Confirm?',
      'action': 'rm /tmp/x',
      'tier': 1,
    });
    await speakOneUtterance();
    await waitFor(() => call.prompt != null, reason: 'the confirm card');
    expect(call.prompt, isA<CallConfirmPrompt>());

    mockText(replyBody(text: 'Removed.', clip: null));
    await call.confirm(true);
    expect(requests.last('/api/text').data, {
      'message': 'rm /tmp/x',
      'tier': 1,
      'confirm': true,
    });
  });

  test('rejecting a confirm returns to listening without a request', () async {
    await call.start(tier: 1);
    mockVoice(200, {
      'transcript': 'remove the file',
      'confirm_required': true,
      'text': 'About to delete. Confirm?',
      'action': 'rm /tmp/x',
      'tier': 1,
    });
    await speakOneUtterance();
    await waitFor(() => call.prompt != null, reason: 'the confirm card');
    final before = requests.calls.length;

    await call.confirm(false);
    expect(call.prompt, isNull);
    expect(call.state, CallState.listening);
    expect(requests.calls.length, before);
  });

  // --- chat and playback ---------------------------------------------------

  /// Every call transcript line across the tier-1 chat, in order.
  List<CallLine> callLines() => chat.state
      .messagesFor(1)
      .where((message) => message.call != null)
      .expand((message) => message.call!.lines)
      .toList();

  test('several turns land in one call entry with no voice bubbles', () async {
    await call.start(tier: 1);
    // http_mock_adapter builds its reply when the route is registered, so the
    // second turn gets its own registration (reset drops the first route).
    adapter.onPost(
      '/api/voice',
      data: Matchers.any,
      (server) => server.reply(200, {
        'transcript': 'hello there',
        'text': 'Hi! How can I help?',
        'clip': null,
        'voice': '/api/voice/user.m4a',
        'tier': 1,
      }),
    );

    await speakOneUtterance();
    await waitFor(
      () => callLines().length == 2,
      reason: 'the first transcript pair',
    );
    await waitFor(() => call.state == CallState.listening);
    await pump(); // let the re-arm's recorder.start() settle

    adapter.reset();
    adapter.onPost(
      '/api/voice',
      data: Matchers.any,
      (server) => server.reply(200, {
        'transcript': 'thanks',
        'text': 'Anytime.',
        'clip': null,
        'voice': '/api/voice/user2.m4a',
        'tier': 1,
      }),
    );
    await feed(0.2, 8);
    await feed(0, 25);
    await waitFor(
      () => callLines().length == 4,
      reason: 'the second transcript pair',
    );
    await call.hangUp();

    final messages = chat.state.messagesFor(1);
    expect(messages, hasLength(1), reason: 'one entry for the whole call');
    final entry = messages.single.call!;
    expect(entry.endedAt, isNotNull, reason: 'finalized on hang-up');
    expect(entry.lines.map((line) => line.rendered), [
      'You: hello there',
      'Asuna: Hi! How can I help?',
      'You: thanks',
      'Asuna: Anytime.',
    ]);
    expect(
      messages.where((message) => message.voiceUrl != null),
      isEmpty,
      reason: 'no per-turn voice bubble',
    );
    expect(chat.state.messagesFor(2), isEmpty);

    // Every upload of the call carried the same call id.
    final ids = <String>{};
    for (final request in requests.calls.where(
      (request) => request.path == '/api/voice',
    )) {
      final form = request.data as FormData;
      ids.add(form.fields.singleWhere((field) => field.key == 'call_id').value);
    }
    expect(ids, hasLength(1));
    expect(ids.single, matches(RegExp(r'^[A-Za-z0-9-]{4,64}$')));
  });

  test('a blank response re-arms without a chat line or speech', () async {
    await call.start(tier: 1);
    adapter.onPost(
      '/api/voice',
      data: Matchers.any,
      (server) => server.reply(200, {
        'transcript': '',
        'text': null,
        'clip': null,
        'voice': null,
        'tier': 1,
        'blank': true,
      }),
    );

    // Unfocused on purpose: not even then is a blank turn worth alerting.
    visible = false;
    await speakOneUtterance();
    await waitFor(
      () => call.state == CallState.listening,
      reason: 'the blank response to re-arm the mic',
    );
    await pump();

    expect(callLines(), isEmpty, reason: 'nothing lands in the chat');
    expect(notifier.replies, isEmpty, reason: 'nothing to notify');
    expect(
      avatar.commands.where((command) => command.startsWith('play:')),
      isEmpty,
      reason: 'nothing is spoken',
    );
    expect(clips.clips, ['/api/clip/tag/greeting']);

    // The empty entry does not outlive the call.
    await call.hangUp();
    expect(chat.state.messagesFor(1), isEmpty);
  });

  // --- notifications -------------------------------------------------------

  test('a call reply notifies once while the app is in the background',
      () async {
    await call.start(tier: 1);
    mockVoice();

    visible = false;
    await speakOneUtterance();
    await waitFor(() => call.lastReply != null, reason: 'the reply');

    expect(notifier.replies, ['Hi! How can I help?']);
  });

  test('a call reply stays silent while the app is in front', () async {
    await call.start(tier: 1);
    mockVoice();

    await speakOneUtterance();
    await waitFor(() => call.lastReply != null, reason: 'the reply');

    expect(notifier.replies, isEmpty);
  });

  test('a call prompt notifies with an action hint in the background',
      () async {
    await call.start(tier: 1);
    mockVoice(200, {
      'transcript': 'ask me',
      'question_required': true,
      'request_id': 'que_1',
      'questions': [
        {
          'key': 'k',
          'question': 'Which?',
          'description': '',
          'multiple': false,
          'custom': false,
          'options': <Object>[],
        },
      ],
      'tier': 1,
    });

    visible = false;
    await speakOneUtterance();
    await waitFor(() => call.prompt != null, reason: 'the question card');

    expect(notifier.prompts, ['Which? · Open Asuna to answer']);
  });

  test('an interrupted reply keeps its partial text and is marked', () async {
    await call.start(tier: 1);
    adapter.onPost(
      '/api/voice',
      data: Matchers.any,
      (server) => server.reply(200, {
        'transcript': 'tell me a story',
        'text': 'Once upon a',
        'tier': 1,
        'interrupted': true,
      }),
    );

    await speakOneUtterance();
    await waitFor(
      () => callLines().length == 2,
      reason: 'the interrupted turn to land',
    );

    final line = callLines().last;
    expect(line.role, MessageRole.assistant);
    expect(line.text, 'Once upon a');
    expect(line.interrupted, isTrue);
    expect(line.rendered, 'Asuna: Once upon a [interrupted]');
  });

  test('a call with no lines is removed from the chat on hang-up', () async {
    await call.start(tier: 1);
    expect(chat.state.messagesFor(1), hasLength(1), reason: 'entry at start');

    await call.hangUp();

    expect(chat.state.messagesFor(1), isEmpty);
  });

  test('calibration happens once per call, not per turn', () async {
    await call.start(tier: 1);
    mockVoice(200, {
      'transcript': 'one',
      'text': 'first',
      'clip': null,
      'tier': 1,
    });
    await speakOneUtterance(); // the only calibration of this call
    await waitFor(
      () => requests.paths.where((path) => path == '/api/voice').length == 1,
      reason: 'the first upload',
    );
    await waitFor(() => call.state == CallState.listening);
    await pump(); // let the re-arm's recorder.start() settle

    // The second turn begins with speech and no calibration noise: a
    // per-turn detector would spend 800 ms "calibrating" on the user's voice.
    await feed(0.2, 8);
    await feed(0, 25);
    await waitFor(
      () => requests.paths.where((path) => path == '/api/voice').length == 2,
      reason: 'the second upload',
    );
  });

  test('the avatar plays the reply clip once and its end re-arms the mic',
      () async {
    await call.start(tier: 1);
    avatar.emit({'type': 'ready'});
    await pump();
    expect(avatar.commands, contains('token:t1'));

    mockVoice();
    await speakOneUtterance();
    await waitFor(() => call.state == CallState.speaking);
    final plays = avatar.commands.where((c) => c.startsWith('play:')).toList();
    expect(plays, hasLength(1), reason: 'the clip is played once');
    expect(plays.single, startsWith('play:/api/clip/12:'));
    final id = plays.single.split(':').last;
    final startsBefore = recorder.startCalls;

    avatar.emit({'type': 'playback-ended', 'id': id});
    await pump();
    expect(call.state, CallState.listening);
    expect(recorder.startCalls, startsBefore + 1);
    expect(
      requests.paths,
      isNot(contains('/api/speak-local')),
      reason: 'there is no synthesized speech path any more',
    );
  });

  test('a reply without a clip re-arms immediately', () async {
    await call.start(tier: 1);
    avatar.emit({'type': 'ready'});
    await pump();
    mockVoice(200, {
      'transcript': 'hello there',
      'text': 'Hi!',
      'clip': null,
      'tier': 1,
    });

    await speakOneUtterance();
    await waitFor(() => call.state == CallState.listening);
    expect(
      avatar.commands.where((c) => c.startsWith('play:')),
      isEmpty,
      reason: 'nothing to play',
    );
    expect(clips.clips, ['/api/clip/tag/greeting']);
  });

  test('a failed avatar falls back to the app clip player and keeps the '
      'call alive', () async {
    await call.start(tier: 1);
    avatar.emit({'type': 'page-error', 'error': 'no webview'});
    await pump();

    mockVoice();
    await speakOneUtterance();
    await waitFor(() => call.state == CallState.speaking);
    expect(clips.clips, ['/api/clip/tag/greeting', '/api/clip/12']);

    clips.finish();
    await pump();
    expect(call.state, CallState.listening);
  });

  test('a failed fallback clip still re-arms the mic', () async {
    final failing = _FailingClipPlayer();
    final local = CallController(
      api: ApiClient(dio: dio),
      auth: auth,
      chat: chat,
      recorder: recorder,
      avatar: avatar,
      fallbackPlayer: failing,
    );
    addTearDown(local.dispose);
    await local.start(tier: 1);
    avatar.emit({'type': 'page-error', 'error': 'no webview'});
    await pump();
    mockVoice();

    await speakOneUtterance();
    await waitFor(() => local.state == CallState.listening);
    expect(failing.clips, ['/api/clip/tag/greeting', '/api/clip/12']);
  });

  test('tapping the avatar stops the reply and listens again', () async {
    await call.start(tier: 1);
    mockVoice();
    await speakOneUtterance();
    await waitFor(() => call.state == CallState.speaking);

    await call.tap();
    expect(call.state, CallState.listening);
    expect(avatar.commands, contains('stop'));
    expect(clips.stops, 1, reason: 'the fallback player is stopped too');
  });

  // --- microphone permission ---------------------------------------------

  test('a denied microphone shows the message and retry recovers', () async {
    recorder.denyPermission = true;
    await call.start(tier: 1);

    expect(call.state, CallState.error);
    expect(call.lastError, 'Microphone permission denied');

    recorder.denyPermission = false;
    await call.retry();
    expect(call.state, CallState.listening);
    expect(recorder.startCalls, 2);
  });

  // --- mute ----------------------------------------------------------------

  test('mute stops capture and unmute arms it again', () async {
    await call.start(tier: 1);
    expect(recorder.startCalls, 1);

    await call.toggleMute();
    expect(call.muted, isTrue);
    expect(recorder.cancelCalls, 1);

    await call.toggleMute();
    expect(call.muted, isFalse);
    expect(recorder.startCalls, 2);
  });

  // --- lifecycle -----------------------------------------------------------

  test('a foreground service keeps the call listening in the background',
      () async {
    await call.start(tier: 1);
    expect(service.starts, 1);
    expect(service.running, isTrue);
    expect(recorder.startCalls, 1);

    call.onLifecycleState(AppLifecycleState.paused);
    await pump();
    expect(call.state, CallState.listening);
    expect(call.endReason, isNull);
    expect(recorder.cancelCalls, 0,
        reason: 'the service keeps the microphone alive');

    call.onLifecycleState(AppLifecycleState.resumed);
    await pump();
    expect(recorder.startCalls, 1, reason: 'nothing had to be restarted');
  });

  test('paused pauses listening and keeps the call; foreground resumes',
      () async {
    service.available = false; // no foreground service on this platform
    await call.start(tier: 1);
    expect(service.starts, 1);
    expect(recorder.startCalls, 1);

    // Android fires `inactive` for transient events; the call must survive.
    call.onLifecycleState(AppLifecycleState.inactive);
    await pump();
    expect(call.state, CallState.listening);
    expect(recorder.cancelCalls, 0);

    // A real backgrounding releases the mic but keeps the call.
    call.onLifecycleState(AppLifecycleState.paused);
    await pump();
    expect(call.state, CallState.listening);
    expect(call.endReason, isNull);
    expect(recorder.cancelCalls, 1);

    call.onLifecycleState(AppLifecycleState.resumed);
    await pump();
    expect(recorder.startCalls, 2, reason: 'foreground resumes listening');
  });

  test('removing the task does not end the call while the service runs',
      () async {
    await call.start(tier: 1);
    expect(service.running, isTrue);
    expect(recorder.startCalls, 1);

    // Android sends paused then detached as the task is swiped away; the
    // foreground service is what keeps the call alive across it.
    call.onLifecycleState(AppLifecycleState.paused);
    call.onLifecycleState(AppLifecycleState.detached);
    await pump();

    expect(call.state, CallState.listening);
    expect(call.endReason, isNull);
    expect(recorder.cancelCalls, 0,
        reason: 'the service keeps the microphone alive');
    expect(service.running, isTrue);
    expect(service.stops, 0);

    // The ongoing notification's Hang up still ends it cleanly.
    service.hangUp();
    await pump();
    expect(call.state, CallState.ended);
    expect(service.stops, 1);
  });

  test('removing the task without a service keeps the call, releases the mic',
      () async {
    service.available = false;
    await call.start(tier: 1);
    expect(recorder.startCalls, 1);

    call.onLifecycleState(AppLifecycleState.detached);
    await pump();

    expect(call.state, CallState.listening);
    expect(call.endReason, isNull);
    expect(recorder.cancelCalls, 1,
        reason: 'nothing keeps the microphone alive');

    call.onLifecycleState(AppLifecycleState.resumed);
    await pump();
    expect(recorder.startCalls, 2, reason: 'foreground resumes listening');
  });

  test('a turn in flight finishes while backgrounded and is not interrupted',
      () async {
    final hold = _Hold();
    dio.interceptors.add(hold);
    await call.start(tier: 1);
    adapter.onPost(
      '/api/voice',
      data: Matchers.any,
      (server) => server.reply(200, {'text': 'late reply', 'clip': null, 'tier': 1}),
    );
    await calibrate();
    await feed(0.2, 8);
    hold.gate = Completer<void>();
    await feed(0, 25);
    await waitFor(
      () => call.state == CallState.thinking,
      reason: 'the upload to start',
    );

    call.onAppBackgrounded();
    await pump();
    expect(call.state, CallState.thinking, reason: 'not aborted');

    hold.gate!.complete();
    await waitFor(
      () => call.state == CallState.listening,
      reason: 'the turn to finish and re-arm',
    );
    expect(call.lastReply, 'late reply');
    expect(call.endReason, isNull);
    expect(requests.paths, isNot(contains('/api/interrupt')));
  });

  test('hanging up stops the foreground service', () async {
    await call.start(tier: 1);
    await call.hangUp();
    await pump();
    expect(service.stops, 1);
    expect(service.running, isFalse);
  });

  test('a 401 stops the foreground service', () async {
    await call.start(tier: 1);
    mockVoice(401, {'error': 'unauthorized'});
    await speakOneUtterance();
    await waitFor(() => call.state == CallState.ended);
    await pump();
    expect(service.stops, 1);
  });

  test("the notification's hang-up action ends the call", () async {
    await call.start(tier: 1);

    service.hangUp(); // the ongoing notification's Hang up button
    await pump();

    expect(call.state, CallState.ended);
    expect(service.stops, 1);
  });

  test('disposing a call stops the foreground service', () async {
    await call.start(tier: 1);
    call.dispose();
    await pump();
    expect(service.stops, 1);
  });

  test('the mic permission dialog does not end the call', () async {
    final gate = Completer<void>();
    recorder.startGate = gate;
    final starting = call.start(tier: 1);
    await pump();
    expect(call.state, CallState.listening);

    // The system permission dialog pauses the activity; that is not the
    // user leaving the call.
    call.onAppBackgrounded();
    await pump();
    expect(call.state, isNot(CallState.ended));

    gate.complete();
    await starting;
    expect(call.state, CallState.listening);
  });

  test('an audio interruption ends the call once our clip is over', () async {
    await call.start(tier: 1);
    clips.finish(); // the greeting has ended: nothing of ours is playing
    await pump();

    call.onAudioInterruption();
    await pump();
    expect(call.state, CallState.ended);
    expect(call.endReason, 'audio focus lost or interrupted');
  });

  test('an interruption while our own clip plays does not end the call',
      () async {
    await call.start(tier: 1);
    // The greeting is still playing (the fake holds its future open).
    expect(clips.clips, ['/api/clip/tag/greeting']);

    call.onAudioInterruption();
    await pump();
    expect(call.state, isNot(CallState.ended));
    expect(call.endReason, isNull);

    // Once it is over, the next interruption is real and does end the call.
    clips.finish();
    await pump();
    call.onAudioInterruption();
    await pump();
    expect(call.state, CallState.ended);
  });

  test('an interruption while the reply clip plays does not end the call',
      () async {
    await call.start(tier: 1);
    clips.finish(); // greeting
    await pump();
    mockVoice();
    await speakOneUtterance();
    await waitFor(() => call.state == CallState.speaking);

    call.onAudioInterruption();
    await pump();
    expect(call.state, CallState.speaking);
    expect(call.endReason, isNull);
  });

  test('the call recorder never requests audio focus itself', () async {
    await call.start(tier: 1);
    // The call's audio session owns focus; a second request from the
    // recorder would interrupt it from inside the app.
    expect(recorder.focusRequests, [false]);
  });

  test('disposing an active call releases the mic and the speaker', () async {
    await call.start(tier: 1);
    expect(recorder.startCalls, 1);

    call.dispose(); // leaving the route with the back button
    await pump();

    expect(recorder.cancelCalls, 1);
    expect(clips.stops, 1);
    expect(clips.clips, ['/api/clip/tag/greeting', '/api/clip/tag/bye']);
  });

  test('disposing mid-start still releases the microphone', () async {
    final gate = Completer<void>();
    recorder.startGate = gate;
    final starting = call.start(tier: 1);
    await pump();

    // Leaving the call while the permission dialog is still up: capture may
    // complete after the dispose, so it has to be cancelled then.
    call.dispose();
    gate.complete();
    await starting;
    await pump();

    expect(recorder.cancelCalls, 1);
  });

  test('the Emotes menu follows the avatar and forces the gesture', () async {
    await call.start(tier: 1);
    clips.finish(); // greeting
    await pump();
    avatar.emit({'type': 'ready', 'emotes': ['wave', 'nod', 7]});
    await pump();
    expect(call.emotes, ['wave', 'nod'], reason: 'the page\'s own list, strings only');

    call.playEmote('wave');
    await pump();
    expect(avatar.commands, contains('emote:wave'));
  });

  test('a forced reaction plays through the clip player; a bad tag never does',
      () async {
    await call.start(tier: 1);
    clips.finish(); // greeting
    await pump();
    clips.clips.clear();

    call.playReaction('greeting');
    await pump();
    expect(clips.clips, ['/api/clip/tag/greeting']);

    // The tag reaches a URL: anything but lowercase letters is refused.
    for (final bad in ['../secret', 'A B', 'x', '', 'tag/../up']) {
      call.playReaction(bad);
    }
    await pump();
    expect(clips.clips, ['/api/clip/tag/greeting']);
  });

  test('disposing while a turn runs interrupts the daemon', () async {
    mockInterrupt();
    final hold = _Hold();
    dio.interceptors.add(hold);
    await call.start(tier: 1);
    adapter.onPost(
      '/api/voice',
      data: Matchers.any,
      (server) => server.reply(200, {'text': 'late', 'tier': 1}),
    );
    await calibrate();
    await feed(0.2, 8);
    hold.gate = Completer<void>();
    await feed(0, 25);
    await waitFor(() => requests.paths.contains('/api/voice'));

    call.dispose();
    await pump();

    expect(requests.paths, contains('/api/interrupt'));
    hold.gate!.complete();
    await pump();
  });
}
