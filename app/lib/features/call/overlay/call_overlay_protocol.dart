import 'package:flutter/foundation.dart';

/// The wire format between the call (main isolate) and the floating bubble
/// (the overlay engine's isolate).
///
/// One channel, two directions, plain JSON-like maps:
///
/// host -> view (see [CallOverlayPush]):
///   `{v: 1, type: 'state', session, seq, active, status, muted, reply, error}`
///     - a full snapshot, never a delta. `seq` counts up within a `session`
///       (one call); the view drops anything not newer.
///     - `reply` is `{seq, text}` and keeps its `seq` until a new reply
///       exists, so a re-sent snapshot never re-shows an old bubble.
///   `{v: 1, type: 'bye', session}`
///     - the call is over; the view clears.
///
/// view -> host (see [CallOverlaySignal]):
///   `{v: 1, type: 'hello'}`            - the view is ready; send the snapshot.
///   `{v: 1, type: 'command', command: 'toggleMute' | 'openApp'}`
///     - a user action. It never carries state: the host applies it to the
///       CallController and pushes the resulting snapshot back, which is what
///       makes a mute round-trip visible.
///
/// Both sides live in the same APK, so `v` is only a guard against a stale
/// overlay engine after a hot reload: mismatched messages are ignored.
const int callOverlayProtocolVersion = 1;

/// Names of the two isolate ports the channel connects.
class CallOverlayPorts {
  const CallOverlayPorts._();

  /// Registered by the call's main isolate.
  static const String host = 'asuna.call.overlay.host';

  /// Registered by the overlay engine's isolate.
  static const String view = 'asuna.call.overlay.view';
}

/// What the bubble shows at a glance.
enum CallOverlayStatus {
  idle,
  listening,
  thinking,
  speaking,
  muted,
  paused,
  error,
  ended,
}

/// One reply in the bubble; [seq] identifies it across snapshots.
@immutable
class CallOverlayReply {
  const CallOverlayReply({required this.seq, required this.text});

  final int seq;
  final String text;

  Map<String, Object?> toMessage() => {'seq': seq, 'text': text};

  static CallOverlayReply? fromMessage(Object? raw) {
    if (raw is! Map) return null;
    final seq = raw['seq'];
    final text = raw['text'];
    if (seq is! int || text is! String) return null;
    return CallOverlayReply(seq: seq, text: text);
  }

  @override
  bool operator ==(Object other) =>
      other is CallOverlayReply && other.seq == seq && other.text == text;

  @override
  int get hashCode => Object.hash(seq, text);
}

/// A full view of the call, pushed by the host.
@immutable
class CallOverlayState {
  const CallOverlayState({
    required this.session,
    required this.seq,
    required this.active,
    required this.status,
    required this.muted,
    this.reply,
    this.error,
  });

  /// Identifies one call; the view resets when it changes.
  final String session;

  /// Monotonic within [session]; the view drops older snapshots.
  final int seq;

  /// Whether the call is still running.
  final bool active;

  final CallOverlayStatus status;
  final bool muted;
  final CallOverlayReply? reply;
  final String? error;

  Map<String, Object?> toMessage() => {
    'v': callOverlayProtocolVersion,
    'type': 'state',
    'session': session,
    'seq': seq,
    'active': active,
    'status': status.name,
    'muted': muted,
    'reply': reply?.toMessage(),
    'error': error,
  };

  /// Parses a host snapshot; null for anything malformed or from another
  /// protocol version.
  static CallOverlayState? fromMessage(Object? raw) {
    if (raw is! Map) return null;
    if (raw['v'] != callOverlayProtocolVersion) return null;
    if (raw['type'] != 'state') return null;
    final session = raw['session'];
    final seq = raw['seq'];
    final active = raw['active'];
    final status = raw['status'];
    final muted = raw['muted'];
    final error = raw['error'];
    if (session is! String || seq is! int || active is! bool) return null;
    if (status is! String || muted is! bool) return null;
    if (error != null && error is! String) return null;
    final parsedStatus = CallOverlayStatus.values
        .where((value) => value.name == status)
        .firstOrNull;
    if (parsedStatus == null) return null;
    return CallOverlayState(
      session: session,
      seq: seq,
      active: active,
      status: parsedStatus,
      muted: muted,
      reply: CallOverlayReply.fromMessage(raw['reply']),
      error: error as String?,
    );
  }

  /// Whether two snapshots would render the same bubble, ignoring [seq].
  bool sameContentAs(CallOverlayState? other) =>
      other != null &&
      other.session == session &&
      other.active == active &&
      other.status == status &&
      other.muted == muted &&
      other.reply == reply &&
      other.error == error;
}

/// A message the host pushes to the bubble.
sealed class CallOverlayPush {
  const CallOverlayPush();

  Map<String, Object?> toMessage();

  static CallOverlayPush? fromMessage(Object? raw) {
    if (raw is! Map) return null;
    if (raw['v'] != callOverlayProtocolVersion) return null;
    if (raw['type'] == 'bye') {
      final session = raw['session'];
      if (session is! String) return null;
      return CallOverlayBye(session);
    }
    final state = CallOverlayState.fromMessage(raw);
    return state == null ? null : CallOverlayStatePush(state);
  }
}

/// A snapshot of the call.
final class CallOverlayStatePush extends CallOverlayPush {
  const CallOverlayStatePush(this.state);

  final CallOverlayState state;

  @override
  Map<String, Object?> toMessage() => state.toMessage();
}

/// The call is over: the view forgets everything it showed.
final class CallOverlayBye extends CallOverlayPush {
  const CallOverlayBye(this.session);

  final String session;

  @override
  Map<String, Object?> toMessage() => {
    'v': callOverlayProtocolVersion,
    'type': 'bye',
    'session': session,
  };
}

/// A message the bubble sends back to the call.
sealed class CallOverlaySignal {
  const CallOverlaySignal();

  Map<String, Object?> toMessage();

  static CallOverlaySignal? fromMessage(Object? raw) {
    if (raw is! Map) return null;
    if (raw['v'] != callOverlayProtocolVersion) return null;
    if (raw['type'] == 'hello') return const CallOverlayHello();
    if (raw['type'] != 'command') return null;
    return switch (raw['command']) {
      'toggleMute' => const CallOverlayToggleMute(),
      'openApp' => const CallOverlayOpenApp(),
      _ => null,
    };
  }
}

/// The view is up and wants the current snapshot (it may have missed pushes
/// sent before it registered its port).
final class CallOverlayHello extends CallOverlaySignal {
  const CallOverlayHello();

  @override
  Map<String, Object?> toMessage() => {
    'v': callOverlayProtocolVersion,
    'type': 'hello',
  };
}

/// The user pressed the bubble's mute control.
final class CallOverlayToggleMute extends CallOverlaySignal {
  const CallOverlayToggleMute();

  @override
  Map<String, Object?> toMessage() => {
    'v': callOverlayProtocolVersion,
    'type': 'command',
    'command': 'toggleMute',
  };
}

/// The user tapped the bubble: bring Asuna back to the front.
final class CallOverlayOpenApp extends CallOverlaySignal {
  const CallOverlayOpenApp();

  @override
  Map<String, Object?> toMessage() => {
    'v': callOverlayProtocolVersion,
    'type': 'command',
    'command': 'openApp',
  };
}
