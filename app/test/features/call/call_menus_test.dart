// The call's floating Emotes / Reactions menu: contents, picking, and the
// empty case (avatar not ready, daemon unreachable).
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:asuna/features/call/call_menus.dart';
import 'package:asuna/ui/theme/sao_theme.dart';

Widget _wrap(Widget child) =>
    MaterialApp(theme: Sao.dark, home: Scaffold(body: child));

void main() {
  testWidgets('lists every item and reports the pick', (tester) async {
    final picked = <String>[];
    await tester.pumpWidget(
      _wrap(
        CallMenuSheet(
          title: 'Emotes',
          items: const ['wave', 'nod', 'bow'],
          emptyLabel: 'none',
          onSelected: picked.add,
        ),
      ),
    );
    expect(find.byKey(const ValueKey('call-menu-Emotes')), findsOneWidget);
    for (final item in ['wave', 'nod', 'bow']) {
      expect(find.byKey(ValueKey('call-menu-item-$item')), findsOneWidget);
    }
    await tester.tap(find.byKey(const ValueKey('call-menu-item-nod')));
    expect(picked, ['nod']);
  });

  testWidgets('an empty list shows the reason instead', (tester) async {
    await tester.pumpWidget(
      _wrap(
        CallMenuSheet(
          title: 'Reactions',
          items: const [],
          emptyLabel: 'Reactions unavailable',
          onSelected: (_) {},
        ),
      ),
    );
    expect(find.byKey(const ValueKey('call-menu-empty')), findsOneWidget);
    expect(find.text('Reactions unavailable'), findsOneWidget);
    expect(find.byKey(const ValueKey('call-menu-item-greeting')), findsNothing);
  });

  testWidgets('the close action dismisses the sheet route', (tester) async {
    await tester.pumpWidget(
      _wrap(
        Builder(
          builder: (context) => TextButton(
            onPressed: () => showCallMenu(
              context,
              title: 'Emotes',
              items: const ['wave'],
              emptyLabel: 'none',
              onSelected: (_) {},
            ),
            child: const Text('open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('call-menu-Emotes')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('call-menu-close')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('call-menu-Emotes')), findsNothing);
  });

  testWidgets('picking an item runs the action and dismisses the menu',
      (tester) async {
    final picked = <String>[];
    await tester.pumpWidget(
      _wrap(
        Builder(
          builder: (context) => TextButton(
            onPressed: () => showCallMenu(
              context,
              title: 'Reactions',
              items: const ['greeting'],
              emptyLabel: 'none',
              onSelected: picked.add,
            ),
            child: const Text('open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('call-menu-item-greeting')));
    await tester.pumpAndSettle();
    expect(picked, ['greeting']);
    expect(find.byKey(const ValueKey('call-menu-Reactions')), findsNothing);
  });
}
