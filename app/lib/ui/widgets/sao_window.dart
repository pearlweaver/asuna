import 'package:flutter/material.dart';

import '../../../core/audio/sfx.dart';
import '../theme/sao_theme.dart';
import 'panel.dart';
import 'section_label.dart';

/// SAO alert-window chrome: a hairline [SaoPanel] with a centred title band,
/// the content, and optional circular confirm/cancel actions.
///
/// The cancel action's X and the confirm action's dot are painted by a
/// [CustomPaint], never Material icons: the app runs with
/// `uses-material-design: false`.
class SaoWindow extends StatelessWidget {
  const SaoWindow({
    super.key,
    required this.title,
    required this.child,
    this.onConfirm,
    this.onCancel,
    this.confirmTooltip = 'Confirm',
    this.cancelTooltip = 'Cancel',
  });

  final String title;
  final Widget child;
  final VoidCallback? onConfirm;
  final VoidCallback? onCancel;
  final String confirmTooltip;
  final String cancelTooltip;

  /// SAO alert blue, from the reference window artwork.
  // (The glyph color now comes from sao.link, which is readable on both themes.)

  @override
  Widget build(BuildContext context) {
    final sao = context.sao;
    final hasActions = onConfirm != null || onCancel != null;

    return SaoPanel(
      padding: EdgeInsets.zero,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
            child: Text(
              title.toUpperCase(),
              textAlign: TextAlign.center,
              style: TextStyle(
                fontFamily: 'SAOUIWelcome',
                fontSize: 18,
                letterSpacing: 2,
                color: sao.text,
              ),
            ),
          ),
          const SaoDivider(),
          Flexible(
            child: Padding(padding: const EdgeInsets.all(16), child: child),
          ),
          if (hasActions) ...[
            const SaoDivider(),
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 12),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                spacing: 56,
                children: [
                  if (onConfirm != null)
                    _CircleAction(
                      containerKey: const ValueKey('window-confirm'),
                      // sao.link: #3278BE is only 3.45:1 on the dark panel,
                      // #4FA8E0 is 6.05:1.
                      color: sao.link,
                      tooltip: confirmTooltip,
                      onTap: onConfirm,
                      cross: false,
                    ),
                  if (onCancel != null)
                    _CircleAction(
                      containerKey: const ValueKey('window-cancel'),
                      color: sao.danger,
                      tooltip: cancelTooltip,
                      onTap: onCancel,
                      cross: true,
                    ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// Shows a [SaoWindow] as a modal dialog over a 70%-opaque canvas barrier.
///
/// Completes with the value passed to `Navigator.pop`, or null when the
/// barrier (or any other pop) dismisses it. [barrierDismissible] controls
/// whether tapping the barrier is allowed to pop.
Future<T?> showSaoWindow<T>(
  BuildContext context, {
  required String title,
  required Widget child,
  bool barrierDismissible = true,
  VoidCallback? onConfirm,
  VoidCallback? onCancel,
  String confirmTooltip = 'Confirm',
  String cancelTooltip = 'Cancel',
}) {
  return showGeneralDialog<T>(
    context: context,
    barrierDismissible: barrierDismissible,
    barrierLabel: 'Dismiss',
    barrierColor: context.sao.canvas.withValues(alpha: .7),
    transitionDuration: const Duration(milliseconds: 160),
    pageBuilder: (context, animation, secondaryAnimation) {
      return SafeArea(
        child: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 480),
              // Material-transparent so arbitrary dialog content (text
              // fields, buttons) keeps working without painting a surface.
              child: Material(
                type: MaterialType.transparency,
                child: SaoWindow(
                  title: title,
                  onConfirm: onConfirm,
                  onCancel: onCancel,
                  confirmTooltip: confirmTooltip,
                  cancelTooltip: cancelTooltip,
                  child: child,
                ),
              ),
            ),
          ),
        ),
      );
    },
    transitionBuilder: (context, animation, secondaryAnimation, child) {
      final curved = CurvedAnimation(parent: animation, curve: Curves.easeOut);
      return FadeTransition(
        opacity: curved,
        child: ScaleTransition(
          scale: Tween<double>(begin: 0.98, end: 1).animate(curved),
          child: child,
        ),
      );
    },
  );
}

/// One circular ring action. [containerKey] sits on the ring [Container] (not
/// the gesture wrapper) so tests can tap or inspect it directly.
class _CircleAction extends StatelessWidget {
  const _CircleAction({
    required this.containerKey,
    required this.color,
    required this.tooltip,
    required this.onTap,
    required this.cross,
  });

  final Key containerKey;
  final Color color;
  final String tooltip;
  final VoidCallback? onTap;

  /// Draws an X when true, a ring-and-dot when false.
  final bool cross;

  static const _size = 44.0;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: GestureDetector(
        onTap: withClick(onTap),
        behavior: HitTestBehavior.opaque,
        child: Container(
          key: containerKey,
          width: _size,
          height: _size,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            border: Border.all(color: color),
          ),
          child: CustomPaint(
            painter: _ActionGlyphPainter(color: color, cross: cross),
          ),
        ),
      ),
    );
  }
}

class _ActionGlyphPainter extends CustomPainter {
  const _ActionGlyphPainter({required this.color, required this.cross});

  final Color color;
  final bool cross;

  @override
  void paint(Canvas canvas, Size size) {
    final center = size.center(Offset.zero);
    final radius = size.shortestSide * 0.26;
    final stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.4
      ..strokeCap = StrokeCap.round;

    if (cross) {
      canvas.drawLine(
        center + Offset(-radius, -radius),
        center + Offset(radius, radius),
        stroke,
      );
      canvas.drawLine(
        center + Offset(radius, -radius),
        center + Offset(-radius, radius),
        stroke,
      );
    } else {
      canvas.drawCircle(center, radius, stroke);
      canvas.drawCircle(center, radius * 0.4, Paint()..color = color);
    }
  }

  @override
  bool shouldRepaint(_ActionGlyphPainter oldDelegate) =>
      oldDelegate.color != color || oldDelegate.cross != cross;
}
