// The bubble as a widget: the chat head, the reply sized to its text (four
// lines max), the status at a glance and the mute control. Presentation only:
// every interaction is a callback.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:asuna/features/call/overlay/call_overlay_bubble.dart';
import 'package:asuna/features/call/overlay/call_overlay_protocol.dart';
import 'package:asuna/ui/theme/sao_theme.dart';

CallOverlayState state({
  CallOverlayStatus status = CallOverlayStatus.listening,
  bool muted = false,
  CallOverlayReply? reply,
}) => CallOverlayState(
  session: 's1',
  seq: 1,
  active: true,
  status: status,
  muted: muted,
  reply: reply,
);

Widget wrap(Widget child) => MaterialApp(
  theme: Sao.dark,
  home: Scaffold(
    backgroundColor: Colors.black,
    body: Center(child: SizedBox(width: 363, height: 160, child: child)),
  ),
);

Widget bubble({
  required CallOverlayState callState,
  bool replyVisible = true,
  bool replyMounted = true,
  VoidCallback? onMute,
  VoidCallback? onOpenApp,
}) => wrap(
  CallOverlayBubble(
    state: callState,
    replyVisible: replyVisible,
    replyMounted: replyMounted,
    bubbleMaxWidth: 280,
    onMute: onMute ?? () {},
    onOpenApp: onOpenApp ?? () {},
  ),
);

void main() {
  testWidgets('the head is Asuna and the reply is in the bubble', (
    tester,
  ) async {
    await tester.pumpWidget(
      bubble(
        callState: state(reply: const CallOverlayReply(seq: 1, text: 'Hi there.')),
      ),
    );

    expect(find.byKey(const ValueKey('call-overlay-head')), findsOneWidget);
    expect(find.text('Hi there.'), findsOneWidget);
    expect(find.text('LISTENING'), findsOneWidget);
  });

  testWidgets('a long reply is capped at four lines with an ellipsis', (
    tester,
  ) async {
    await tester.pumpWidget(
      bubble(
        callState: state(
          reply: CallOverlayReply(
            seq: 1,
            text: List.filled(40, 'a very long line of reply').join('\n'),
          ),
        ),
      ),
    );

    final text = tester.widget<Text>(
      find.byKey(const ValueKey('call-overlay-reply-text')),
    );
    expect(text.maxLines, 4);
    expect(text.overflow, TextOverflow.ellipsis);
    expect(tester.takeException(), isNull, reason: 'the bubble never overflows');
  });

  testWidgets('no reply widget while the reply is unmounted', (tester) async {
    await tester.pumpWidget(
      bubble(
        callState: state(reply: const CallOverlayReply(seq: 1, text: 'Hi.')),
        replyMounted: false,
      ),
    );
    expect(find.byKey(const ValueKey('call-overlay-reply')), findsNothing);
  });

  testWidgets('a fading reply is transparent but still laid out', (
    tester,
  ) async {
    await tester.pumpWidget(
      bubble(
        callState: state(reply: const CallOverlayReply(seq: 1, text: 'Hi.')),
        replyVisible: false,
      ),
    );
    final opacity = tester.widget<AnimatedOpacity>(
      find.byKey(const ValueKey('call-overlay-reply-opacity')),
    );
    expect(opacity.opacity, 0);
  });

  testWidgets('every status has its own pill', (tester) async {
    const cases = {
      CallOverlayStatus.listening: 'LISTENING',
      CallOverlayStatus.thinking: 'THINKING',
      CallOverlayStatus.speaking: 'SPEAKING',
      CallOverlayStatus.muted: 'MUTED',
      CallOverlayStatus.error: 'ERROR',
      CallOverlayStatus.paused: 'PAUSED',
    };
    for (final entry in cases.entries) {
      await tester.pumpWidget(bubble(callState: state(status: entry.key)));
      await tester.pump(const Duration(milliseconds: 120));
      expect(
        find.byKey(ValueKey('call-overlay-status-${entry.key.name}')),
        findsOneWidget,
        reason: 'status ${entry.key}',
      );
      expect(find.text(entry.value), findsOneWidget, reason: entry.key.name);
    }
  });

  testWidgets('the mute control shows the controller state and sends taps', (
    tester,
  ) async {
    var mutes = 0;
    await tester.pumpWidget(
      bubble(callState: state(), onMute: () => mutes++),
    );
    await tester.tap(find.byKey(const ValueKey('call-overlay-mute')));
    expect(mutes, 1);

    await tester.pumpWidget(
      bubble(callState: state(muted: true, status: CallOverlayStatus.muted)),
    );
    await tester.pump();
    expect(find.text('MUTED'), findsOneWidget);
    // The muted mic is drawn in the danger colour, not the normal one.
    final head = tester.widget<Container>(
      find.byKey(const ValueKey('call-overlay-head')),
    );
    final decoration = head.decoration! as BoxDecoration;
    expect(decoration.border!.top.color, SaoColors.dark.danger);
  });

  testWidgets('tapping the head or the bubble brings the app back', (
    tester,
  ) async {
    var opens = 0;
    await tester.pumpWidget(
      bubble(
        callState: state(reply: const CallOverlayReply(seq: 1, text: 'Hi.')),
        onOpenApp: () => opens++,
      ),
    );
    await tester.tap(find.byKey(const ValueKey('call-overlay-head-tap')));
    expect(opens, 1);
    await tester.tap(find.byKey(const ValueKey('call-overlay-reply')));
    expect(opens, 2);
  });
}
