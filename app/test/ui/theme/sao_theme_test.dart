// test/ui/theme/sao_theme_test.dart
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:perla/ui/theme/sao_theme.dart';

void main() {
  test('light tokens match the reference pack', () {
    expect(SaoColors.light.canvas, const Color(0xFFFBFBFB));
    expect(SaoColors.light.selection, const Color(0xFFEBA601));
    expect(
      SaoColors.light.onSelection,
      const Color(0xFF2A2A2A),
    ); // 6.83:1, not white
    expect(
      SaoColors.light.muted,
      const Color(0xFF6E7276),
    ); // 4.69:1, not #808486
  });
  test('dark tokens match the reference pack', () {
    expect(SaoColors.dark.canvas, const Color(0xFF0E1626));
    expect(SaoColors.dark.panel, const Color(0xFF16223A));
  });
  test('theme has no splash, zero radius inputs, SAOUI font', () {
    final t = Sao.light;
    expect(t.splashFactory, NoSplash.splashFactory);
    final border = t.inputDecorationTheme.border! as OutlineInputBorder;
    expect(border.borderRadius, BorderRadius.zero);
    expect(t.textTheme.bodyMedium!.fontFamily, 'SAOUI');
    expect(t.scaffoldBackgroundColor, SaoColors.light.canvas);
  });
}
