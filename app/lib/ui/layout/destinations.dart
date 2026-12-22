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
