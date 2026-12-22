import 'package:flutter/material.dart';

import '../../../core/audio/sfx.dart';
import '../theme/sao_theme.dart';

/// Connector triangle for the selected row: a left-pointing isosceles triangle
/// attached to the left edge of [rowRect] and vertically centred on it.
///
/// [baseWidth] is the triangle's depth and [halfHeight] half its vertical span,
/// so the default draws a 14x14 triangle from `rowRect.left - 14` to
/// `rowRect.left`, centred on `rowRect.center.dy`.
Path triangleConnectorPath({
  required Rect rowRect,
  double baseWidth = 14,
  double halfHeight = 7,
}) {
  final cy = rowRect.center.dy;
  return Path()
    ..moveTo(rowRect.left, cy - halfHeight)
    ..lineTo(rowRect.left, cy + halfHeight)
    ..lineTo(rowRect.left - baseWidth, cy)
    ..close();
}

/// One menu row of the SAO shell.
///
/// Selected rows are a full-bleed solid amber band with [SaoColors.onSelection]
/// text; unselected rows are transparent with a single bottom hairline. The
/// optional [leading] widget sits before [label] and inherits the row's icon
/// colour; the optional [trailing] widget is right-aligned after it (e.g. an
/// `ON` / `OFF` state label). When [showConnector] is true a
/// [triangleConnectorPath] triangle is painted in a 14px gutter to the left,
/// vertically centred on the row, amber when selected and muted otherwise.
///
/// Plain [GestureDetector] by design: the theme disables ink splashes and the
/// widget must not depend on the Material ink machinery.
class SaoSelectionRow extends StatelessWidget {
  const SaoSelectionRow({
    super.key,
    required this.label,
    this.leading,
    this.trailing,
    this.selected = false,
    this.onTap,
    this.showConnector = false,
  });

  final String label;
  final Widget? leading;
  final Widget? trailing;
  final bool selected;
  final VoidCallback? onTap;
  final bool showConnector;

  @override
  Widget build(BuildContext context) {
    final sao = context.sao;
    final textTheme = Theme.of(context).textTheme;
    final foreground = selected ? sao.onSelection : sao.text;

    final row = GestureDetector(
      onTap: withClick(onTap),
      behavior: HitTestBehavior.opaque,
      child: Container(
        key: const ValueKey('selection-row'),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        decoration: BoxDecoration(
          color: selected ? sao.selection : Colors.transparent,
          border: selected
              ? null
              : Border(bottom: BorderSide(color: sao.hairline)),
        ),
        child: Row(
          children: [
            if (leading != null) ...[
              IconTheme.merge(
                data: IconThemeData(color: foreground, size: 16),
                child: leading!,
              ),
              const SizedBox(width: 8),
            ],
            Expanded(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: textTheme.bodyMedium?.copyWith(color: foreground),
              ),
            ),
            if (trailing != null) ...[const SizedBox(width: 8), trailing!],
          ],
        ),
      ),
    );

    if (!showConnector) return row;

    return IntrinsicHeight(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(
            width: 14,
            child: CustomPaint(
              key: const ValueKey('selection-connector'),
              painter: _TriangleConnectorPainter(
                color: selected ? sao.selection : sao.muted,
              ),
            ),
          ),
          Expanded(child: row),
        ],
      ),
    );
  }
}

class _TriangleConnectorPainter extends CustomPainter {
  const _TriangleConnectorPainter({required this.color});

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    // The gutter sits immediately left of the row, so in local coordinates the
    // row's left edge is this painter's right edge.
    final path = triangleConnectorPath(
      rowRect: Rect.fromLTWH(size.width, 0, 0, size.height),
    );
    canvas.drawPath(path, Paint()..color = color);
  }

  @override
  bool shouldRepaint(_TriangleConnectorPainter oldDelegate) =>
      oldDelegate.color != color;
}
