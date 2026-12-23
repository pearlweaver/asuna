import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http_mock_adapter/http_mock_adapter.dart';
import 'package:asuna/core/api/api_client.dart';
import 'package:asuna/core/audio/clip_player.dart';
import 'package:asuna/core/auth/auth_controller.dart';
import 'package:asuna/core/auth/local_token_source.dart';
import 'package:asuna/core/auth/token_store.dart';
import 'package:asuna/core/settings/settings_repository.dart';
import 'package:asuna/core/voice/voice_recorder.dart';
import 'package:asuna/data/db/app_database.dart';
import 'package:asuna/data/models/turn_outcome.dart';
import 'package:asuna/data/queue/send_item.dart';
import 'package:asuna/data/queue/send_queue.dart';
import 'package:asuna/features/chat/chat_controller.dart';
import 'package:asuna/features/chat/chat_message.dart';
import 'package:asuna/features/chat/chat_screen.dart';
import 'package:asuna/features/chat/widgets/composer.dart';
import 'package:asuna/features/chat/widgets/message_panel.dart';
import 'package:asuna/features/chat/widgets/prompt_window.dart';
import 'package:asuna/ui/layout/shell_controller.dart';
import 'package:asuna/ui/theme/sao_theme.dart';
import 'package:asuna/ui/widgets/panel.dart';

/// No device-local token: the gate is the only way in, as on Android.
class _NoLocalToken implements LocalTokenSource {
  @override
  Future<String?> read() async => null;
}

/// Stands in for [ChatController] in widget tests: it publishes a
/// hand-built [ChatState] and records every call the screen makes.
///
/// It implements the controller instead of extending it because the real
/// constructor needs a whole [SendQueue], and the queue is covered by its
/// own tests - this test is only about the screen.
class _FakeChatController extends ChangeNotifier implements ChatController {
  ChatState _state = const ChatState();

  @override
  ChatState get state => _state;

  void emit(ChatState next) {
    _state = next;
    notifyListeners();
  }

  final List<
    ({String text, int tier, List<String> images, List<TextAttachment> files})
  >
  sent = [];
  final List<({String path, int tier})> voices = [];
  final List<List<List<String>>> questionAnswers = [];
  final List<String> permissionAnswers = [];
  final List<bool> confirms = [];
  final List<String> retried = [];
  final List<String> dismissed = [];
  final List<int> interrupted = [];

  @override
  Future<void> loadToday() async {}

  @override
  Future<void> sendText(
    String text, {
    int tier = 1,
    List<String> imageDataUrls = const [],
    List<TextAttachment> textFiles = const [],
  }) async {
    sent.add((text: text, tier: tier, images: imageDataUrls, files: textFiles));
  }

  @override
  Future<void> sendVoice(String filePath, {int tier = 1}) async {
    voices.add((path: filePath, tier: tier));
  }

  @override
  Future<void> interrupt(int tier) async {
    interrupted.add(tier);
  }

  @override
  Future<void> answerQuestion(List<List<String>> answers) async {
    questionAnswers.add(answers);
  }

  @override
  Future<void> answerPermission(String reply) async {
    permissionAnswers.add(reply);
  }

  @override
  Future<void> confirm(bool yes) async {
    confirms.add(yes);
  }

  @override
  Future<void> retry(String itemId) async {
    retried.add(itemId);
  }

  @override
  Future<void> dismiss(String itemId) async {
    dismissed.add(itemId);
    emit(
      ChatState(
        byTier: {
          for (final entry in _state.byTier.entries)
            entry.key: [
              for (final message in entry.value)
                if (message.id != itemId) message,
            ],
        },
        prompt: _state.prompt,
        lastError: _state.lastError,
      ),
    );
  }

  @override
  String startCallEntry({required int tier, required String callId}) =>
      'call-$callId';

  @override
  void appendCallLine(
    String entryId, {
    required MessageRole role,
    required String text,
    bool interrupted = false,
  }) {}

  @override
  void finishCallEntry(String entryId) {}
}

class _FakeRecorder implements VoiceRecorder {
  _FakeRecorder({this.supported = true});

  final bool supported;
  Object? startError;
  int starts = 0;
  int stops = 0;
  String? clipPath = '/tmp/voice.m4a';

