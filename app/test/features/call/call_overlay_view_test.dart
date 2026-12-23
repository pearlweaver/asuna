// The bubble side of the channel: one bubble per reply, a fade after the TTL
// that a duplicate push cannot postpone, stale snapshots dropped, and every
// button a command rather than local state.
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:asuna/features/call/overlay/call_overlay_protocol.dart';
import 'package:asuna/features/call/overlay/call_overlay_view.dart';

import '../../helpers/fake_overlay_channel.dart';

CallOverlayState state({
  int seq = 1,
  String session = 's1',
  bool active = true,
  CallOverlayStatus status = CallOverlayStatus.listening,
  bool muted = false,
  CallOverlayReply? reply,
}) => CallOverlayState(
  session: session,
  seq: seq,
  active: active,
  status: status,
  muted: muted,
  reply: reply,
);

Map<String, Object?> push(CallOverlayState state) =>
    CallOverlayStatePush(state).toMessage();

void main() {
  test('start announces the view so the host resends its snapshot', () {
    fakeAsync((async) {
      final channel = FakeOverlayChannel();
      final view = CallOverlayViewController(channel: channel)..start();
      expect(channel.sent.single, const CallOverlayHello().toMessage());
      view.dispose();
    });
  });

  test('a reply shows, then fades after the TTL', () {
    fakeAsync((async) {
      final channel = FakeOverlayChannel();
      final view = CallOverlayViewController(
        channel: channel,
        replyTtl: const Duration(seconds: 5),
      )..start();
      channel.deliver(push(state(reply: const CallOverlayReply(seq: 1, text: 'Hi.'))));
      async.flushMicrotasks();
      expect(view.replyVisible, isTrue);

      async.elapse(const Duration(seconds: 4));
      expect(view.replyVisible, isTrue);
      async.elapse(const Duration(seconds: 2));
      expect(view.replyVisible, isFalse);
      view.dispose();
    });
  });

  test('a duplicate push does not restart the fade', () {
    fakeAsync((async) {
      final channel = FakeOverlayChannel();
      final view = CallOverlayViewController(
        channel: channel,
        replyTtl: const Duration(seconds: 5),
      )..start();
      final withReply = state(reply: const CallOverlayReply(seq: 1, text: 'Hi.'));
      channel.deliver(push(withReply));
      async.flushMicrotasks();

      async.elapse(const Duration(seconds: 3));
      // Same reply, new snapshot seq: the bubble must not be refreshed.
      channel.deliver(push(state(seq: 2, reply: const CallOverlayReply(seq: 1, text: 'Hi.'))));
      async.flushMicrotasks();
      async.elapse(const Duration(seconds: 3));

      expect(view.replyVisible, isFalse, reason: '5 s from the first show');
      view.dispose();
    });
  });

  test('a new reply re-shows the bubble and restarts the fade', () {
    fakeAsync((async) {
      final channel = FakeOverlayChannel();
      final view = CallOverlayViewController(
        channel: channel,
        replyTtl: const Duration(seconds: 5),
      )..start();
      channel.deliver(push(state(seq: 1, reply: const CallOverlayReply(seq: 1, text: 'One.'))));
      async.flushMicrotasks();
      async.elapse(const Duration(seconds: 6));
      expect(view.replyVisible, isFalse);

      channel.deliver(push(state(seq: 2, reply: const CallOverlayReply(seq: 2, text: 'Two.'))));
      async.flushMicrotasks();
      expect(view.replyVisible, isTrue);
      async.elapse(const Duration(seconds: 4));
      expect(view.replyVisible, isTrue);
      view.dispose();
    });
  });

  test('stale and duplicate snapshots are dropped', () {
    fakeAsync((async) {
      final channel = FakeOverlayChannel();
      final view = CallOverlayViewController(channel: channel)..start();
      channel.deliver(push(state(seq: 5, muted: true)));
      async.flushMicrotasks();
      expect(view.state!.muted, isTrue);

      channel.deliver(push(state(seq: 4, muted: false)));
      channel.deliver(push(state(seq: 5, muted: false)));
      async.flushMicrotasks();
      expect(view.state!.muted, isTrue, reason: 'the older snapshot lost');
      view.dispose();
    });
  });

  test('a new session resets what was shown', () {
    fakeAsync((async) {
      final channel = FakeOverlayChannel();
      final view = CallOverlayViewController(channel: channel)..start();
      channel.deliver(push(state(seq: 9, reply: const CallOverlayReply(seq: 4, text: 'Old.'))));
      async.flushMicrotasks();
      async.elapse(const Duration(seconds: 20));

      // A new call starts its own sequences at 1: it must not be mistaken
      // for the old one, and its reply seq 1 is new.
      channel.deliver(push(state(session: 's2', seq: 1, reply: const CallOverlayReply(seq: 1, text: 'New.'))));
      async.flushMicrotasks();

      expect(view.state!.session, 's2');
      expect(view.replyVisible, isTrue);
      view.dispose();
    });
  });

  test('bye clears the bubble', () {
    fakeAsync((async) {
      final channel = FakeOverlayChannel();
      final view = CallOverlayViewController(channel: channel)..start();
      channel.deliver(push(state(reply: const CallOverlayReply(seq: 1, text: 'Hi.'))));
      async.flushMicrotasks();
      channel.deliver(const CallOverlayBye('s1').toMessage());
      async.flushMicrotasks();

      expect(view.state, isNull);
      expect(view.replyVisible, isFalse);
      view.dispose();
    });
  });

  test('an inactive call hides the reply', () {
    fakeAsync((async) {
      final channel = FakeOverlayChannel();
      final view = CallOverlayViewController(channel: channel)..start();
      channel.deliver(push(state(reply: const CallOverlayReply(seq: 1, text: 'Hi.'))));
      async.flushMicrotasks();
      channel.deliver(push(state(seq: 2, active: false, status: CallOverlayStatus.ended)));
      async.flushMicrotasks();
      expect(view.replyVisible, isFalse);
      view.dispose();
    });
  });

  test('the controls send commands, never local state', () {
    fakeAsync((async) {
      final channel = FakeOverlayChannel();
      final view = CallOverlayViewController(channel: channel)..start();
      channel.deliver(push(state()));
      async.flushMicrotasks();

      view.toggleMute();
      view.openApp();

      expect(channel.sent[1], const CallOverlayToggleMute().toMessage());
      expect(channel.sent[2], const CallOverlayOpenApp().toMessage());
      expect(view.state!.muted, isFalse, reason: 'the host owns the mute state');
      view.dispose();
    });
  });
}
