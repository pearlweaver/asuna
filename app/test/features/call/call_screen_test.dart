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
  final List<AppLifecycleState> lifecycle = [];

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
  List<String> get emotes => const ['wave', 'nod'];

  final List<String> emotesPlayed = [];
  final List<String> reactionsPlayed = [];

  @override
  void playEmote(String name) => emotesPlayed.add(name);

  @override
  void playReaction(String tag) => reactionsPlayed.add(tag);

  @override
  String? get endReason => _state == CallState.ended ? 'hung up' : null;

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
  Future<void> hangUp({String reason = 'hung up'}) async {
    hangs.add(reason);
  }

  @override
  void onLifecycleState(AppLifecycleState state) => lifecycle.add(state);

  @override
  void onAppForegrounded() => lifecycle.add(AppLifecycleState.resumed);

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
    home: CallScreen(controller: call, avatar: const UnsupportedCallAvatar()),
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

  testWidgets('the transcript stays in the caption line, the reply in the '
      'popup', (tester) async {
    await tester.pumpWidget(_screen(call));
    call.emit(transcript: 'hello there', reply: 'Hi! How can I help?');
    await tester.pump();

    expect(find.byKey(const ValueKey('call-caption')), findsOneWidget);
    expect(find.textContaining('hello there'), findsOneWidget);
    expect(find.byKey(const ValueKey('call-reply-popup')), findsOneWidget);
    expect(find.textContaining('Hi! How can I help?'), findsOneWidget);
  });

  testWidgets('the reply popup is anchored low, centred and fitted', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(800, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(_screen(call));
    call.emit(reply: 'Hi! How can I help?');
    await tester.pump();

    final popup = find.byKey(const ValueKey('call-reply-popup'));
    expect(popup, findsOneWidget);

    // Anchored at the bottom centre of the avatar stage.
    final align = tester.widget<Align>(
      find.ancestor(of: popup, matching: find.byType(Align)).first,
    );
    expect(align.alignment, Alignment.bottomCenter);

    // Constrained to min(560, 86% of width) and 30% of the screen height.
    final box = tester.widget<ConstrainedBox>(
      find.byKey(const ValueKey('call-reply-popup-box')),
    );
    expect(box.constraints.maxWidth, lessThanOrEqualTo(560));
    expect(box.constraints.maxWidth, lessThanOrEqualTo(800 * 0.86));
    expect(box.constraints.maxHeight, lessThanOrEqualTo(600 * 0.30));
  });

  testWidgets('a long reply is capped by the popup and scrolls', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(800, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(_screen(call));
    call.emit(
      reply: List.filled(60, 'a whole line of a long reply').join('\n'),
    );
    await tester.pump();

    expect(find.byKey(const ValueKey('call-reply-scroll')), findsOneWidget);
    final rect = tester.getRect(find.byKey(const ValueKey('call-reply-popup')));
    expect(
      rect.height,
      lessThanOrEqualTo(600 * 0.30 + 1),
      reason: 'the popup never grows past its cap',
    );
  });

  testWidgets('the popup is replaced on the next reply and dismissed on tap '
      'or a new turn', (tester) async {
    await tester.pumpWidget(_screen(call));
    call.emit(reply: 'first reply');
    await tester.pump();
    expect(find.text('first reply'), findsOneWidget);

    call.emit(reply: 'second reply');
    await tester.pump();
    expect(find.text('first reply'), findsNothing);
    expect(find.text('second reply'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('call-reply-popup')));
    await tester.pump();
    expect(find.text('second reply'), findsNothing);

    call.emit(reply: 'third reply');
    await tester.pump();
    expect(find.text('third reply'), findsOneWidget);

    call.emit(state: CallState.thinking);
    await tester.pump();
    expect(find.text('third reply'), findsNothing);
  });

  testWidgets('a denied microphone shows the message and a retry', (
    tester,
  ) async {
    await tester.pumpWidget(_screen(call));
    call.emit(state: CallState.error, error: 'Microphone permission denied');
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
    expect(call.hangs, ['hung up']);
  });

  testWidgets('tapping the avatar stage stops the reply', (tester) async {
    await tester.pumpWidget(_screen(call));
    call.emit(state: CallState.speaking);
    await tester.pump();

    await tester.tap(find.byKey(const ValueKey('call-stage')));
    expect(call.taps, ['tap']);
  });

  testWidgets('an ended call shows why and closes on demand', (tester) async {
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

    // The route stays open with the reason instead of popping silently.
    expect(find.byType(CallScreen), findsOneWidget);
    expect(find.byKey(const ValueKey('call-end-reason')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('call-close')));
    await tester.pumpAndSettle();
    expect(find.byType(CallScreen), findsNothing);
  });

  testWidgets('lifecycle events reach the controller, none end the call', (
    tester,
  ) async {
    await tester.pumpWidget(_screen(call));

    // Android reports `inactive` for the mic permission dialog, the
    // notification shade or a WebView taking focus; `paused` is a real
    // switch away. Both are the controller's to interpret - the screen only
    // forwards them, and neither is a hang-up.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    expect(call.lifecycle, [
      AppLifecycleState.inactive,
      AppLifecycleState.paused,
    ]);
    expect(call.hangs, isEmpty);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    expect(call.lifecycle.last, AppLifecycleState.resumed);
  });

  testWidgets('the Emotes menu lists the avatar\'s emotes and forces one', (
    tester,
  ) async {
    await tester.pumpWidget(_screen(call));

    await tester.tap(find.byKey(const ValueKey('call-emotes')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('call-menu-Emotes')), findsOneWidget);
    expect(find.byKey(const ValueKey('call-menu-item-wave')), findsOneWidget);
    expect(find.byKey(const ValueKey('call-menu-item-nod')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('call-menu-item-nod')));
    await tester.pumpAndSettle();
    expect(call.emotesPlayed, ['nod']);
    expect(find.byKey(const ValueKey('call-menu-Emotes')), findsNothing);
  });

  testWidgets('the Reactions menu degrades to its reason when tags cannot '
      'be loaded', (tester) async {
    await tester.pumpWidget(_screen(call));

    await tester.tap(find.byKey(const ValueKey('call-reactions')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('call-menu-Reactions')), findsOneWidget);
    expect(find.byKey(const ValueKey('call-menu-empty')), findsOneWidget);
  });
}
