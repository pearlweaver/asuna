// The overlay's wire format: full snapshots host -> view, commands
// view -> host, versioned and defensive about malformed maps.
import 'package:flutter_test/flutter_test.dart';
import 'package:asuna/features/call/overlay/call_overlay_protocol.dart';

void main() {
  const state = CallOverlayState(
    session: 'call-1',
    seq: 3,
    active: true,
    status: CallOverlayStatus.speaking,
    muted: false,
    reply: CallOverlayReply(seq: 2, text: 'Hi there.'),
  );

  test('a state snapshot round-trips', () {
    final parsed = CallOverlayState.fromMessage(state.toMessage());

    expect(parsed, isNotNull);
    expect(parsed!.session, 'call-1');
    expect(parsed.seq, 3);
    expect(parsed.active, isTrue);
    expect(parsed.status, CallOverlayStatus.speaking);
    expect(parsed.muted, isFalse);
    expect(parsed.reply, const CallOverlayReply(seq: 2, text: 'Hi there.'));
    expect(parsed.error, isNull);
  });

  test('a missing reply and an error are carried as null/string', () {
    const withoutReply = CallOverlayState(
      session: 'call-1',
      seq: 1,
      active: true,
      status: CallOverlayStatus.error,
      muted: true,
      error: 'Microphone permission denied',
    );
    final parsed = CallOverlayState.fromMessage(withoutReply.toMessage());
    expect(parsed!.reply, isNull);
    expect(parsed.error, 'Microphone permission denied');
    expect(parsed.muted, isTrue);
  });

  test('malformed snapshots are ignored instead of crashing', () {
    expect(CallOverlayState.fromMessage(null), isNull);
    expect(CallOverlayState.fromMessage('nope'), isNull);
    expect(CallOverlayState.fromMessage({'v': 2, 'type': 'state'}), isNull);
    expect(
      CallOverlayState.fromMessage({...state.toMessage(), 'status': 'dancing'}),
      isNull,
    );
    expect(
      CallOverlayState.fromMessage({...state.toMessage(), 'seq': 'three'}),
      isNull,
    );
  });

  test('sameContentAs ignores the sequence number', () {
    final next = CallOverlayState(
      session: state.session,
      seq: 99,
      active: state.active,
      status: state.status,
      muted: state.muted,
      reply: state.reply,
    );
    expect(next.sameContentAs(state), isTrue);
    expect(
      next.sameContentAs(
        CallOverlayState(
          session: state.session,
          seq: 3,
          active: true,
          status: CallOverlayStatus.listening,
          muted: false,
          reply: state.reply,
        ),
      ),
      isFalse,
    );
  });

  group('host -> view', () {
    test('a state push and a bye parse', () {
      final push = CallOverlayPush.fromMessage(
        const CallOverlayStatePush(state).toMessage(),
      );
      expect(push, isA<CallOverlayStatePush>());
      expect((push! as CallOverlayStatePush).state.seq, 3);

      final bye = CallOverlayPush.fromMessage(
        const CallOverlayBye('call-1').toMessage(),
      );
      expect(bye, isA<CallOverlayBye>());
      expect((bye! as CallOverlayBye).session, 'call-1');
    });

    test('unknown types and versions are ignored', () {
      expect(CallOverlayPush.fromMessage({'v': 1, 'type': 'mystery'}), isNull);
      expect(
        CallOverlayPush.fromMessage({
          'v': 9,
          'type': 'bye',
          'session': 'call-1',
        }),
        isNull,
      );
    });
  });

  group('view -> host', () {
    test('hello and both commands parse', () {
      expect(
        CallOverlaySignal.fromMessage(const CallOverlayHello().toMessage()),
        isA<CallOverlayHello>(),
      );
      expect(
        CallOverlaySignal.fromMessage(
          const CallOverlayToggleMute().toMessage(),
        ),
        isA<CallOverlayToggleMute>(),
      );
      expect(
        CallOverlaySignal.fromMessage(const CallOverlayOpenApp().toMessage()),
        isA<CallOverlayOpenApp>(),
      );
    });

    test('unknown commands are ignored', () {
      expect(
        CallOverlaySignal.fromMessage({
          'v': 1,
          'type': 'command',
          'command': 'selfDestruct',
        }),
        isNull,
      );
      expect(CallOverlaySignal.fromMessage({'v': 1, 'type': 'state'}), isNull);
    });
  });
}
