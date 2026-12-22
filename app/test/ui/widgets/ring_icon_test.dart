// test/ui/widgets/ring_icon_test.dart
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:perla/core/audio/sfx.dart';
import 'package:perla/ui/theme/sao_theme.dart';
import 'package:perla/ui/widgets/ring_icon.dart';

class _RecordingSfx implements SfxPlayer {
  int clicks = 0;

  @override
  Future<void> click() async => clicks++;
}

void main() {
  testWidgets('tapping a ring plays the UI click', (tester) async {
    final original = Sfx.instance;
    final recording = _RecordingSfx();
    Sfx.instance = recording;
    addTearDown(() => Sfx.instance = original);

    await tester.pumpWidget(
      MaterialApp(
        theme: Sao.dark,
        home: Scaffold(
          body: RingIconButton(
            asset: 'assets/icons/chat.svg',
            selected: false,
            onTap: () {},
          ),
        ),
      ),
    );
    await tester.tap(find.byType(RingIconButton));

    expect(recording.clicks, 1);
  });

  testWidgets('selected ring is filled amber, others are 1px hairline rings', (
    tester,
  ) async {
    var tapped = -1;
    await tester.pumpWidget(
      MaterialApp(
        theme: Sao.dark,
        home: Scaffold(
          body: RingIconColumn(
            assets: const ['assets/icons/chat.svg', 'assets/icons/drive.svg'],
            selectedIndex: 0,
            onSelected: (i) => tapped = i,
          ),
        ),
      ),
    );
    final selected = tester.widget<Container>(
      find.byKey(const ValueKey('ring-0')),
    );
    expect(
      (selected.decoration! as BoxDecoration).color,
      SaoColors.dark.selection,
    );
    final other = tester.widget<Container>(
      find.byKey(const ValueKey('ring-1')),
    );
    expect((other.decoration! as BoxDecoration).color, Colors.transparent);
    await tester.tap(find.byKey(const ValueKey('ring-1')));
    expect(tapped, 1);
  });
}
