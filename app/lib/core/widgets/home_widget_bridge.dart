import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Pushes what the home-screen widget shows: the daemon status and the last
/// reply.
///
/// A seam, so the chat controller and the root are tested without a platform
/// channel; Android is the only platform with a widget.
abstract class HomeWidgetPublisher {
  Future<void> publish({String? status, String? lastReply});
}

/// [HomeWidgetPublisher] over the `asuna/widget` method channel, answered by
/// WidgetBridge on the Android side.
class MethodChannelHomeWidgetPublisher implements HomeWidgetPublisher {
  static const MethodChannel channel = MethodChannel('asuna/widget');

  @override
  Future<void> publish({String? status, String? lastReply}) async {
    if (status == null && lastReply == null) return;
    try {
      await channel.invokeMethod<void>('publish', {
        'status': ?status,
        'lastReply': ?lastReply,
      });
    } catch (_) {
      // Widgets are decoration: a missing bridge or host must never affect
      // the conversation.
    }
  }
}

/// The no-op publisher for platforms without a home-screen widget (Linux).
class UnsupportedHomeWidgetPublisher implements HomeWidgetPublisher {
  const UnsupportedHomeWidgetPublisher();

  @override
  Future<void> publish({String? status, String? lastReply}) async {}
}

/// The platform's widget publisher.
final homeWidgetPublisherProvider = Provider<HomeWidgetPublisher>(
  (ref) => Platform.isAndroid
      ? MethodChannelHomeWidgetPublisher()
      : const UnsupportedHomeWidgetPublisher(),
);
