import 'dart:async';

import 'package:flutter/foundation.dart';

import 'call_overlay_channel.dart';
import 'call_overlay_protocol.dart';

/// The bubble side of the channel: the display model the widget renders.
///
/// It owns no call state - only what has been shown (the last reply's seq and
/// whether its bubble is still visible). Every user action becomes a
/// [CallOverlaySignal] and nothing else; the mute button does not flip a local
/// flag, it waits for the host's next snapshot, so the bubble can never
/// disagree with the controller.
class CallOverlayViewController extends ChangeNotifier {
  CallOverlayViewController({
    required this.channel,
    this.replyTtl = const Duration(seconds: 10),
  });

  final CallOverlayChannel channel;

  /// How long a reply stays in the bubble before it fades.
  final Duration replyTtl;

  CallOverlayState? _state;
  CallOverlayState? get state => _state;

  bool _replyVisible = false;

  /// Whether the reply bubble is showing (the widget fades it out when not).
  bool get replyVisible => _replyVisible;

  int? _shownReplySeq;
  Timer? _fadeTimer;
  StreamSubscription<Map<String, Object?>>? _messages;

  /// Starts listening and announces the view: pushes sent before its port
  /// existed were dropped, `hello` makes the host resend the snapshot.
  void start() {
    _messages ??= channel.messages.listen(_onMessage);
    channel.send(const CallOverlayHello().toMessage());
  }

  void _onMessage(Map<String, Object?> message) {
    switch (CallOverlayPush.fromMessage(message)) {
      case CallOverlayStatePush(:final state):
        _apply(state);
      case CallOverlayBye():
        _state = null;
        _shownReplySeq = null;
        _hideReply();
        notifyListeners();
      case null:
        break;
    }
  }

  void _apply(CallOverlayState next) {
    final current = _state;
    final newSession = current == null || current.session != next.session;
    if (!newSession && next.seq <= current.seq) return; // stale or duplicate
    if (newSession) {
      _shownReplySeq = null;
      _hideReply();
    }
    _state = next;

    final reply = next.reply;
    if (reply != null && reply.seq != _shownReplySeq) {
      _shownReplySeq = reply.seq;
      _replyVisible = true;
      _restartFade();
    }
    if (!next.active || next.status == CallOverlayStatus.ended) {
      _hideReply();
    }
    notifyListeners();
  }

  void _restartFade() {
    _fadeTimer?.cancel();
    _fadeTimer = Timer(replyTtl, () {
      _replyVisible = false;
      notifyListeners();
    });
  }

  void _hideReply() {
    _fadeTimer?.cancel();
    _fadeTimer = null;
    _replyVisible = false;
  }

  /// The user tapped the bubble away.
  void dismissReply() {
    if (!_replyVisible) return;
    _hideReply();
    notifyListeners();
  }

  /// Asks the call to mute or unmute; the new state comes back as a push.
  void toggleMute() => channel.send(const CallOverlayToggleMute().toMessage());

  /// Brings Asuna back to the front.
  void openApp() => channel.send(const CallOverlayOpenApp().toMessage());

  @override
  void dispose() {
    _fadeTimer?.cancel();
    unawaited(_messages?.cancel());
    super.dispose();
  }
}
