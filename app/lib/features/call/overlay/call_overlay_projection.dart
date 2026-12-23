import 'package:flutter/foundation.dart';

import 'call_overlay_protocol.dart';

/// The call's state in the overlay's own vocabulary.
///
/// The overlay isolate cannot see `CallController` (it is a separate engine
/// with no app state), so the host translates the call's state machine into
/// these phases and only these cross the channel.
enum CallOverlayPhase {
  idle,
  listening,
  thinking,
  speaking,
  paused,
  error,
  ended,
}

/// What the host reads from the call at one moment.
@immutable
class CallOverlaySnapshot {
  const CallOverlaySnapshot({
    required this.phase,
    required this.muted,
    this.reply,
    this.error,
  });

  final CallOverlayPhase phase;
  final bool muted;

  /// The latest reply, if any; it stays set between turns.
  final String? reply;
  final String? error;

  @override
  bool operator ==(Object other) =>
      other is CallOverlaySnapshot &&
      other.phase == phase &&
      other.muted == muted &&
      other.reply == reply &&
      other.error == error;

  @override
  int get hashCode => Object.hash(phase, muted, reply, error);
}

/// The bubble status for a phase and mute state.
CallOverlayStatus callOverlayStatusFor(
  CallOverlayPhase phase, {
  required bool muted,
}) => switch (phase) {
  CallOverlayPhase.idle => CallOverlayStatus.idle,
  // A muted mic is the state worth seeing, not "listening".
  CallOverlayPhase.listening =>
    muted ? CallOverlayStatus.muted : CallOverlayStatus.listening,
  CallOverlayPhase.thinking => CallOverlayStatus.thinking,
  CallOverlayPhase.speaking => CallOverlayStatus.speaking,
  CallOverlayPhase.paused => CallOverlayStatus.paused,
  CallOverlayPhase.error => CallOverlayStatus.error,
  CallOverlayPhase.ended => CallOverlayStatus.ended,
};

/// Turns call snapshots into the messages the bubble needs - and only the
/// messages it needs.
///
/// Two rules live here, both testable without a device:
/// - an unchanged snapshot produces nothing (no duplicate pushes);
/// - a reply gets a new [CallOverlayReply.seq] when its text changes, and also
///   when the same text arrives after a new thinking turn, so saying the same
///   thing twice still shows twice, while re-sending one snapshot does not.
class CallOverlayProjection {
  CallOverlayProjection({required this.session});

  /// Identifies this call; the view resets when it changes.
  final String session;

  int _seq = 0;
  int _replySeq = 0;
  String? _lastReply;
  bool _turnPending = false;
  CallOverlayPhase _lastPhase = CallOverlayPhase.idle;
  CallOverlayState? _last;

  /// The last state sent, for re-sending after the view's `hello`.
  CallOverlayState? get last => _last;

  /// The next message to push, or null when [snapshot] renders identically to
  /// the previous one.
  CallOverlayState? project(CallOverlaySnapshot snapshot) {
    if (snapshot.phase == CallOverlayPhase.thinking &&
        _lastPhase != CallOverlayPhase.thinking) {
      _turnPending = true;
    }
    _lastPhase = snapshot.phase;

    CallOverlayReply? reply;
    final text = snapshot.reply;
    if (text != null && text.trim().isNotEmpty) {
      if (text != _lastReply || _turnPending) {
        _replySeq++;
        _lastReply = text;
        _turnPending = false;
      }
      reply = CallOverlayReply(seq: _replySeq, text: text);
    }

    final next = CallOverlayState(
      session: session,
      seq: _seq + 1,
      active:
          snapshot.phase != CallOverlayPhase.idle &&
          snapshot.phase != CallOverlayPhase.ended,
      status: callOverlayStatusFor(snapshot.phase, muted: snapshot.muted),
      muted: snapshot.muted,
      reply: reply,
      error: snapshot.error,
    );
    if (next.sameContentAs(_last)) return null;
    _seq++;
    _last = next;
    return next;
  }
}
