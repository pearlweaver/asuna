import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:perla/data/queue/send_queue.dart';
import 'package:perla/features/chat/chat_controller.dart';
import 'package:perla/features/chat/chat_screen.dart';
import 'package:perla/features/chat/widgets/prompt_window.dart';
import 'package:perla/features/drive/drive_screen.dart';
import 'package:perla/features/settings/settings_screen.dart';
import 'package:perla/ui/layout/destinations.dart';
import 'package:perla/ui/layout/shell.dart';
import 'package:perla/ui/layout/shell_controller.dart';

import '../../helpers/app_harness.dart';

void main() {
  /// Pumps the shell at [size]; the view size is restored after the test.
  Future<void> pumpShell(
    WidgetTester tester, {
    required Size size,
    HarnessChatController? chat,
    bool isDesktop = true,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(appWithFakes(chat: chat, isDesktop: isDesktop));
    await tester.pump();
  }

  testWidgets('wide layouts show the vertical ring rail', (tester) async {
    await pumpShell(tester, size: const Size(1400, 900));

    expect(find.byKey(const ValueKey('ring-rail-vertical')), findsOneWidget);
    expect(find.byKey(const ValueKey('ring-bar-horizontal')), findsNothing);
  });

  testWidgets('narrow layouts show the bottom ring bar and one panel at a '
      'time', (tester) async {
    await pumpShell(tester, size: const Size(400, 800), isDesktop: false);

    expect(find.byKey(const ValueKey('ring-bar-horizontal')), findsOneWidget);
    expect(find.byKey(const ValueKey('ring-rail-vertical')), findsNothing);
    expect(find.byType(ChatScreen), findsOneWidget);
    expect(find.byType(DriveScreen), findsNothing);

    await tester.tap(find.byKey(const ValueKey('ring-1')));
    await tester.pump();

    expect(find.text('DRIVE'), findsOneWidget);
    expect(find.byType(DriveScreen), findsOneWidget);
    expect(find.byType(ChatScreen), findsNothing);
  });

  testWidgets('the prompt window is global: it shows over the drive '
      'destination', (tester) async {
    final chat = HarnessChatController();
    await pumpShell(
      tester,
      size: const Size(400, 800),
      chat: chat,
      isDesktop: false,
    );
    await tester.tap(find.byKey(const ValueKey('ring-1')));
    await tester.pump();
    expect(find.byType(PromptWindow), findsNothing);

    chat.emit(
      ChatState(
        prompt: ConfirmPrompt(
          itemId: 'item-1',
          text: 'Run the action?',
          tier: 1,
        ),
      ),
    );
    await tester.pump();

    expect(find.byType(PromptWindow), findsOneWidget);
    expect(find.text('CONFIRM'), findsOneWidget);
    expect(find.text('Run the action?'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('window-confirm')));
    await tester.pump();
    expect(chat.confirms, [true]);
  });

  testWidgets('the footer tier switcher changes the send tier', (tester) async {
    final chat = HarnessChatController();
    await pumpShell(tester, size: const Size(1400, 900), chat: chat);
    final container = ProviderScope.containerOf(
      tester.element(find.byType(Shell)),
    );
    expect(container.read(selectedTierProvider), 1);

    await tester.tap(find.byKey(const ValueKey('tier-row-2')));
    await tester.pump();
    expect(container.read(selectedTierProvider), 2);

    // The chat surface reads the same tier: a send goes out on tier 2.
    await tester.enterText(
      find.byKey(const ValueKey('composer-input')),
      'to tier two',
    );
    await tester.tap(find.byKey(const ValueKey('composer-send')));
    await tester.pump();
    expect(chat.sent.single.tier, 2);

    // The chat screen's own tabs write that same source of truth.
    await tester.tap(find.byKey(const ValueKey('tier-tab-1')));
    await tester.pump();
    expect(container.read(selectedTierProvider), 1);
  });

  testWidgets('the settings ring opens the settings overlay and the close '
      'ring dismisses it', (tester) async {
    await pumpShell(tester, size: const Size(1400, 900));
    expect(find.byType(SettingsScreen), findsNothing);

    await tester.tap(find.byKey(const ValueKey('settings-ring')));
    await tester.pumpAndSettle();
    expect(find.byType(SettingsScreen), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('settings-close')));
    await tester.pumpAndSettle();
    expect(find.byType(SettingsScreen), findsNothing);
  });

  test('destinations expose uppercase labels and ring assets', () {
    expect(Destination.chat.label, 'CHAT');
    expect(Destination.drive.label, 'DRIVE');
    expect(Destination.history.label, 'HISTORY');
    expect(Destination.reminders.label, 'REMINDERS');
    expect(Destination.actions.label, 'ACTIONS');
    for (final destination in Destination.values) {
      expect(destination.icon, startsWith('assets/icons/'));
      expect(destination.iconSelected, startsWith('assets/icons/'));
    }
  });
}
