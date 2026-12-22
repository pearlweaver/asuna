import 'package:flutter/material.dart';

import 'package:asuna/features/settings/settings_screen.dart';
import 'package:asuna/ui/theme/sao_theme.dart';
import 'package:asuna/ui/widgets/close_ring.dart';
import 'package:asuna/ui/widgets/section_label.dart';

/// The settings surface in a panel of its own, with a header and a dismiss
/// action so it is escapable from anywhere it is mounted - the shell overlay
/// and the route pushed from the gate alike.
class SettingsPanel extends StatelessWidget {
  const SettingsPanel({super.key, required this.onClose});

  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final sao = context.sao;
    return ColoredBox(
      color: sao.canvas,
      child: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
              child: Row(
                children: [
                  const SaoSectionLabel('Settings'),
                  const Spacer(),
                  CloseRing(
                    key: const ValueKey('settings-close'),
                    onTap: onClose,
                  ),
                ],
              ),
            ),
            const SaoDivider(),
            const Expanded(child: SettingsScreen()),
          ],
        ),
      ),
    );
  }
}
