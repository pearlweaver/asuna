import 'package:flutter/material.dart';

import 'package:perla/ui/theme/sao_theme.dart';
import 'package:perla/ui/widgets/sao_window.dart';
import 'package:perla/ui/widgets/selection_bar.dart';

/// One row of the drive item menu.
enum DriveAction { view, download, addToChat, copy, move, delete, restore }

/// The per-item menu of the drive browser.
///
/// File-only actions are omitted for folders; a trashed item offers
/// [DriveAction.restore] instead of [DriveAction.delete]. While offline every
/// row keeps its place but loses its tap (a truly disabled affordance, not
/// just a muted look). Picking a row pops the window with its [DriveAction].
class DriveActionsWindow extends StatelessWidget {
  const DriveActionsWindow({
    super.key,
    required this.name,
    required this.isDir,
    required this.online,
    this.trashed = false,
  });

  /// The entry's name, shown as the window title.
  final String name;

  final bool isDir;

  /// Whether the daemon is reachable; false disables every row.
  final bool online;

  /// Whether the entry is known to sit in the daemon's trash.
  final bool trashed;

  @override
  Widget build(BuildContext context) {
    void choose(DriveAction action) => Navigator.of(context).pop(action);
    VoidCallback? enabled(DriveAction action) =>
        online ? () => choose(action) : null;

    return SaoWindow(
      title: name,
      child: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (trashed)
              // Everything else would fail on a path that no longer exists.
              SaoSelectionRow(
                key: const ValueKey('drive-action-restore'),
                label: 'RESTORE',
                onTap: enabled(DriveAction.restore),
              )
            else ...[
              if (!isDir) ...[
                SaoSelectionRow(
                  key: const ValueKey('drive-action-view'),
                  label: 'VIEW',
                  onTap: enabled(DriveAction.view),
                ),
                SaoSelectionRow(
                  key: const ValueKey('drive-action-download'),
                  label: 'DOWNLOAD',
                  onTap: enabled(DriveAction.download),
                ),
                SaoSelectionRow(
                  key: const ValueKey('drive-action-add-to-chat'),
                  label: 'ADD TO CHAT',
                  onTap: enabled(DriveAction.addToChat),
                ),
              ],
              SaoSelectionRow(
                key: const ValueKey('drive-action-copy'),
                label: 'COPY',
                onTap: enabled(DriveAction.copy),
              ),
              SaoSelectionRow(
                key: const ValueKey('drive-action-move'),
                label: 'MOVE',
                onTap: enabled(DriveAction.move),
              ),
              SaoSelectionRow(
                key: const ValueKey('drive-action-delete'),
                label: 'DELETE',
                onTap: enabled(DriveAction.delete),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Shows [DriveActionsWindow] over the SAO barrier; resolves with the chosen
/// action, or null when the barrier dismisses it.
Future<DriveAction?> showDriveActions(
  BuildContext context, {
  required String name,
  required bool isDir,
  required bool online,
  bool trashed = false,
}) {
  final sao = context.sao;
  return showGeneralDialog<DriveAction>(
    context: context,
    barrierDismissible: true,
    barrierLabel: 'Dismiss',
    barrierColor: sao.canvas.withValues(alpha: .7),
    transitionDuration: const Duration(milliseconds: 160),
    pageBuilder: (dialogContext, animation, secondaryAnimation) => SafeArea(
      child: Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 480),
            child: Material(
              type: MaterialType.transparency,
              child: DriveActionsWindow(
                name: name,
                isDir: isDir,
                online: online,
                trashed: trashed,
              ),
            ),
          ),
        ),
      ),
    ),
    transitionBuilder: (context, animation, secondaryAnimation, child) {
      final curved = CurvedAnimation(parent: animation, curve: Curves.easeOut);
      return FadeTransition(opacity: curved, child: child);
    },
  );
}
