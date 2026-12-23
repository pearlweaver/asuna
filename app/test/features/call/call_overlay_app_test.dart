// The overlay isolate's home: renders the pushed state and keeps the Android
// window exactly as large as the visible content - bubble while a reply
// shows, chat head once it fades.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:asuna/features/call/overlay/call_overlay_layout.dart';
import 'package:asuna/features/call/overlay/call_overlay_main.dart';
import 'package:asuna/features/call/overlay/call_overlay_protocol.dart';
import 'package:asuna/features/call/overlay/call_overlay_viewport.dart';
import 'package:asuna/ui/theme/sao_theme.dart';

import '../../helpers/fake_overlay_channel.dart';

class _FakeViewport implements OverlayViewport {
  final OverlayScreenSize screen = const OverlayScreenSize(400, 800);
  final List<({int width, int height})> resizes = [];

  @override
  Future<OverlayScreenSize> screenSize() async => screen;

  @override
  Future<void> resize({required int width, required int height}) async {
    resizes.add((width: width, height: height));
  }
}

Map<String, Object?> _push({
  required int seq,
  CallOverlayStatus status = CallOverlayStatus.listening,
  bool muted = false,
  CallOverlayReply? reply,
}) => CallOverlayStatePush(
  CallOverlayState(
    session: 's1',
    seq: seq,
    active: true,
    status: status,
    muted: muted,
    reply: reply,
  ),
).toMessage();

Widget _home(FakeOverlayChannel channel, _FakeViewport viewport) => MaterialApp(
  theme: Sao.dark,
  home: CallOverlayHome(
    channel: channel,
    viewport: viewport,
    replyTtl: const Duration(seconds: 5),
  ),
);

void main() {
  testWidgets('nothing is drawn before a call is pushed', (tester) async {
    final channel = FakeOverlayChannel();
    await tester.pumpWidget(_home(channel, _FakeViewport()));
    await tester.pump();

    expect(find.byKey(const ValueKey('call-overlay-head')), findsNothing);
    expect(find.text('LISTENING'), findsNothing);
  });

  testWidgets('a pushed call shows the head and status', (tester) async {
    final channel = FakeOverlayChannel();
    await tester.pumpWidget(_home(channel, _FakeViewport()));
    await tester.pump();

    channel.deliver(_push(seq: 1));
    await tester.pump();
    await tester.pump();

    expect(find.byKey(const ValueKey('call-overlay-head')), findsOneWidget);
    expect(find.text('LISTENING'), findsOneWidget);
  });

  testWidgets('a reply grows the window, its fade shrinks it to the head', (
    tester,
  ) async {
    final channel = FakeOverlayChannel();
    final viewport = _FakeViewport();
    await tester.pumpWidget(_home(channel, viewport));
    await tester.pump();
    channel.deliver(_push(seq: 1));
    await tester.pump();
    await tester.pump();
    expect(viewport.resizes, isEmpty, reason: 'the head fits the initial size');

    channel.deliver(
      _push(seq: 2, reply: const CallOverlayReply(seq: 1, text: 'Hi there.')),
    );
    await tester.pump();
    await tester.pump();

    expect(find.text('Hi there.'), findsOneWidget);
    expect(viewport.resizes.last, (
      width: CallOverlayLayout.bubbleWindowWidth(400),
      height: CallOverlayLayout.bubbleWindowHeight(800),
    ));

    // The TTL runs out, the bubble fades (220 ms), then the window shrinks.
    await tester.pump(const Duration(seconds: 5));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();

    expect(viewport.resizes.last, (
      width: CallOverlayLayout.headOnlyWidth,
      height: CallOverlayLayout.headOnlyHeight,
    ));
    expect(find.byKey(const ValueKey('call-overlay-reply')), findsNothing);
  });

  testWidgets('the reply text uses the app text theme, not the fallback', (
    tester,
  ) async {
    final channel = FakeOverlayChannel();
    await tester.pumpWidget(_home(channel, _FakeViewport()));
    await tester.pump();
    channel.deliver(
      _push(seq: 1, reply: const CallOverlayReply(seq: 1, text: 'Hi there.')),
    );
    await tester.pump();
    await tester.pump();

    final element = tester.element(find.text('Hi there.'));
    // Without a Material ancestor Flutter falls back to a red monospace style
    // with a yellow double underline; the overlay must never show that.
    final style = DefaultTextStyle.of(element).style;
    expect(style.decoration, isNot(TextDecoration.underline));
    expect(style.fontFamily, 'SAOUI');
  });

  testWidgets('a muted push shows MUTED without waiting for a reply', (
    tester,
  ) async {
    final channel = FakeOverlayChannel();
    await tester.pumpWidget(_home(channel, _FakeViewport()));
    await tester.pump();

    channel.deliver(
      _push(seq: 1, status: CallOverlayStatus.muted, muted: true),
    );
    await tester.pump();
    await tester.pump();

    expect(find.text('MUTED'), findsOneWidget);
  });

  testWidgets('bye removes the bubble', (tester) async {
    final channel = FakeOverlayChannel();
    await tester.pumpWidget(_home(channel, _FakeViewport()));
    await tester.pump();
    channel.deliver(_push(seq: 1));
    await tester.pump();
    await tester.pump();
    expect(find.byKey(const ValueKey('call-overlay-head')), findsOneWidget);

    channel.deliver(const CallOverlayBye('s1').toMessage());
    await tester.pump();
    await tester.pump();

    expect(find.byKey(const ValueKey('call-overlay-head')), findsNothing);
  });
}