  @override
  bool get isSupported => supported;

  @override
  Future<void> start({bool requestAudioFocus = true}) async {
    starts++;
    final error = startError;
    if (error != null) throw error;
  }

  @override
  Future<String?> stop() async {
    stops++;
    return clipPath;
  }

  @override
  Future<void> cancel() async {}

  @override
  Stream<double> amplitudes({
    Duration interval = const Duration(milliseconds: 50),
  }) => const Stream<double>.empty();
}

class _FakeClipPlayer implements ClipPlayer {
  final List<String> clips = [];
  int stops = 0;
  Completer<void>? _playing;

  @override
  Future<void> playClip(String clipPath) {
    clips.add(clipPath);
    // Never completes on its own, so the stop ring stays visible until
    // [stop] is called - like real playback waiting for the end of the clip.
    return (_playing ??= Completer<void>()).future;
  }

  @override
  Future<void> stop() async {
    stops++;
    _playing?.complete();
    _playing = null;
  }
}

ChatMessage _message(
  String id,
  String text, {
  MessageRole role = MessageRole.user,
  int tier = 1,
  MessageStatus status = MessageStatus.sent,
  String? clipUrl,
}) => ChatMessage(
  id: id,
  role: role,
  text: text,
  tier: tier,
  at: DateTime(2026, 12, 21, 10),
  status: status,
  clipUrl: clipUrl,
);

