// test/ui/widgets/life_gauge_test.dart
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:perla/ui/theme/sao_theme.dart';
import 'package:perla/ui/widgets/life_gauge.dart';
import 'package:perla/ui/widgets/tech_circle.dart';

void main() {
  test('gauge is yellow while healthy and magenta when low', () {
    expect(gaugeColorFor(0.8, SaoColors.dark), SaoColors.dark.gaugeFull);
    expect(gaugeColorFor(0.2, SaoColors.dark), SaoColors.dark.gaugeEmpty);
  });
  testWidgets('tech circle rotation advances with the animation', (
    tester,
  ) async {
    final controller = AnimationController(
      vsync: const TestVSync(),
      duration: const Duration(seconds: 4),
    );
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Center(child: TechCircle(rotation: controller)),
      ),
    );
    controller.value = 0.25;
    await tester.pump();
    expect(
      tester
          .widget<RotationTransition>(find.byType(RotationTransition))
          .turns
          .value,
      closeTo(0.25, 1e-9),
    );
  });
}
