import 'dart:math' as math;

/// Sizes of the floating call overlay, in logical pixels (Android dp).
///
/// The overlay is a real Android window, not a Flutter overlay: every point
/// inside its rectangle consumes touches, including transparent space. So the
/// window is kept as small as its content allows and resized when the reply
/// bubble appears or fades - the chat head alone must not block a quarter of
/// the other app's screen.
///
/// Pure math, no Flutter: the host (which opens the window) and the overlay
/// isolate (which resizes it) share these numbers, and they are unit tested.
class CallOverlayLayout {
  const CallOverlayLayout._();

  /// Diameter of the circular chat head.
  static const double headSize = 64;

  /// Gap between the speech bubble and the head.
  static const double gap = 8;

  /// Padding around the whole overlay content.
  static const double padding = 8;

  /// Height of the status/mute row under the head.
  static const double statusHeight = 30;

  /// The mute button's touch target.
  static const double muteSize = 32;

  /// The window while no reply is showing: head, status and mute only.
  static const int headOnlyWidth = 136;
  static const int headOnlyHeight = 124;

  /// The speech bubble never takes more than this share of the screen.
  static const double bubbleShare = 0.7;

  /// The reply text's width cap: ~70% of the screen, never under 120 dp.
  static double bubbleMaxWidth(double screenWidth) =>
      math.max(120, screenWidth * bubbleShare);

  /// The window width while a reply is showing: the bubble at its cap plus
  /// the head, gap and padding, clamped to the screen.
  static int bubbleWindowWidth(double screenWidth) => math.min(
    screenWidth.round() - 8,
    (bubbleMaxWidth(screenWidth) + headSize + gap + padding * 2).round(),
  );

  /// The window height while a reply is showing: four lines of reply text
  /// over the status row, capped so the bubble never covers the screen.
  static int bubbleWindowHeight(double screenHeight) {
    const fourLines = 4 * 18 + 20; // 13 px text at 1.35 plus bubble padding
    final content =
        padding * 2 + statusHeight + 4 + math.max(headSize, fourLines);
    return math.min(content.round(), (screenHeight * 0.4).round());
  }
}
