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

/// The same bubble in a window of an exact size: the narrow overlay is where
/// the rows must still fit.
Widget wrapSized(
  Widget child, {
  required double width,
  required double height,
  double textScale = 1,
}) => MaterialApp(
  theme: Sao.dark,
  builder: (context, child) => MediaQuery(
    data: MediaQuery.of(context)
        .copyWith(textScaler: TextScaler.linear(textScale)),
    child: child!,
  ),
  home: Scaffold(
    backgroundColor: Colors.black,
    body: Center(
      child: SizedBox(width: width, height: height, child: child),
    ),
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
        callState: state(
          reply: const CallOverlayReply(seq: 1, text: 'Hi there.'),
        ),
      ),
    );

    expect(find.byKey(const ValueKey('call-overlay-head')), findsOneWidget);
    expect(find.text('Hi there.'), findsOneWidget);
    expect(find.text('LISTENING'), findsOneWidget);
  });

  testWidgets('the avatar is clipped to a circle inside the ring', (
    tester,
  ) async {
    await tester.pumpWidget(bubble(callState: state()));
    final image = find.byType(Image);
    expect(image, findsOneWidget);
    expect(
      find.ancestor(of: image, matching: find.byType(ClipOval)),
      findsOneWidget,
      reason: 'a square picture would break the ring',
    );
    final head = tester.widget<Container>(
      find.byKey(const ValueKey('call-overlay-head')),
    );
    expect((head.decoration! as BoxDecoration).shape, BoxShape.circle);
  });

  test('listening wears the link colour, thinking the selection colour', () {
    expect(
      callOverlayColor(CallOverlayStatus.listening, SaoColors.dark),
      SaoColors.dark.link,
    );
    expect(
      callOverlayColor(CallOverlayStatus.thinking, SaoColors.dark),
      SaoColors.dark.selection,
    );
    // The same swap in the light theme: the mapping is by token, not value.
    expect(
      callOverlayColor(CallOverlayStatus.listening, SaoColors.light),
      SaoColors.light.link,
    );
    expect(
      callOverlayColor(CallOverlayStatus.thinking, SaoColors.light),
      SaoColors.light.selection,
    );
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
    expect(
      tester.takeException(),
      isNull,
      reason: 'the bubble never overflows',
    );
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
    await tester.pumpWidget(bubble(callState: state(), onMute: () => mutes++));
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

  testWidgets('tapping the reply brings the app back', (tester) async {
    var opens = 0;
    await tester.pumpWidget(
      bubble(
        callState: state(reply: const CallOverlayReply(seq: 1, text: 'Hi.')),
        onOpenApp: () => opens++,
      ),
    );
    await tester.tap(find.byKey(const ValueKey('call-overlay-reply')));
    expect(opens, 1);
  });

  testWidgets('tapping the head toggles reply, status and mic together', (
    tester,
  ) async {
    await tester.pumpWidget(
      bubble(
        callState: state(reply: const CallOverlayReply(seq: 1, text: 'Hi.')),
      ),
    );
    final head = find.byKey(const ValueKey('call-overlay-head'));
    final reply = find.byKey(const ValueKey('call-overlay-reply'));
    final status = find.byKey(const ValueKey('call-overlay-status-listening'));
    final mute = find.byKey(const ValueKey('call-overlay-mute'));

    expect(head, findsOneWidget);
    expect(reply, findsOneWidget);
    expect(status, findsOneWidget);
    expect(mute, findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('call-overlay-head-tap')));
    await tester.pump();

    expect(head, findsOneWidget, reason: 'the pfp never hides');
    expect(reply, findsNothing);
    expect(status, findsNothing);
    expect(mute, findsNothing);

    await tester.tap(find.byKey(const ValueKey('call-overlay-head-tap')));
    await tester.pump();

    expect(head, findsOneWidget);
    expect(reply, findsOneWidget);
    expect(status, findsOneWidget);
    expect(mute, findsOneWidget);
  });

  testWidgets('the head-only window fits its status row', (tester) async {
    await tester.pumpWidget(
      wrapSized(
        CallOverlayBubble(
          state: state(),
          replyVisible: false,
          replyMounted: false,
          bubbleMaxWidth: 280,
          onMute: () {},
          onOpenApp: () {},
        ),
        // The in-app content of the smallest window (136 x 124 minus 8 dp of
        // padding on each side).
        width: 120,
        height: 108,
      ),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('a long reply never overflows a narrow bubble', (tester) async {
    await tester.pumpWidget(
      wrapSized(
        CallOverlayBubble(
          state: state(
            reply: CallOverlayReply(
              seq: 1,
              text: List.filled(40, 'a very long line of reply').join('\n'),
            ),
          ),
          replyVisible: true,
          replyMounted: true,
          bubbleMaxWidth: 224,
          onMute: () {},
          onOpenApp: () {},
        ),
        // A 320 dp screen: the bubble window's content area.
        width: 296,
        height: 126,
      ),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('a long reply fits even at a large text scale', (tester) async {
    await tester.pumpWidget(
      wrapSized(
        CallOverlayBubble(
          state: state(
            reply: CallOverlayReply(
              seq: 1,
              text: List.filled(40, 'a very long line of reply').join('\n'),
            ),
          ),
          replyVisible: true,
          replyMounted: true,
          bubbleMaxWidth: 224,
          onMute: () {},
          onOpenApp: () {},
        ),
        width: 296,
        height: 126,
        textScale: 1.4,
      ),
    );
    expect(tester.takeException(), isNull);
  });
}
