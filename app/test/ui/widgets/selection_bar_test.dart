// test/ui/widgets/selection_bar_test.dart
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:perla/ui/theme/sao_theme.dart';
import 'package:perla/ui/widgets/selection_bar.dart';

Widget _app(Widget child) => MaterialApp(
  theme: Sao.dark,
  home: Scaffold(body: child),
);

void main() {
  test('triangle points left, centered on the row', () {
    const row = Rect.fromLTWH(100, 40, 200, 32);
    final p = triangleConnectorPath(rowRect: row);
    expect(p.getBounds(), const Rect.fromLTRB(86, 49, 100, 63));
  });

  test('triangle honors custom base width and half height', () {
    const row = Rect.fromLTWH(100, 40, 200, 32);
    final p = triangleConnectorPath(rowRect: row, baseWidth: 20, halfHeight: 5);
    expect(p.getBounds(), const Rect.fromLTRB(80, 51, 100, 61));
  });

  testWidgets('selected row is solid amber with dark text and a connector', (
    tester,
  ) async {
    await tester.pumpWidget(
      _app(
        SaoSelectionRow(
          label: 'Chat',
          selected: true,
          onTap: () {},
          showConnector: true,
        ),
      ),
    );
    expect(
      tester.widget<Text>(find.text('Chat')).style!.color,
      SaoColors.dark.onSelection,
    );
    expect(find.byKey(const ValueKey('selection-connector')), findsOneWidget);
  });

  testWidgets('unselected row is transparent with a bottom hairline', (
    tester,
  ) async {
    await tester.pumpWidget(_app(SaoSelectionRow(label: 'Chat', onTap: () {})));
    final deco =
        tester
                .widget<Container>(find.byKey(const ValueKey('selection-row')))
                .decoration!
            as BoxDecoration;
    expect(deco.color, Colors.transparent);
    expect(
      deco.border,
      Border(bottom: BorderSide(color: SaoColors.dark.hairline)),
    );
    expect(find.byKey(const ValueKey('selection-connector')), findsNothing);
  });

  testWidgets('tapping the row invokes onTap', (tester) async {
    var taps = 0;
    await tester.pumpWidget(
      _app(SaoSelectionRow(label: 'Chat', onTap: () => taps++)),
    );
    await tester.tap(find.text('Chat'));
    expect(taps, 1);
  });

  testWidgets('trailing widget is right-aligned after the label', (
    tester,
  ) async {
    await tester.pumpWidget(
      _app(
        SaoSelectionRow(
          label: 'TTS autoplay',
          trailing: const Text('ON'),
          onTap: () {},
        ),
      ),
    );
    expect(find.text('ON'), findsOneWidget);
    expect(
      tester.getTopLeft(find.text('ON')).dx,
      greaterThan(tester.getTopRight(find.text('TTS autoplay')).dx),
    );
  });

  testWidgets('connector is vertically centered on the row', (tester) async {
    await tester.pumpWidget(
      _app(
        SaoSelectionRow(
          label: 'Chat',
          leading: const SizedBox(height: 40),
          selected: true,
          showConnector: true,
        ),
      ),
    );
    final connector = tester.getCenter(
      find.byKey(const ValueKey('selection-connector')),
    );
    final row = tester.getCenter(find.byKey(const ValueKey('selection-row')));
    expect(connector.dy, row.dy);
  });
}