void main() {
  late DioAdapter adapter;
  late AuthController auth;
  late InMemoryTokenStore store;
  late AppDatabase db;
  late SettingsRepository settings;
  late _FakeChatController chat;
  late _FakeRecorder recorder;
  late _FakeClipPlayer clips;

  setUp(() async {
    final dio = Dio(BaseOptions(baseUrl: 'http://x'));
    adapter = DioAdapter(dio: dio);
    store = InMemoryTokenStore();
    auth = AuthController(
      api: ApiClient(dio: adapter.dio),
      store: store,
      localToken: _NoLocalToken(),
      isOnline: () => true,
      onChanged: (_) {},
    );
    db = AppDatabase.forTesting(NativeDatabase.memory());
    settings = SettingsRepository(kv: db.kvDao);
    await settings.load();
    chat = _FakeChatController();
    recorder = _FakeRecorder();
    clips = _FakeClipPlayer();
  });

  tearDown(() => db.close());

  Future<void> pumpChat(WidgetTester tester) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          chatControllerProvider.overrideWithValue(chat),
          authControllerProvider.overrideWithValue(auth),
          settingsRepositoryProvider.overrideWithValue(settings),
          voiceRecorderProvider.overrideWithValue(recorder),
          clipPlayerProvider.overrideWithValue(clips),
        ],
        child: MaterialApp(theme: Sao.dark, home: const ChatScreen()),
      ),
    );
    await tester.pump();
  }

  Future<void> pumpPrompt(
    WidgetTester tester,
    PromptState prompt, {
    ValueChanged<List<List<String>>>? onAnswerQuestion,
    ValueChanged<String>? onAnswerPermission,
    ValueChanged<bool>? onConfirm,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: Sao.dark,
        home: Scaffold(
          body: Center(
            child: SizedBox(
              width: 480,
              child: Material(
                type: MaterialType.transparency,
                child: PromptWindow(
                  prompt: prompt,
                  onAnswerQuestion: onAnswerQuestion ?? (_) {},
                  onAnswerPermission: onAnswerPermission ?? (_) {},
                  onConfirm: onConfirm ?? (_) {},
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  testWidgets('messages render as SAO panels', (tester) async {
    chat.emit(
      ChatState(
        byTier: {
          1: [
            _message('u1', 'hello'),
            _message('a1', 'hi there', role: MessageRole.assistant),
          ],
        },
      ),
    );
    await pumpChat(tester);

    expect(find.byType(MessagePanel), findsNWidgets(2));
    expect(find.byType(SaoPanel), findsNWidgets(2));
    expect(find.text('hello'), findsOneWidget);
    expect(find.text('hi there'), findsOneWidget);
    // The tier marker moved to the shell chrome: messages carry none.
    expect(find.byKey(const ValueKey('message-tier-u1')), findsNothing);
    expect(find.byKey(const ValueKey('tier-badge')), findsNothing);
  });

  testWidgets('the call button is Android-only and only when authed', (
    tester,
  ) async {
    // Reset in the body itself: the framework checks the debug variable
    // before tear-downs run.
    try {
      await pumpChat(tester);
      expect(find.byKey(const ValueKey('call-button')), findsNothing);

      // Authed on Android: the call entry point appears.
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      const authed = AuthState(token: 't1', source: AuthSource.session);
      ProviderScope.containerOf(tester.element(find.byType(ChatScreen)))
          .read(authStateProvider.notifier)
          .publish(authed);
      await tester.pump();
      expect(find.byKey(const ValueKey('call-button')), findsOneWidget);

      // Call mode is Android-only: the Linux build keeps no call entry point.
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      chat.emit(chat.state); // force a rebuild under the new platform
      await tester.pump();
      expect(find.byKey(const ValueKey('call-button')), findsNothing);
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('the tier control is grouped with the call button in the '
      'header', (tester) async {
    try {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      await pumpChat(tester);
      final container = ProviderScope.containerOf(
        tester.element(find.byType(ChatScreen)),
      );
      container
          .read(authStateProvider.notifier)
          .publish(const AuthState(token: 't1', source: AuthSource.session));
      await tester.pump();

      final tier = find.byKey(const ValueKey('tier-badge-toggle'));
      final call = find.byKey(const ValueKey('call-button'));
      expect(tier, findsOneWidget);
      expect(call, findsOneWidget);

      // Siblings in the header: the nearest Row ancestor of each control is
      // the same header row - neither is wrapped in a group of its own.
      final tierRow = tester.element(tier).findAncestorWidgetOfExactType<Row>();
      final callRow = tester.element(call).findAncestorWidgetOfExactType<Row>();
      expect(tierRow, isNotNull);
      expect(tierRow, same(callRow));

      // The marker shows the shared tier and a tap flips it.
      expect(find.text('T1'), findsOneWidget);
      await tester.tap(tier);
      await tester.pump();
      expect(container.read(selectedTierProvider), 2);
      expect(find.text('T2'), findsOneWidget);
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('typing and sending clears the composer and enqueues', (
    tester,
  ) async {
    await pumpChat(tester);

    await tester.enterText(
      find.byKey(const ValueKey('composer-input')),
      'hello',
    );
    await tester.pump(); // the action ring swaps mic → send on text
    await tester.tap(find.byKey(const ValueKey('composer-send')));
    await tester.pump();

    expect(chat.sent.single.text, 'hello');
    expect(chat.sent.single.tier, 1);
    final field = tester.widget<TextField>(
      find.byKey(const ValueKey('composer-input')),
    );
    expect(field.controller!.text, isEmpty);
  });

  testWidgets('the tier switcher scopes the transcript and the send tier', (
    tester,
  ) async {
    chat.emit(
      ChatState(
        byTier: {
          1: [_message('t1', 'tier one')],
          2: [_message('t2', 'tier two', tier: 2)],
        },
      ),
    );
    await pumpChat(tester);

    expect(find.text('tier one'), findsOneWidget);
    expect(find.text('tier two'), findsNothing);

    final container = ProviderScope.containerOf(
      tester.element(find.byType(ChatScreen)),
    );
    container.read(selectedTierProvider.notifier).select(2);
    await tester.pump();

    expect(find.text('tier two'), findsOneWidget);
    expect(find.text('tier one'), findsNothing);

    await tester.enterText(
      find.byKey(const ValueKey('composer-input')),
      'to tier two',
    );
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('composer-send')));
    await tester.pump();

    expect(chat.sent.single.tier, 2);
  });

  testWidgets('a sending turn swaps send for stop', (tester) async {
    chat.emit(
      ChatState(
        byTier: {
          1: [_message('p1', 'waiting', status: MessageStatus.sending)],
        },
      ),
    );
    await pumpChat(tester);

    expect(find.byKey(const ValueKey('composer-send')), findsNothing);
    await tester.tap(find.byKey(const ValueKey('composer-stop')));
    await tester.pump();

    expect(chat.interrupted, [1]);
    expect(clips.stops, 1);
  });

  testWidgets('a queued message leaves the action ring free', (tester) async {
    chat.emit(
      ChatState(
        byTier: {
          1: [_message('q1', 'queued', status: MessageStatus.pending)],
        },
      ),
    );
    await pumpChat(tester);

    // Nothing is running, the field is empty and the mic is supported: the
    // ring is the mic, never a stop that would lie about the queued item.
    expect(find.byKey(const ValueKey('composer-stop')), findsNothing);
    expect(find.byKey(const ValueKey('composer-mic')), findsOneWidget);
  });

  testWidgets('the header never shows an auth mode label', (tester) async {
    await pumpChat(tester);
    expect(find.text('STANDARD'), findsNothing);

    final container = ProviderScope.containerOf(
      tester.element(find.byType(ChatScreen)),
    );
    container
        .read(authStateProvider.notifier)
        .publish(const AuthState(elevated: true));
    await tester.pump();

    expect(find.text('FULL MODE'), findsNothing);
  });

  testWidgets('failed messages offer retry and dismiss; sent ones never do', (
    tester,
  ) async {
    chat.emit(
      ChatState(
        byTier: {
          1: [
            _message('ok', 'went through'),
            _message('bad', 'broken', status: MessageStatus.failed),
          ],
        },
      ),
    );
    await pumpChat(tester);

    Finder inChip(String id, String key) => find.descendant(
      of: find.byKey(ValueKey('outbox-$id')),
      matching: find.byKey(ValueKey(key)),
    );

    expect(inChip('ok', 'outbox-retry'), findsNothing);
    expect(inChip('bad', 'outbox-retry'), findsOneWidget);
    expect(inChip('bad', 'outbox-dismiss'), findsOneWidget);

    await tester.tap(inChip('bad', 'outbox-retry'));
    await tester.pump();
    expect(chat.retried, ['bad']);

    await tester.tap(inChip('bad', 'outbox-dismiss'));
    await tester.pump();
    expect(chat.dismissed, ['bad']);
    expect(find.text('broken'), findsNothing);
  });

  testWidgets('the mic ring appears only when recording is supported', (
    tester,
  ) async {
    recorder = _FakeRecorder(supported: false);
    await pumpChat(tester);
    expect(find.byKey(const ValueKey('composer-mic')), findsNothing);

    recorder = _FakeRecorder();
    await pumpChat(tester);
    expect(find.byKey(const ValueKey('composer-mic')), findsOneWidget);
  });

  testWidgets('a denied mic start surfaces in the composer error line', (
    tester,
  ) async {
    recorder.startError = Exception('permission denied by the plugin');
    await pumpChat(tester);

    await tester.tap(find.byKey(const ValueKey('composer-mic')));
    await tester.pump();

    expect(find.byKey(const ValueKey('composer-error')), findsOneWidget);
    expect(find.text('Microphone permission denied'), findsOneWidget);
  });

  testWidgets('recording sends the clip through the controller', (
    tester,
  ) async {
    await pumpChat(tester);

    await tester.tap(find.byKey(const ValueKey('composer-mic')));
    await tester.pump();
    expect(recorder.starts, 1);

    // The recorder bar replaces the composer while recording.
    await tester.tap(find.byKey(const ValueKey('recording-send')));
    await tester.pump();
    expect(recorder.stops, 1);
    expect(chat.voices.single.path, '/tmp/voice.m4a');
    expect(chat.voices.single.tier, 1);
  });

  testWidgets('cancelling a recording discards it', (tester) async {
    await pumpChat(tester);

    await tester.tap(find.byKey(const ValueKey('composer-mic')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('recording-cancel')));
    await tester.pump();

    expect(recorder.stops, 0);
    expect(chat.voices, isEmpty);
    expect(find.byKey(const ValueKey('composer-input')), findsOneWidget);
  });

  testWidgets('a reply with a clip plays it once and stops on demand', (
    tester,
  ) async {
    await pumpChat(tester);

    chat.emit(
      ChatState(
        byTier: {
          1: [
            _message(
              'a1',
              'reply',
              role: MessageRole.assistant,
              clipUrl: '/api/clip/12',
            ),
          ],
        },
      ),
    );
    await tester.pump();

    expect(clips.clips, ['/api/clip/12']);

    // A rebuild of the same transcript must not replay the clip.
    chat.emit(chat.state);
    await tester.pump();
    expect(clips.clips, ['/api/clip/12']);

    await tester.tap(find.byKey(const ValueKey('clip-stop')));
    await tester.pump();
    expect(clips.stops, 1);
  });

  testWidgets('autoplay off keeps a reply clip silent', (tester) async {
    await settings.save(settings.current.copyWith(ttsAutoplay: false));
    await pumpChat(tester);

    chat.emit(
      ChatState(
        byTier: {
          1: [
            _message(
              'a1',
              'reply',
              role: MessageRole.assistant,
              clipUrl: '/api/clip/12',
            ),
          ],
        },
      ),
    );
    await tester.pump();

    expect(clips.clips, isEmpty);
    expect(find.byKey(const ValueKey('clip-stop')), findsNothing);
  });

  testWidgets('a reply without a clip plays nothing', (tester) async {
    await pumpChat(tester);

    chat.emit(
      ChatState(
        byTier: {
          1: [_message('a1', 'reply', role: MessageRole.assistant)],
        },
      ),
    );
    await tester.pump();

    expect(clips.clips, isEmpty);
    expect(find.byKey(const ValueKey('clip-stop')), findsNothing);
  });

  testWidgets('a question prompt renders options and submits the answer', (
    tester,
  ) async {
    final answers = <List<List<String>>>[];
    await pumpPrompt(
      tester,
      const QuestionPrompt(
        itemId: 'i',
        requestId: 'r',
        tier: 1,
        questions: [
          QuestionField(
            key: 'k',
            question: 'Which one?',
            description: 'Pick an option',
            options: [
              QuestionOption(label: 'Alpha', description: 'first'),
              QuestionOption(label: 'Beta', description: 'second'),
            ],
            multiple: false,
            custom: false,
          ),
        ],
      ),
      onAnswerQuestion: answers.add,
    );

    expect(find.text('Which one?'), findsOneWidget);
    expect(find.text('Alpha'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('question-0-option-0')));
    await tester.pump();

    expect(answers.single, [
      ['Alpha'],
    ]);
  });

  testWidgets('SUBMIT is hidden when tapping an option is a complete answer', (
    tester,
  ) async {
    await pumpPrompt(
      tester,
      const QuestionPrompt(
        itemId: 'i',
        requestId: 'r',
        tier: 1,
        questions: [
          QuestionField(
            key: 'k',
            question: 'Which one?',
            description: '',
            options: [QuestionOption(label: 'Alpha', description: '')],
            multiple: false,
            custom: false,
          ),
        ],
      ),
      onAnswerQuestion: (_) {},
    );

    expect(find.byKey(const ValueKey('question-submit')), findsNothing);
  });

  testWidgets('a custom single-choice question waits for SUBMIT', (
    tester,
  ) async {
    final answers = <List<List<String>>>[];
    await pumpPrompt(
      tester,
      const QuestionPrompt(
        itemId: 'i',
        requestId: 'r',
        tier: 1,
        questions: [
          QuestionField(
            key: 'k',
            question: 'Which one?',
            description: '',
            options: [QuestionOption(label: 'Alpha', description: '')],
            multiple: false,
            custom: true,
          ),
        ],
      ),
      onAnswerQuestion: answers.add,
    );

    await tester.tap(find.byKey(const ValueKey('question-0-option-0')));
    await tester.pump();
    expect(answers, isEmpty, reason: 'custom text must stay possible');

    await tester.tap(find.byKey(const ValueKey('question-submit')));
    await tester.pump();
    expect(answers.single, [
      ['Alpha'],
    ]);
  });

  testWidgets('an empty SUBMIT sends nothing', (tester) async {
    final answers = <List<List<String>>>[];
    await pumpPrompt(
      tester,
      const QuestionPrompt(
        itemId: 'i',
        requestId: 'r',
        tier: 1,
        questions: [
          QuestionField(
            key: 'k',
            question: 'Pick many',
            description: '',
            options: [QuestionOption(label: 'Alpha', description: '')],
            multiple: true,
            custom: false,
          ),
        ],
      ),
      onAnswerQuestion: answers.add,
    );

    await tester.tap(find.byKey(const ValueKey('question-submit')));
    await tester.pump();
    expect(answers, isEmpty);
  });

  testWidgets('the option description is part of the tap target', (
    tester,
  ) async {
    final answers = <List<List<String>>>[];
    await pumpPrompt(
      tester,
      const QuestionPrompt(
        itemId: 'i',
        requestId: 'r',
        tier: 1,
        questions: [
          QuestionField(
            key: 'k',
            question: 'Pick one',
            description: '',
            options: [QuestionOption(label: 'Alpha', description: 'tap me')],
            multiple: true,
            custom: false,
          ),
        ],
      ),
      onAnswerQuestion: answers.add,
    );

    await tester.tap(find.text('tap me'));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('question-submit')));
    await tester.pump();
    expect(answers.single, [
      ['Alpha'],
    ]);
  });

  testWidgets('multiple questions collect every chosen option', (tester) async {
    final answers = <List<List<String>>>[];
    await pumpPrompt(
      tester,
      const QuestionPrompt(
        itemId: 'i',
        requestId: 'r',
        tier: 1,
        questions: [
          QuestionField(
            key: 'k',
            question: 'Pick many',
            description: '',
            options: [
              QuestionOption(label: 'Alpha', description: ''),
              QuestionOption(label: 'Beta', description: ''),
            ],
            multiple: true,
            custom: false,
          ),
        ],
      ),
      onAnswerQuestion: answers.add,
    );

    await tester.tap(find.byKey(const ValueKey('question-0-option-0')));
    await tester.tap(find.byKey(const ValueKey('question-0-option-1')));
    await tester.pump();
    expect(answers, isEmpty, reason: 'multiple waits for submit');

    await tester.tap(find.byKey(const ValueKey('question-submit')));
    await tester.pump();

    expect(answers.single, [
      ['Alpha', 'Beta'],
    ]);
  });

  testWidgets('a custom question includes the typed answer', (tester) async {
    final answers = <List<List<String>>>[];
    await pumpPrompt(
      tester,
      const QuestionPrompt(
        itemId: 'i',
        requestId: 'r',
        tier: 1,
        questions: [
          QuestionField(
            key: 'k',
            question: 'Anything else?',
            description: '',
            options: [],
            multiple: false,
            custom: true,
          ),
        ],
      ),
      onAnswerQuestion: answers.add,
    );

    await tester.enterText(
      find.byKey(const ValueKey('question-0-custom')),
      'my own answer',
    );
    await tester.tap(find.byKey(const ValueKey('question-submit')));
    await tester.pump();

    expect(answers.single, [
      ['my own answer'],
    ]);
  });

  testWidgets('a permission prompt shows details and answers', (tester) async {
    final replies = <String>[];
    await pumpPrompt(
      tester,
      const PermissionPrompt(
        itemId: 'i',
        requestId: 'r',
        permission: 'read',
        patterns: ['*.env'],
        command: 'cat .env',
        directories: ['/home/me'],
        tier: 1,
      ),
      onAnswerPermission: replies.add,
    );

    expect(find.text('read'), findsOneWidget);
    expect(find.text('cat .env'), findsOneWidget);
    expect(find.textContaining('/home/me'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('permission-always')));
    await tester.pump();
    expect(replies, ['always']);

    await tester.tap(find.byKey(const ValueKey('permission-once')));
    await tester.tap(find.byKey(const ValueKey('permission-reject')));
    await tester.pump();
    expect(replies, ['always', 'once', 'reject']);
  });

  testWidgets('a confirm prompt confirms and rejects', (tester) async {
    final confirms = <bool>[];
    await pumpPrompt(
      tester,
      const ConfirmPrompt(itemId: 'i', text: 'Run the thing?', tier: 1),
      onConfirm: confirms.add,
    );

    expect(find.text('Run the thing?'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('window-confirm')));
    await tester.pump();
    expect(confirms, [true]);

    await tester.tap(find.byKey(const ValueKey('window-cancel')));
    await tester.pump();
    expect(confirms, [true, false]);
  });

  test('attachments encode as data URLs', () {
    expect(
      imageDataUrl(mime: 'image/png', bytes: [1, 2, 3]),
      'data:image/png;base64,${base64Encode([1, 2, 3])}',
    );

    final attachment = textAttachment(
      filename: 'main.dart',
      content: 'void main() {}',
    );
    expect(attachment.filename, 'main.dart');
    expect(attachment.dataUrl, startsWith('data:text/plain;base64,'));
    final encoded = attachment.dataUrl.split(',').last;
    expect(utf8.decode(base64Decode(encoded)), 'void main() {}');
  });

  testWidgets('picked attachments ride along with the message', (tester) async {
    ComposerPayload? payload;
    await tester.pumpWidget(
      MaterialApp(
        theme: Sao.dark,
        home: Scaffold(
          body: Composer(
            onSend: (next) => payload = next,
            onStop: () {},
            busy: false,
            micSupported: false,
            pickAttachments: () async => [
              (
                filename: 'shot.png',
                mime: 'image/png',
                bytes: [1, 2, 3],
                isImage: true,
              ),
              (
                filename: 'notes.md',
                mime: 'text/plain',
                bytes: utf8.encode('# hi'),
                isImage: false,
              ),
            ],
          ),
        ),
      ),
    );

    // One attach button for everything.
    await tester.tap(find.byKey(const ValueKey('composer-attach')));
    await tester.pump();
    await tester.enterText(
      find.byKey(const ValueKey('composer-input')),
      'with files',
    );
    await tester.tap(find.byKey(const ValueKey('composer-send')));
    await tester.pump();

    expect(
      payload!.imageDataUrls.single,
      'data:image/png;base64,${base64Encode([1, 2, 3])}',
    );
    expect(payload!.textFiles.single.filename, 'notes.md');
    expect(payload!.text, 'with files');
  });

  testWidgets('a sent image chip opens from its data URL', (tester) async {
    // 1x1 transparent PNG - the smallest valid image for Image.memory.
    const png =
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8'
        'z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==';
    chat.emit(
      ChatState(
        byTier: {
          1: [
            ChatMessage(
              id: 'u-img',
              role: MessageRole.user,
              text: '',
              tier: 1,
              at: DateTime(2026, 12, 23, 10),
              status: MessageStatus.sent,
              imageUrl: 'data:image/png;base64,$png',
            ),
          ],
        },
      ),
    );
    await pumpChat(tester);

    await tester.tap(find.byKey(const ValueKey('message-image-u-img')));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('message-image-view')), findsOneWidget);
  });

  testWidgets('the action ring is mic when empty and send once there is text', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: Sao.dark,
        home: Scaffold(
          body: Composer(
            onSend: (_) {},
            onStop: () {},
            busy: false,
            micSupported: true,
            onMicTap: () {},
          ),
        ),
      ),
    );

    expect(find.byKey(const ValueKey('composer-mic')), findsOneWidget);
    expect(find.byKey(const ValueKey('composer-send')), findsNothing);

    await tester.enterText(find.byKey(const ValueKey('composer-input')), 'hi');
    await tester.pump();

    expect(find.byKey(const ValueKey('composer-send')), findsOneWidget);
    expect(find.byKey(const ValueKey('composer-mic')), findsNothing);
  });

  testWidgets('recording shows the recorder bar with cancel and send', (
    tester,
  ) async {
    var cancelled = 0, sent = 0;
    await tester.pumpWidget(
      MaterialApp(
        theme: Sao.dark,
        home: Scaffold(
          body: Composer(
            onSend: (_) {},
            onStop: () {},
            busy: false,
            micSupported: true,
            recording: true,
            onRecordingCancel: () => cancelled++,
            onRecordingSend: () => sent++,
          ),
        ),
      ),
    );

    expect(find.byKey(const ValueKey('composer-recording')), findsOneWidget);
    expect(find.textContaining('REC 00:00'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('recording-cancel')));
    await tester.tap(find.byKey(const ValueKey('recording-send')));
    expect(cancelled, 1);
    expect(sent, 1);
  });
}
