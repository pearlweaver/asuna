import 'dart:async';
import 'dart:isolate';
import 'dart:ui' show IsolateNameServer;

import 'call_overlay_protocol.dart';

/// One duplex message pipe between the call's isolate and the bubble's.
///
/// A seam so both ends can be tested without engines or ports: the real
/// implementation is [IsolateOverlayChannel], tests use a fake pair.
abstract interface class CallOverlayChannel {
  /// Sends one protocol message to the peer, if it is registered.
  void send(Map<String, Object?> message);

  /// Messages arriving from the peer.
  Stream<Map<String, Object?>> get messages;

  /// Unregisters this end; idempotent.
  void close();
}

/// [CallOverlayChannel] over two named isolate ports.
///
/// The overlay runs in a second Flutter engine of the same process, so
/// [IsolateNameServer] (process-wide, no plugin channel) is the smallest
/// transport that reaches it: the host registers [CallOverlayPorts.host], the
/// view registers [CallOverlayPorts.view], and each sends maps to the other's
/// port. Messages are dropped when the peer is not registered yet - the
/// protocol's `hello` covers that race.
class IsolateOverlayChannel implements CallOverlayChannel {
  IsolateOverlayChannel._(this._name, this._peerName)
    : _port = RawReceivePort() {
    _port.handler = _onMessage;
    // A previous engine may have left its mapping behind (the overlay engine
    // outlives individual calls): replace it instead of failing to register.
    IsolateNameServer.removePortNameMapping(_name);
    IsolateNameServer.registerPortWithName(_port.sendPort, _name);
  }

  /// The channel for the call's main isolate.
  factory IsolateOverlayChannel.openHost() =>
      IsolateOverlayChannel._(CallOverlayPorts.host, CallOverlayPorts.view);

  /// The channel for the overlay engine's isolate.
  factory IsolateOverlayChannel.openView() =>
      IsolateOverlayChannel._(CallOverlayPorts.view, CallOverlayPorts.host);

  final String _name;
  final String _peerName;
  final RawReceivePort _port;
  final StreamController<Map<String, Object?>> _messages =
      StreamController.broadcast();
  bool _closed = false;

  void _onMessage(Object? raw) {
    if (raw is Map) _messages.add(Map<String, Object?>.from(raw));
  }

  @override
  void send(Map<String, Object?> message) {
    if (_closed) return;
    IsolateNameServer.lookupPortByName(_peerName)?.send(message);
  }

  @override
  Stream<Map<String, Object?>> get messages => _messages.stream;

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    IsolateNameServer.removePortNameMapping(_name);
    _port.close();
    unawaited(_messages.close());
  }
}
