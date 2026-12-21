// test/ui/widgets/sao_window_test.dart
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:perla/ui/theme/sao_theme.dart';
import 'package:perla/ui/widgets/hex_overlay.dart';
import 'package:perla/ui/widgets/sao_window.dart';

Widget _app(Widget child) => MaterialApp(
  theme: Sao.dark,
  home: Scaffold(body: child),
);

void main() {
  testWidgets('window centres its title, and the circular actions fire', (
    tester,
  ) async {
    var confirmed = false, cancelled = false;
    await tester.pumpWidget(
      _app(
        SaoWindow(
          title: 'LINK START',
          child: const Text('body'),
          onConfirm: () => confirmed = true,
          onCancel: () => cancelled = true,
        ),
      ),
    );
    final title = tester.widget<Text>(find.text('LINK START'));
    expect(title.textAlign, TextAlign.center);
    final confirmRing = tester.widget<Container>(
      find.byKey(const ValueKey('window-confirm')),
    );
    expect(
      (confirmRing.decoration! as BoxDecoration).border,
      Border.all(color: const Color(0xFF3278BE)),
    );
    final cancelRing = tester.widget<Container>(
      find.byKey(const ValueKey('window-cancel')),
    );
    expect(
      (cancelRing.decoration! as BoxDecoration).border,
      Border.all(color: SaoColors.dark.danger),
    );
    // The glyph is a CustomPaint with a real size, not a zero-size painter.
    expect(
      tester.getSize(
        find.descendant(
          of: find.byKey(const ValueKey('window-cancel')),
          matching: find.byType(CustomPaint),
        ),
      ),
      const Size(42, 42),
    );
    await tester.tap(find.byKey(const ValueKey('window-confirm')));
    await tester.tap(find.byKey(const ValueKey('window-cancel')));
    expect(confirmed, isTrue);
    expect(cancelled, isTrue);
  });

  testWidgets('title is uppercased and no Material icon font is used', (
    tester,
  ) async {
    await tester.pumpWidget(
      _app(
        SaoWindow(
          title: 'Link Start',
          child: const Text('body'),
          onCancel: () {},
        ),
      ),
    );
    expect(find.text('LINK START'), findsOneWidget);
    // uses-material-design is false: the X is painted, never Icons.close.
    expect(find.byType(Icon), findsNothing);
  });

  testWidgets('locked hex overlay absorbs taps', (tester) async {
    var tapped = false;
    await tester.pumpWidget(
      _app(
        HexStateOverlay(
          locked: true,
          child: GestureDetector(
            key: ValueKey('hex-child'),
            behavior: HitTestBehavior.opaque,
            onTap: () => tapped = true,
            child: const SizedBox(width: 100, height: 100),
          ),
        ),
      ),
    );
    // The child is deliberately not hit-testable while absorbed, so the
    // "would not hit test" warning is the expected outcome, not a failure.
    await tester.tap(
      find.byKey(const ValueKey('hex-child')),
      warnIfMissed: false,
    );
    expect(tapped, isFalse);
  });

  testWidgets('unlocked hex overlay passes taps through to the child', (
    tester,
  ) async {
    var tapped = false;
    await tester.pumpWidget(
      _app(
        HexStateOverlay(
          locked: false,
          child: GestureDetector(
            key: ValueKey('hex-child'),
            behavior: HitTestBehavior.opaque,
            onTap: () => tapped = true,
            child: const SizedBox(width: 100, height: 100),
          ),
        ),
      ),
    );
    await tester.tap(find.byKey(const ValueKey('hex-child')));
    expect(tapped, isTrue);
  });

  testWidgets('locked hex overlay shows the message', (tester) async {
    await tester.pumpWidget(
      _app(
        HexStateOverlay(
          locked: true,
          message: 'Tier 2 required',
          child: const SizedBox(width: 320, height: 200),
        ),
      ),
    );
    expect(find.text('TIER 2 REQUIRED'), findsOneWidget);
  });

  testWidgets(
    'showSaoWindow opens over the canvas barrier and returns a result',
    (tester) async {
      late BuildContext context;
      await tester.pumpWidget(
        MaterialApp(
          theme: Sao.dark,
          home: Builder(
            builder: (c) {
              context = c;
              return const SizedBox();
            },
          ),
        ),
      );

      final result = showSaoWindow<String>(
        context,
        title: 'Alert',
        child: Builder(
          builder: (dialogContext) => TextButton(
            onPressed: () => Navigator.of(dialogContext).pop('done'),
            child: const Text('close'),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('ALERT'), findsOneWidget);
      final barrier = tester.widget<ModalBarrier>(
        find.byWidgetPredicate((w) => w is ModalBarrier && w.color != null),
      );
      expect(barrier.color, SaoColors.dark.canvas.withValues(alpha: .7));

      await tester.tap(find.text('close'));
      await tester.pumpAndSettle();
      expect(await result, 'done');
    },
  );
}
