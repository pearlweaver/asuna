// The call screen is pure presentation over the CallController: every state
// has a line, prompts become cards, the elevation row appears when paused, and
// an ended call leaves the route. The controller is faked here - its own rules
// are covered by call_controller_test.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:asuna/data/models/turn_outcome.dart';
import 'package:asuna/features/call/avatar_webview.dart';
import 'package:asuna/features/call/call_controller.dart';
import 'package:asuna/features/call/call_screen.dart';
import 'package:asuna/ui/theme/sao_theme.dart';

/// Stands in for [CallController] in widget tests: it publishes a hand-built
/// snapshot and records every command the screen sends.
class _FakeCall extends ChangeNotifier implements CallController {
  CallState _state = CallState.listening;
  int _tier = 1;
  CallPrompt? _prompt;
  String? _lastTranscript;
  String? _lastReply;
  String? _lastError;
  bool _muted = false;

  final List<String> taps = [];
  final List<String> hangs = [];
  final List<String> retries = [];
  final List<String> mutes = [];
  final List<String> activated = [];
  final List<String> cancelledElevation = [];
  final List<List<List<String>>> questionAnswers = [];
  final List<String> permissionAnswers = [];
  final List<bool> confirms = [];

  void emit({
    CallState? state,
    int? tier,
    CallPrompt? prompt,
    bool clearPrompt = false,
    String? transcript,
    String? reply,
    String? error,
    bool? muted,
  }) {
    if (state != null) _state = state;
    if (tier != null) _tier = tier;
    if (clearPrompt) {
      _prompt = null;
    } else if (prompt != null) {
      _prompt = prompt;
    }
    if (transcript != null) _lastTranscript = transcript;
    if (reply != null) _lastReply = reply;
    if (error != null) _lastError = error;
    if (muted != null) _muted = muted;
    notifyListeners();
  }

  @override
  CallState get state => _state;

  @override
  int get tier => _tier;

  @override
  CallPrompt? get prompt => _prompt;

  @override
  String? get lastTranscript => _lastTranscript;

  @override
  String? get lastReply => _lastReply;

  @override
  String? get lastError => _lastError;

  @override
  bool get muted => _muted;

  @override
  bool get avatarReady => false;

  @override
  bool get avatarFailed => true;

  @override
  Future<void> start({required int tier}) async {}

  @override
  Future<bool> elevate(String token) async {
    activated.add(token);
    return true;
  }

  @override
  Future<void> cancelElevation() async {
    cancelledElevation.add('cancel');
  }

  @override
  Future<void> retry() async {
    retries.add('retry');
  }

