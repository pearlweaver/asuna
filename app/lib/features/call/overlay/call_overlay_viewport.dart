import 'package:flutter/foundation.dart';
import 'package:flutter_overlay_window/flutter_overlay_window.dart';

/// The overlay window's size, as the bubble sees it.
@immutable
class OverlayScreenSize {
  const OverlayScreenSize(this.width, this.height);

  final double width;
  final double height;
}

/// The bubble's handle on its own Android window.
///
/// A seam for the same reason as [CallOverlayWindow] on the host side: the
/// widget tests drive a fake and assert the window shrinks to the chat head
/// when the reply fades and grows back for the next one.
abstract interface class OverlayViewport {
  /// The full screen in dp (the window is only a part of it).
  Future<OverlayScreenSize> screenSize();

  /// Resizes the window; dragging stays enabled.
  Future<void> resize({required int width, required int height});
}

/// [OverlayViewport] backed by `flutter_overlay_window`.
class PluginOverlayViewport implements OverlayViewport {
  const PluginOverlayViewport();

  /// A phone-sized fallback when the service is not up yet and the plugin
  /// cannot answer: the bubble is then simply a little conservative.
  static const OverlayScreenSize fallback = OverlayScreenSize(360, 640);

  @override
  Future<OverlayScreenSize> screenSize() async {
    try {
      final size = await FlutterOverlayWindow.getScreenSize();
      if (size.x > 0 && size.y > 0) return OverlayScreenSize(size.x, size.y);
    } on Object catch (error) {
      debugPrint('[call/overlay] screen size unavailable: $error');
    }
    return fallback;
  }

  @override
  Future<void> resize({required int width, required int height}) async {
    try {
      await FlutterOverlayWindow.resizeOverlay(width, height, true);
    } on Object catch (error) {
      debugPrint('[call/overlay] could not resize the bubble: $error');
    }
  }
}
