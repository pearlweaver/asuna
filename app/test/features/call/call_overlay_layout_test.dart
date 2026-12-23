import 'package:flutter_test/flutter_test.dart';
import 'package:asuna/features/call/overlay/call_overlay_layout.dart';

void main() {
  group('CallOverlayLayout', () {
    test('the bubble is capped at 70% of the screen width', () {
      expect(CallOverlayLayout.bubbleMaxWidth(400), closeTo(280, .001));
      expect(CallOverlayLayout.bubbleMaxWidth(800), closeTo(560, .001));
    });

    test('the bubble keeps a usable minimum on tiny screens', () {
      expect(CallOverlayLayout.bubbleMaxWidth(100), 120);
    });

    test('the bubble window fits the bubble, head and padding', () {
      final width = CallOverlayLayout.bubbleWindowWidth(400);
      expect(
        width,
        (CallOverlayLayout.bubbleMaxWidth(400) +
                CallOverlayLayout.headSize +
                CallOverlayLayout.gap +
                CallOverlayLayout.padding * 2)
            .round(),
      );
      expect(width, lessThanOrEqualTo(400 - 8));
    });

    test('the bubble window never exceeds a narrow screen', () {
      expect(
        CallOverlayLayout.bubbleWindowWidth(320),
        lessThanOrEqualTo(320 - 8),
      );
    });

    test('the bubble height holds four lines but is capped on short screens', () {
      final tall = CallOverlayLayout.bubbleWindowHeight(800);
      final short = CallOverlayLayout.bubbleWindowHeight(200);
      expect(tall, greaterThan(CallOverlayLayout.headOnlyHeight));
      expect(short, lessThan(tall));
      expect(short, lessThanOrEqualTo((200 * 0.4).round()));
    });
  });
}
