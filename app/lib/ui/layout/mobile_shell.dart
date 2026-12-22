import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:perla/core/audio/sfx.dart';
import 'package:perla/ui/theme/sao_theme.dart';
import 'package:perla/ui/widgets/ring_icon.dart';
import 'package:perla/ui/widgets/section_label.dart';
import 'package:perla/ui/widgets/tier_badge.dart';

import 'destinations.dart';
import 'shell_controller.dart';

/// The narrow shell: a top bar (brand, tier badge, settings ring), one
/// destination panel at a time, and the ring bar along the bottom.
///
/// The ring bar is the rail's look on the horizontal axis: the same rings, the
/// same `ring-$index` keys, the same selected fill.
class MobileShell extends ConsumerWidget {
  const MobileShell({super.key, required this.body});

  /// The destination panel stack, built by [Shell].
  final Widget body;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final sao = context.sao;
    final shell = ref.watch(shellControllerProvider);
    final tier = ref.watch(selectedTierProvider);
    // The shell has no Scaffold, so nothing resizes it for the keyboard: pad
    // by the bottom inset and drop the ring bar while typing so the composer
    // always sits right above the keyboard.
    final keyboard = MediaQuery.viewInsetsOf(context).bottom;

    return SafeArea(
      child: Padding(
        padding: EdgeInsets.only(bottom: keyboard),
        child: Column(
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              decoration: BoxDecoration(
                border: Border(bottom: BorderSide(color: sao.hairline)),
              ),
              child: Row(
                children: [
                  ClipOval(
                    child: Image.asset(
                      'assets/icons/perla_avatar.png',
                      width: 22,
                      height: 22,
                      fit: BoxFit.cover,
                    ),
                  ),
                  const SizedBox(width: 8),
                  const SaoSectionLabel('Perla'),
                  const Spacer(),
                  GestureDetector(
                    key: const ValueKey('tier-badge-toggle'),
                    onTap: withClick(
                      () => ref
                          .read(shellControllerProvider.notifier)
                          .selectTier(tier == 1 ? 2 : 1),
                    ),
                    behavior: HitTestBehavior.opaque,
                    child: TierBadge(
                      key: const ValueKey('shell-tier-badge'),
                      tier: tier,
                    ),
                  ),
                  const SizedBox(width: 10),
                  RingIconButton(
                    key: const ValueKey('settings-ring'),
                    asset: 'assets/icons/settings.svg',
                    selected: shell.settingsOpen,
                    tooltip: 'Settings',
                    size: 32,
                    onTap: () => ref
                        .read(shellControllerProvider.notifier)
                        .openSettings(),
                  ),
                ],
              ),
            ),
            Expanded(child: body),
            if (keyboard == 0)
              Container(
                height: 64,
                decoration: BoxDecoration(
                  border: Border(top: BorderSide(color: sao.hairline)),
                ),
                child: Row(
                  key: const ValueKey('ring-bar-horizontal'),
                  mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                  children: [
                    for (var i = 0; i < Destination.values.length; i++)
                      KeyedSubtree(
                        key: ValueKey('ring-$i'),
                        child: RingIconButton(
                          asset: i == shell.destination.index
                              ? Destination.values[i].iconSelected
                              : Destination.values[i].icon,
                          selected: i == shell.destination.index,
                          tooltip: Destination.values[i].label,
                          onTap: () => ref
                              .read(shellControllerProvider.notifier)
                              .select(Destination.values[i]),
                        ),
                      ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}