  @override
  Future<void> toggleMute() async {
    mutes.add('mute');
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
  Future<void> tap() async {
    taps.add('tap');
  }

  @override
  Future<void> hangUp() async {
    hangs.add('hangup');
  }

  @override
  void onAppBackgrounded() => hangs.add('background');

  @override
  void onAudioInterruption() => hangs.add('interruption');

  @override
  void handleAvatarMessage(Map<String, dynamic> message) {}
}

Widget _screen(_FakeCall call) => ProviderScope(
  child: MaterialApp(
    theme: Sao.dark,
    home: CallScreen(
      controller: call,
      avatar: const UnsupportedCallAvatar(),
    ),
  ),
);

void main() {
  late _FakeCall call;

  setUp(() {
    call = _FakeCall();
  });

  tearDown(() {
    call.dispose();
  });

  testWidgets('every state has a line', (tester) async {
    await tester.pumpWidget(_screen(call));
    const labels = {
      CallState.listening: 'LISTENING',
      CallState.thinking: 'THINKING',
      CallState.speaking: 'SPEAKING',
      CallState.pausedElevation: 'PAUSED',
      CallState.error: 'ERROR',
    };
    for (final entry in labels.entries) {
      call.emit(state: entry.key);
      await tester.pump();
      expect(
        find.text(entry.value),
        findsOneWidget,
        reason: 'state ${entry.key}',
      );
    }
  });

  testWidgets('the tier badge follows the pinned tier', (tester) async {
    await tester.pumpWidget(_screen(call));
    expect(find.text('Tier 1'), findsOneWidget);

    call.emit(tier: 2);
    await tester.pump();
    expect(find.text('Tier 2 - Full Mode'), findsOneWidget);
  });

  testWidgets('captions show the transcript and the reply', (tester) async {
    await tester.pumpWidget(_screen(call));
    call.emit(transcript: 'hello there', reply: 'Hi! How can I help?');
    await tester.pump();

    expect(find.byKey(const ValueKey('call-caption')), findsOneWidget);
    expect(find.textContaining('hello there'), findsOneWidget);
    expect(find.byKey(const ValueKey('call-reply')), findsOneWidget);
    expect(find.textContaining('Hi! How can I help?'), findsOneWidget);
  });

  testWidgets('a denied microphone shows the message and a retry', (
    tester,
  ) async {
    await tester.pumpWidget(_screen(call));
    call.emit(
      state: CallState.error,
      error: 'Microphone permission denied',
    );
    await tester.pump();

    expect(find.text('Microphone permission denied'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('call-retry')));
    expect(call.retries, ['retry']);
  });

  testWidgets('a question prompt renders and submits its answers', (
    tester,
  ) async {
    await tester.pumpWidget(_screen(call));
    call.emit(
      state: CallState.thinking,
      prompt: const CallQuestionPrompt(
        requestId: 'que_1',
        questions: [
          QuestionField(
            key: 'k',
            question: 'Which one?',
            description: '',
            options: [QuestionOption(label: 'A', description: '')],
            multiple: false,
            custom: false,
          ),
        ],
      ),
    );
    await tester.pump();

    expect(find.text('Which one?'), findsOneWidget);
    await tester.tap(find.text('A'));
    await tester.pump();
    expect(call.questionAnswers, [
      [
        ['A'],
      ],
    ]);
  });

  testWidgets('a permission prompt answers by tap only', (tester) async {
    await tester.pumpWidget(_screen(call));
    call.emit(
      state: CallState.thinking,
      prompt: const CallPermissionPrompt(
        requestId: 'per_1',
        permission: 'bash',
        patterns: ['rm'],
      ),
    );
    await tester.pump();

    expect(find.text('bash'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('permission-once')));
    await tester.pump();
    expect(call.permissionAnswers, ['once']);
  });

  testWidgets('a confirm prompt offers confirm and reject', (tester) async {
    await tester.pumpWidget(_screen(call));
    call.emit(
      state: CallState.thinking,
      prompt: const CallConfirmPrompt(
        text: 'About to delete. Confirm?',
        action: 'rm /tmp/x',
      ),
    );
    await tester.pump();

    expect(find.text('About to delete. Confirm?'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('call-confirm-yes')));
    await tester.pump();
    expect(call.confirms, [true]);

    call.emit(
      prompt: const CallConfirmPrompt(text: 'Again?', action: 'x'),
    );
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('call-confirm-no')));
    await tester.pump();
    expect(call.confirms, [true, false]);
  });

  testWidgets('the elevation row activates and cancels', (tester) async {
    await tester.pumpWidget(_screen(call));
    call.emit(state: CallState.pausedElevation);
    await tester.pump();

    await tester.enterText(
      find.byKey(const ValueKey('call-elevate-input')),
      'secret',
    );
    await tester.tap(find.byKey(const ValueKey('call-elevate-submit')));
    expect(call.activated, ['secret']);

    await tester.tap(find.byKey(const ValueKey('call-elevate-cancel')));
    expect(call.cancelledElevation, ['cancel']);
  });

  testWidgets('mute and hang up reach the controller', (tester) async {
    await tester.pumpWidget(_screen(call));

    await tester.tap(find.byKey(const ValueKey('call-mute')));
    expect(call.mutes, ['mute']);
    expect(find.text('MUTED'), findsNothing);

    call.emit(muted: true);
    await tester.pump();
    expect(find.text('MUTED'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('call-hangup')));
    expect(call.hangs, ['hangup']);
  });

  testWidgets('tapping the avatar stage stops the reply', (tester) async {
    await tester.pumpWidget(_screen(call));
    call.emit(state: CallState.speaking);
    await tester.pump();

    await tester.tap(find.byKey(const ValueKey('call-stage')));
    expect(call.taps, ['tap']);
  });

  testWidgets('an ended call leaves the route', (tester) async {
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          theme: Sao.dark,
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => CallScreen(
                      controller: call,
                      avatar: const UnsupportedCallAvatar(),
                    ),
                  ),
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(find.byType(CallScreen), findsOneWidget);

    call.emit(state: CallState.ended);
    await tester.pumpAndSettle();
    expect(find.byType(CallScreen), findsNothing);
  });

  testWidgets('backgrounding the app ends the call', (tester) async {
    await tester.pumpWidget(_screen(call));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    expect(call.hangs, ['background']);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  });
}
