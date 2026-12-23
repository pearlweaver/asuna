// The call side of the bubble: state pushes are snapshot-driven and
// deduplicated, and commands from the bubble become controller calls.
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:asuna/features/call/overlay/call_overlay_host.dart';
import 'package:asuna/features/call/overlay/call_overlay_projection.dart';
import 'package:asuna/features/call/overlay/call_overlay_protocol.dart';

import '../../helpers/fake_overlay_channel.dart';

class _FakeCall extends ChangeNotifier {
  CallOverlaySnapshot snapshot = const CallOverlaySnapshot(
    phase: CallOverlayPhase.listening,
    muted: false,
  );

  void update(CallOverlaySnapshot next) {
    snapshot = next;
    notifyListeners();
  }
}

void main() {
  late FakeOverlayChannel channel;
  late _FakeCall call;
  late int mutes;
  late int opens;
  late CallOverlayHost host;

  setUp(() {
    channel = FakeOverlayChannel();
    call = _FakeCall();
    mutes = 0;
    opens = 0;
    host = CallOverlayHost(
      channel: channel,
      call: call,
      snapshot: () => call.snapshot,
      onToggleMute: () async {
        mutes++;
        call.update(
          CallOverlaySnapshot(
            phase: call.snapshot.phase,
            muted: !call.snapshot.muted,
            reply: call.snapshot.reply,
          ),
        );
      },
      onOpenApp: () async {
        opens++;
      },
      session: 'session-1',
    );
  });

  tearDown(() {
    host.stop();
    call.dispose();
  });

  CallOverlayState lastState() =>
      CallOverlayState.fromMessage(channel.sent.last)!;

  test('start pushes the first snapshot', () {
    host.start();
    expect(channel.sent, hasLength(1));
    expect(lastState().session, 'session-1');
    expect(lastState().status, CallOverlayStatus.listening);
  });

  test('a call change is pushed once, a duplicate is not', () {
    host.start();
    call.update(
      const CallOverlaySnapshot(phase: CallOverlayPhase.thinking, muted: false),
    );
    expect(channel.sent, hasLength(2));
    expect(lastState().status, CallOverlayStatus.thinking);

    call.notifyListeners(); // no change
    expect(channel.sent, hasLength(2));
  });

  test('toggleMute from the bubble calls the controller once', () async {
    host.start();
    channel.deliver(const CallOverlayToggleMute().toMessage());
    await pumpEventQueue();

    expect(mutes, 1);
    // The controller's new state is pushed back: the round-trip.
    expect(lastState().muted, isTrue);
    expect(lastState().status, CallOverlayStatus.muted);
  });

  test('openApp from the bubble asks the platform to return', () async {
    host.start();
    channel.deliver(const CallOverlayOpenApp().toMessage());
    await pumpEventQueue();
    expect(opens, 1);
  });

  test('hello re-sends the last snapshot even when unchanged', () async {
    host.start();
    final before = channel.sent.length;

    channel.deliver(const CallOverlayHello().toMessage());
    await pumpEventQueue();

    expect(channel.sent, hasLength(before + 1));
    expect(channel.sent.last, channel.sent[before - 1]);
  });

  test('stop sends bye and closes the channel', () {
    host.start();
    host.stop();

    final bye = CallOverlayPush.fromMessage(channel.sent.last);
    expect(bye, isA<CallOverlayBye>());
    expect((bye! as CallOverlayBye).session, 'session-1');
    expect(channel.closed, isTrue);
  });

  test('unknown or malformed signals are ignored', () async {
    host.start();
    final before = channel.sent.length;

    channel.deliver({'v': 1, 'type': 'command', 'command': 'dance'});
    channel.deliver({'nope': true});
    await pumpEventQueue();

    expect(mutes, 0);
    expect(opens, 0);
    expect(channel.sent, hasLength(before));
  });
}
