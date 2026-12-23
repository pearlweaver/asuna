import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:asuna/core/audio/sfx.dart';
import 'package:asuna/ui/layout/shell_controller.dart';
import 'package:asuna/ui/widgets/tier_badge.dart';

/// The tappable `T1` / `T2` tier marker: one tap flips the shared send tier.
///
/// It writes [selectedTierProvider] - the same source the composer, the call
/// and the desktop footer read - so every selector stays in agreement. The
/// keys are the ones the shell chrome used (`tier-badge-toggle` and
/// `shell-tier-badge`), kept intact when the control moved into the chat
/// header.
class TierToggle extends ConsumerWidget {
  const TierToggle({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final tier = ref.watch(selectedTierProvider);
    return GestureDetector(
      key: const ValueKey('tier-badge-toggle'),
      onTap: withClick(
        () => ref.read(selectedTierProvider.notifier).select(tier == 1 ? 2 : 1),
      ),
      behavior: HitTestBehavior.opaque,
      child: TierBadge(key: const ValueKey('shell-tier-badge'), tier: tier),
    );
  }
}
