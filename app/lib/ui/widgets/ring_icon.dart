import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';

import '../theme/sao_theme.dart';

/// A circular SAO ring button around an SVG icon.
///
/// Selected buttons are a filled amber disc with an amber ring; unselected
/// buttons are a transparent disc with a 1px hairline ring. The icon is drawn
/// at 45% of [size] inside the ring.
///
/// A plain [GestureDetector] by design: the theme disables ink splashes and
/// the widget must not depend on the Material ink machinery. [tooltip] is
/// reserved for a future version and is intentionally unused in v1.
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

  /// Reserved; no tooltip is shown in v1.
  final String? tooltip;

  final double size;

  @override
  Widget build(BuildContext context) {
    return _Ring(asset: asset, selected: selected, onTap: onTap, size: size);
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
  });

  final String asset;
  final bool selected;
  final Key? containerKey;
  final VoidCallback? onTap;
  final double size;

  @override
  Widget build(BuildContext context) {
    final sao = context.sao;
    return GestureDetector(
      onTap: onTap,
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
        child: SvgPicture.asset(asset, width: size * 0.45),
      ),
    );
  }
}
