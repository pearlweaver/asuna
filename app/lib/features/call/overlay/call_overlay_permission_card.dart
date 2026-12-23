import 'package:flutter/material.dart';

import 'package:asuna/ui/theme/sao_theme.dart';
import 'package:asuna/ui/widgets/panel.dart';
import 'package:asuna/ui/widgets/section_label.dart';

/// The in-app explanation shown while a call runs without the floating
/// bubble's permission.
///
/// Android only grants SYSTEM_ALERT_WINDOW through its own settings page, so
/// the button opens that page ([onEnable] goes through the overlay window's
/// requestPermission); the call screen shows this card until it is granted.
class CallOverlayPermissionCard extends StatelessWidget {
  const CallOverlayPermissionCard({super.key, required this.onEnable});

  /// Asks for the permission; resolves when the user is back from settings.
  final Future<void> Function() onEnable;

  @override
  Widget build(BuildContext context) {
    final sao = context.sao;
    return SaoPanel(
      key: const ValueKey('call-overlay-permission'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 8,
        children: [
          const SaoSectionLabel('Floating call bubble'),
          Text(
            'Keep Asuna on screen while you use other apps: her face, her '
            'replies and the mute switch float over the app you switched to. '
            'Android calls this "display over other apps"; nothing is drawn '
            'unless a call is active.',
            style: TextStyle(
              fontFamily: 'SAOUI',
              fontSize: 11,
              height: 1.35,
              color: sao.muted,
            ),
          ),
          GestureDetector(
            key: const ValueKey('call-overlay-enable'),
            onTap: onEnable,
            behavior: HitTestBehavior.opaque,
            child: Container(
              height: 32,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: sao.selection.withValues(alpha: .10),
                border: Border.all(color: sao.selection),
              ),
              child: Text(
                'ENABLE',
                style: TextStyle(
                  fontFamily: 'SAOUI',
                  fontSize: 11,
                  letterSpacing: 2,
                  color: sao.selectionText,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
