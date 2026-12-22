import 'package:flutter/material.dart';

import 'package:asuna/core/audio/sfx.dart';
import 'package:asuna/ui/theme/sao_theme.dart';

/// A hairline ring with a painted X - the dismiss action for panels and
/// overlays.
///
/// The 28 px ring stays the visual size, but the gesture area is padded out to
/// a comfortable tap target. No Material ink: the ring is drawn, not a button.
class CloseRing extends StatelessWidget {
  const CloseRing({super.key, required this.onTap, this.color, this.size = 28});

  final VoidCallback onTap;

  /// Ring and glyph color; defaults to the theme's danger tone.
  final Color? color;
  final double size;

  @override
  Widget build(BuildContext context) {
    final sao = context.sao;
    final tint = color ?? sao.danger;
    return Semantics(
      button: true,
      label: 'Close',
      child: GestureDetector(
        onTap: withClick(onTap),
        behavior: HitTestBehavior.opaque,
        child: Padding(
          // Ring + padding keeps the tap target at 44 px minimum.
          padding: EdgeInsets.all(((44 - size) / 2).clamp(0, 8)),
          child: Container(
            width: size,
            height: size,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              border: Border.all(color: tint),
            ),
            child: CustomPaint(painter: _CrossPainter(color: tint)),
          ),
        ),
      ),
    );
  }
}

class _CrossPainter extends CustomPainter {
  const _CrossPainter({required this.color});

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final center = size.center(Offset.zero);
    final radius = size.shortestSide * .26;
    final paint = Paint()
      ..color = color
      ..strokeWidth = 1
      ..style = PaintingStyle.stroke;
    canvas.drawLine(
      center.translate(-radius, -radius),
      center.translate(radius, radius),
      paint,
    );
    canvas.drawLine(
      center.translate(radius, -radius),
      center.translate(-radius, radius),
      paint,
    );
  }

  @override
  bool shouldRepaint(_CrossPainter oldDelegate) => oldDelegate.color != color;
}
