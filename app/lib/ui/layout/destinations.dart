import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:perla/features/actions/actions_screen.dart';
import 'package:perla/features/chat/chat_screen.dart';
import 'package:perla/features/drive/drive_screen.dart';
import 'package:perla/features/history/history_screen.dart';
import 'package:perla/features/reminders/reminders_screen.dart';

import 'shell_controller.dart';

/// The shell's five destinations, in ring order.
///
/// The label is the uppercase title the shell header shows; the two asset
/// paths are the ring icon in its resting and selected states.
enum Destination {
  chat(
    label: 'CHAT',
    icon: 'assets/icons/chat.svg',
    iconSelected: 'assets/icons/chat_on.svg',
  ),
  drive(
    label: 'DRIVE',
    icon: 'assets/icons/drive.svg',
    iconSelected: 'assets/icons/drive_on.svg',
  ),
  history(
    label: 'HISTORY',
    icon: 'assets/icons/history.svg',
    iconSelected: 'assets/icons/history_on.svg',
  ),
  reminders(
    label: 'REMINDERS',
    icon: 'assets/icons/reminders.svg',
    iconSelected: 'assets/icons/reminders_on.svg',
  ),
  actions(
    label: 'ACTIONS',
    icon: 'assets/icons/actions.svg',
    iconSelected: 'assets/icons/actions_on.svg',
  );

  const Destination({
    required this.label,
    required this.icon,
    required this.iconSelected,
  });

  final String label;
  final String icon;
  final String iconSelected;
}

/// The one visible destination panel, hosted by both shells.
///
/// An [IndexedStack] keeps every screen's state alive while only the selected
/// one is onstage. The two cross-destination effects the actions screen needs
/// are wired here, where navigation and the chat view live: opening reminders
/// is a destination switch, and clearing the chat view remounts the chat
/// screen under a fresh key (the transcript itself belongs to the chat
/// controller, not to this shell).
class DestinationHost extends ConsumerStatefulWidget {
  const DestinationHost({super.key});

  @override
  ConsumerState<DestinationHost> createState() => _DestinationHostState();
}

class _DestinationHostState extends ConsumerState<DestinationHost> {
  /// Bumped to reset the chat screen's local view.
  int _chatEpoch = 0;

  @override
  Widget build(BuildContext context) {
    final destination = ref.watch(shellControllerProvider).destination;

    return IndexedStack(
      index: destination.index,
      sizing: StackFit.expand,
      children: [
        KeyedSubtree(
          key: ValueKey('chat-view-$_chatEpoch'),
          child: const ChatScreen(),
        ),
        const DriveScreen(),
        const HistoryScreen(),
        const RemindersScreen(),
        ActionsScreen(
          onOpenReminders: () => ref
              .read(shellControllerProvider.notifier)
              .select(Destination.reminders),
          onClearChat: () => setState(() => _chatEpoch++),
        ),
      ],
    );
  }
}
