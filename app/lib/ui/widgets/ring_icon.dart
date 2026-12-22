import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';

import '../../../core/audio/sfx.dart';
import '../theme/sao_theme.dart';

/// A circular SAO ring button around an SVG icon.
///
/// Selected buttons are a filled amber disc with an amber ring; unselected
/// buttons are a transparent disc with a 1px hairline ring. The icon is drawn
/// at 45% of [size] inside the ring.
///
/// A plain [GestureDetector] by design: the theme disables ink splashes and
/// the widget must not depend on the Material ink machinery. [tooltip], when
/// given, doubles as the accessibility label.
class RingIconButton extends StatelessWidget {
  const RingIconButton({
    super.key,
    required this.asset,
    required this.selected,
    this.onTap,
    this.tooltip,
    this.size = 40,
  });

  final String asset;
  final bool selected;
  final VoidCallback? onTap;

  /// Announced to assistive tech and shown as a long-press tooltip.
  final String? tooltip;

  final double size;

  @override
  Widget build(BuildContext context) {
    return _Ring(
      asset: asset,
      selected: selected,
      onTap: onTap,
      size: size,
      tooltip: tooltip,
    );
  }
}

/// A vertical stack of ring icon buttons, the navigation rail primitive.
///
/// Each entry shares the ring visual with [RingIconButton] but carries a
/// `ring-$index` key on its [Container] for shells and tests. The widget only
/// stacks vertically; callers that need a horizontal bar (the mobile shell)
/// compose [RingIconButton]s in a row instead.
class RingIconColumn extends StatelessWidget {
  const RingIconColumn({
    super.key,
    required this.assets,
    required this.selectedIndex,
    required this.onSelected,
  });

  final List<String> assets;
  final int selectedIndex;
  final ValueChanged<int> onSelected;

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      spacing: 10,
      children: [
        for (var i = 0; i < assets.length; i++)
          _Ring(
            containerKey: ValueKey('ring-$i'),
            asset: assets[i],
            selected: i == selectedIndex,
            onTap: () => onSelected(i),
          ),
      ],
    );
  }
}

/// Shared ring visual.
///
/// [containerKey] is placed on the [Container] (not the gesture wrapper) so
/// tests and shells can inspect the ring's [BoxDecoration] directly.
class _Ring extends StatelessWidget {
  const _Ring({
    required this.asset,
    required this.selected,
    this.containerKey,
    this.onTap,
    this.size = 40,
    this.tooltip,
  });

  final String asset;
  final bool selected;
  final Key? containerKey;
  final VoidCallback? onTap;
  final double size;
  final String? tooltip;

  @override
  Widget build(BuildContext context) {
    final sao = context.sao;
    final ring = GestureDetector(
      onTap: withClick(onTap),
      behavior: HitTestBehavior.opaque,
      child: Container(
        key: containerKey,
        width: size,
        height: size,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: selected ? sao.selection : Colors.transparent,
          border: Border.all(
            color: selected ? sao.selection : sao.hairline,
            width: 1,
          ),
        ),
        child: SvgPicture.asset(asset, width: size * 0.72),
      ),
    );
    final label = tooltip;
    if (label == null) return ring;
    return Semantics(
      button: true,
      label: label,
      child: Tooltip(
        message: label,
        waitDuration: const Duration(milliseconds: 500),
        child: ring,
      ),
    );
  }
}
