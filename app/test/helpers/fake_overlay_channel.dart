import 'dart:async';

import 'package:asuna/features/call/overlay/call_overlay_channel.dart';

/// A [CallOverlayChannel] with no isolate behind it: it records what the code
/// under test sends and lets the test deliver what the peer would have sent.
class FakeOverlayChannel implements CallOverlayChannel {
  final List<Map<String, Object?>> sent = [];
  final StreamController<Map<String, Object?>> _incoming =
      StreamController.broadcast();
  bool closed = false;

  @override
  void send(Map<String, Object?> message) {
    if (closed) return;
    sent.add(message);
  }

  @override
  Stream<Map<String, Object?>> get messages => _incoming.stream;

  @override
  void close() {
    closed = true;
    unawaited(_incoming.close());
  }

  /// Delivers a message as if the peer had sent it.
  void deliver(Map<String, Object?> message) => _incoming.add(message);
}
