import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:asuna/features/call/overlay/call_overlay_permission_card.dart';
import 'package:asuna/ui/theme/sao_theme.dart';

Widget _card(Future<void> Function() onEnable) => MaterialApp(
  theme: Sao.dark,
  home: Scaffold(body: CallOverlayPermissionCard(onEnable: onEnable)),
);

void main() {
  testWidgets('the card explains the permission and offers to enable it', (
    tester,
  ) async {
    var enabled = 0;
    await tester.pumpWidget(_card(() async => enabled++));

    expect(
      find.textContaining('display over other apps'),
      findsOneWidget,
      reason: 'the in-app explanation names the Android permission',
    );
    expect(find.textContaining('nothing is drawn'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('call-overlay-enable')));
    await tester.pump();
    expect(enabled, 1);
  });
}
