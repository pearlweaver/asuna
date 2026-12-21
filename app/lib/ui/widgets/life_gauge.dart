import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../theme/sao_theme.dart';

/// The gauge's fill colour: healthy (yellow) at or above 30% life, low
/// (magenta) below it.
///
/// This is the single source of the threshold: [LifeGauge]'s painter takes
/// its colour from here rather than repeating the rule.
Color gaugeColorFor(double fraction, SaoColors colors) =>
    fraction >= 0.3 ? colors.gaugeFull : colors.gaugeEmpty;

/// A segmented SAO life bar: a hairline frame around 20 segments whose fill
/// colour comes from [gaugeColorFor].
///
/// [fraction] is clamped to 0..1 for the segments; the number of filled
/// segments is `round(fraction * 20)`.
class LifeGauge extends StatelessWidget {
  const LifeGauge({
    super.key,
    required this.fraction,
    this.width = 160,
    this.height = 10,
  });

  final double fraction;
  final double width;
  final double height;

  @override
  Widget build(BuildContext context) {
    return CustomPaint(
      key: const ValueKey('life-gauge'),
      size: Size(width, height),
      painter: _LifeGaugePainter(fraction: fraction, colors: context.sao),
    );
  }
}

class _LifeGaugePainter extends CustomPainter {
  const _LifeGaugePainter({required this.fraction, required this.colors});

  static const _segments = 20;

  final double fraction;
  final SaoColors colors;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;

    // Hairline frame: a 1px stroke inset so it stays fully inside the box.
    canvas.drawRect(
      Rect.fromLTWH(0.5, 0.5, size.width - 1, size.height - 1),
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1
        ..color = colors.hairline,
    );

    final clamped = fraction.clamp(0.0, 1.0).toDouble();
    final filled = (clamped * _segments).round();
    if (filled == 0) return;

    final inner = Rect.fromLTWH(1, 1, size.width - 2, size.height - 2);
    final slot = inner.width / _segments;
    // Keep a 1px gap on each side of a segment when the slot is wide enough.
    final gap = slot > 3 ? 1.0 : 0.0;
    final fill = Paint()..color = gaugeColorFor(clamped, colors);

    for (var i = 0; i < filled; i++) {
      final left = inner.left + i * slot + gap;
      final right = math.min(inner.left + (i + 1) * slot - gap, inner.right);
      if (right <= left) continue;
      canvas.drawRect(
        Rect.fromLTRB(left, inner.top, right, inner.bottom),
        fill,
      );
    }
  }

  @override
  bool shouldRepaint(_LifeGaugePainter oldDelegate) =>
      oldDelegate.fraction != fraction || oldDelegate.colors != colors;
}
