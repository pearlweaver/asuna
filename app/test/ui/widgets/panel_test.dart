// test/ui/widgets/panel_test.dart
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:perla/ui/theme/sao_theme.dart';
import 'package:perla/ui/widgets/panel.dart';
import 'package:perla/ui/widgets/section_label.dart';

void main() {
  testWidgets('SaoPanel is a hairline border plus glow, never elevation', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: Sao.dark,
        home: const SaoPanel(child: Text('x')),
      ),
    );
    final deco =
        tester.widget<Container>(find.byKey(const Key('sao-panel'))).decoration!
            as BoxDecoration;
    expect(deco.border, Border.all(color: SaoColors.dark.panelEdge));
    expect(deco.boxShadow!.single.blurRadius, 24);
    expect(deco.boxShadow!.single.color, SaoColors.dark.glow);
    expect(find.byType(Card), findsNothing);
    expect(
      find
          .byType(Material)
          .evaluate()
          .any((e) => (e.widget as Material).elevation > 0),
      isFalse,
    );
  });

  testWidgets('SaoSectionLabel is an uppercase muted label', (tester) async {
    await tester.pumpWidget(
      MaterialApp(theme: Sao.dark, home: const SaoSectionLabel('inventory')),
    );
    final text = tester.widget<Text>(find.text('INVENTORY'));
    expect(text.style!.color, SaoColors.dark.muted);
    expect(text.style!.letterSpacing, 0.6);
  });

  testWidgets('SaoDivider is a single hairline', (tester) async {
    await tester.pumpWidget(
      MaterialApp(theme: Sao.dark, home: const SaoDivider()),
    );
    final divider = tester.widget<Divider>(find.byType(Divider));
    expect(divider.height, 1);
    expect(divider.thickness, 1);
    expect(divider.color, SaoColors.dark.hairline);
  });
}
