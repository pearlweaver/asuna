// The projection from the call's state machine to the bubble's display
// model: status per phase, one reply per turn (even when the text repeats),
// and nothing at all when a snapshot is unchanged.
import 'package:flutter_test/flutter_test.dart';
import 'package:asuna/features/call/overlay/call_overlay_projection.dart';
import 'package:asuna/features/call/overlay/call_overlay_protocol.dart';

void main() {
  CallOverlaySnapshot snapshot({
    CallOverlayPhase phase = CallOverlayPhase.listening,
    bool muted = false,
    String? reply,
    String? error,
  }) => CallOverlaySnapshot(
    phase: phase,
    muted: muted,
    reply: reply,
    error: error,
  );

  group('status mapping', () {
    test('each phase maps to its glyph', () {
      expect(
        callOverlayStatusFor(CallOverlayPhase.listening, muted: false),
        CallOverlayStatus.listening,
      );
      expect(
        callOverlayStatusFor(CallOverlayPhase.thinking, muted: false),
        CallOverlayStatus.thinking,
      );
      expect(
        callOverlayStatusFor(CallOverlayPhase.speaking, muted: false),
        CallOverlayStatus.speaking,
      );
      expect(
        callOverlayStatusFor(CallOverlayPhase.paused, muted: false),
        CallOverlayStatus.paused,
      );
      expect(
        callOverlayStatusFor(CallOverlayPhase.error, muted: false),
        CallOverlayStatus.error,
      );
      expect(
        callOverlayStatusFor(CallOverlayPhase.ended, muted: false),
        CallOverlayStatus.ended,
      );
    });

    test('a muted listening call reads as muted, not listening', () {
      expect(
        callOverlayStatusFor(CallOverlayPhase.listening, muted: true),
        CallOverlayStatus.muted,
      );
      // While the daemon works, its state is the useful one; the mute button
      // still shows the muted mic.
      expect(
        callOverlayStatusFor(CallOverlayPhase.thinking, muted: true),
        CallOverlayStatus.thinking,
      );
    });
  });

  group('CallOverlayProjection', () {
    test('the first snapshot is pushed with sequence 1', () {
      final projection = CallOverlayProjection(session: 's1');
      final state = projection.project(snapshot(reply: 'Hello.'));
      expect(state!.seq, 1);
      expect(state.session, 's1');
      expect(state.reply!.seq, 1);
      expect(state.active, isTrue);
    });

    test('an unchanged snapshot is not pushed again', () {
      final projection = CallOverlayProjection(session: 's1');
      final first = projection.project(snapshot(reply: 'Hello.'));
      expect(first, isNotNull);
      expect(projection.project(snapshot(reply: 'Hello.')), isNull);
      expect(projection.project(snapshot(reply: 'Hello.')), isNull);
    });

    test('mute changes are pushed while the reply keeps its identity', () {
      final projection = CallOverlayProjection(session: 's1');
      final first = projection.project(snapshot(reply: 'Hello.'));
      final muted = projection.project(snapshot(reply: 'Hello.', muted: true));

      expect(muted, isNotNull);
      expect(muted!.seq, first!.seq + 1);
      expect(muted.status, CallOverlayStatus.muted);
      expect(muted.muted, isTrue);
      expect(
        muted.reply!.seq,
        first.reply!.seq,
        reason: 'the same reply is not a new message',
      );
    });

    test('a new reply text gets a new reply sequence', () {
      final projection = CallOverlayProjection(session: 's1');
      final first = projection.project(snapshot(reply: 'One.'));
      final second = projection.project(snapshot(reply: 'Two.'));
      expect(second!.reply!.seq, first!.reply!.seq + 1);
    });

    test('the same reply after a new turn is shown again', () {
      final projection = CallOverlayProjection(session: 's1');
      final first = projection.project(snapshot(reply: 'Same.'));
      // The next turn runs: thinking, then the very same sentence.
      projection.project(snapshot(phase: CallOverlayPhase.thinking));
      final again = projection.project(snapshot(reply: 'Same.'));

      expect(again!.reply!.seq, first!.reply!.seq + 1);
    });

    test('a re-push of the same reply without a turn is not re-shown', () {
      final projection = CallOverlayProjection(session: 's1');
      final first = projection.project(snapshot(reply: 'Same.'));
      projection.project(snapshot(phase: CallOverlayPhase.speaking, reply: 'Same.'));
      final later = projection.project(
        snapshot(phase: CallOverlayPhase.listening, reply: 'Same.'),
      );
      // Only the status changed; the reply keeps its sequence.
      expect(later!.reply!.seq, first!.reply!.seq);
    });

    test('an ended call is pushed inactive', () {
      final projection = CallOverlayProjection(session: 's1');
      final state = projection.project(snapshot(phase: CallOverlayPhase.ended));
      expect(state!.active, isFalse);
      expect(state.status, CallOverlayStatus.ended);
    });

    test('an empty reply is no reply', () {
      final projection = CallOverlayProjection(session: 's1');
      final state = projection.project(snapshot(reply: '   '));
      expect(state!.reply, isNull);
    });
  });
}
