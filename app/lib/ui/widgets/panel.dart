import 'package:flutter/material.dart';

import '../theme/sao_theme.dart';

/// SAO panel surface: a hairline border and an outer glow, never elevation.
class SaoPanel extends StatelessWidget {
  const SaoPanel({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(12),
    this.glow = true,
  });

  final Widget child;
  final EdgeInsetsGeometry padding;
  final bool glow;

  @override
  Widget build(BuildContext context) {
    final sao = context.sao;
    return Container(
      key: const Key('sao-panel'),
      padding: padding,
      decoration: glow
          ? context.saoPanel
          : BoxDecoration(
              color: sao.panel,
              border: Border.all(color: sao.panelEdge),
            ),
      child: child,
    );
  }
}
