import 'dart:async';

import 'package:flutter/foundation.dart';

import '../call_controller.dart';
import 'call_overlay_channel.dart';
import 'call_overlay_projection.dart';
import 'call_overlay_protocol.dart';

/// The call's [CallState] as the overlay's phase.
CallOverlayPhase callOverlayPhaseFor(CallState state) => switch (state) {
  CallState.idle => CallOverlayPhase.idle,
  CallState.listening => CallOverlayPhase.listening,
  CallState.thinking => CallOverlayPhase.thinking,
  CallState.speaking => CallOverlayPhase.speaking,
  CallState.pausedElevation => CallOverlayPhase.paused,
  CallState.error => CallOverlayPhase.error,
  CallState.ended => CallOverlayPhase.ended,
};

/// The call side of the floating bubble: keeps [CallController] the single
/// source of truth and the overlay a mere view of it.
///
/// Every controller notification is projected to a full snapshot and pushed
/// over the one channel (deduplicated by [CallOverlayProjection]); every
/// command from the bubble is applied to the controller through the injected
/// callbacks, and the resulting notification pushes the new state back. The
/// host never reads state from the overlay, so a lost or stale message can
/// only delay the display, never change the call.
class CallOverlayHost {
  CallOverlayHost({
    required this.channel,
    required this._call,
    required this._snapshot,
    required this._onToggleMute,
    required this._onOpenApp,
    required String session,
  }) : _projection = CallOverlayProjection(session: session);

  final CallOverlayChannel channel;
  final Listenable _call;
  final CallOverlaySnapshot Function() _snapshot;
  final Future<void> Function() _onToggleMute;
  final Future<void> Function() _onOpenApp;
  final CallOverlayProjection _projection;

  StreamSubscription<Map<String, Object?>>? _messages;
  bool _started = false;

  String get session => _projection.session;

  /// Starts listening to the call and sends the first snapshot.
  void start() {
    if (_started) return;
    _started = true;
    _messages = channel.messages.listen(_onMessage);
    _call.addListener(_onCallChanged);
    _push();
  }

  /// Stops the host and closes the channel; the bubble keeps its last frame
  /// until the window is closed.
  void stop() {
    if (!_started) return;
    _started = false;
    _call.removeListener(_onCallChanged);
    unawaited(_messages?.cancel());
    _messages = null;
    channel.send(CallOverlayBye(session).toMessage());
    channel.close();
  }

  void _onCallChanged() => _push();

  void _push() {
    final next = _projection.project(_snapshot());
    if (next != null) channel.send(next.toMessage());
  }

  /// Re-sends the last snapshot even when unchanged: the view asked because
  /// it may have registered its port after the earlier pushes.
  void _resend() {
    final last = _projection.last;
    if (last != null) channel.send(last.toMessage());
  }

  void _onMessage(Map<String, Object?> message) {
    final signal = CallOverlaySignal.fromMessage(message);
    switch (signal) {
      case CallOverlayHello():
        _resend();
      case CallOverlayToggleMute():
        unawaited(_onToggleMute());
      case CallOverlayOpenApp():
        unawaited(_onOpenApp());
      case null:
        break;
    }
  }
}
