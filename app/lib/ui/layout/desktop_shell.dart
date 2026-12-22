import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:asuna/core/auth/auth_controller.dart';
import 'package:asuna/core/connectivity/connectivity_controller.dart';
import 'package:asuna/features/settings/settings_providers.dart';
import 'package:asuna/ui/theme/sao_theme.dart';
import 'package:asuna/ui/widgets/life_gauge.dart';
import 'package:asuna/ui/widgets/ring_icon.dart';
import 'package:asuna/ui/widgets/selection_bar.dart';

import 'destinations.dart';
import 'shell_controller.dart';

/// The wide (≥ 900 dp) shell: a vertical ring rail on the left, the selected
/// destination header and panel on the right, and the tier/session footer.
///
/// Every panel is a SAO widget; the rail is the same ring column as the mobile
/// bar, only on the vertical axis.
class DesktopShell extends ConsumerStatefulWidget {
  const DesktopShell({super.key, required this.body});

  /// The destination panel stack, built by [Shell].
  final Widget body;

  @override
  ConsumerState<DesktopShell> createState() => _DesktopShellState();
}

class _DesktopShellState extends ConsumerState<DesktopShell> {
  /// The elevation duration first seen for the current elevation, used as the
  /// gauge's denominator: [AuthState] reports only what remains.
  Duration? _elevationTotal;

  @override
  Widget build(BuildContext context) {
    final sao = context.sao;
    final shell = ref.watch(shellControllerProvider);
    final auth = ref.watch(authStateProvider);

    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          width: 72,
          decoration: BoxDecoration(
            border: Border(right: BorderSide(color: sao.hairline)),
          ),
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 14),
                child: ClipOval(
                  child: Image.asset(
                    'assets/icons/asuna_avatar.png',
                    width: 28,
                    height: 28,
                    fit: BoxFit.cover,
                  ),
                ),
              ),
              Expanded(
                child: Center(
                  child: RingIconColumn(
                    key: const ValueKey('ring-rail-vertical'),
                    assets: [
                      for (final destination in Destination.values)
                        destination == shell.destination
                            ? destination.iconSelected
                            : destination.icon,
                    ],
                    selectedIndex: shell.destination.index,
                    onSelected: (index) => ref
                        .read(shellControllerProvider.notifier)
                        .select(Destination.values[index]),
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: RingIconButton(
                  key: const ValueKey('settings-ring'),
                  asset: 'assets/icons/settings.svg',
                  selected: shell.settingsOpen,
                  onTap: () =>
                      ref.read(shellControllerProvider.notifier).openSettings(),
                ),
              ),
            ],
          ),
        ),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SaoSelectionRow(
                key: const ValueKey('destination-header'),
                label: shell.destination.label,
                selected: true,
                showConnector: true,
              ),
              Expanded(child: widget.body),
              _Footer(elevationFraction: _elevationFraction(auth)),
            ],
          ),
        ),
      ],
    );
  }

  /// How much elevation is left, as 0..1 of the duration it started with.
  double _elevationFraction(AuthState auth) {
    if (!auth.elevated) {
      _elevationTotal = null;
      return 0;
    }
    final remaining = auth.elevationRemaining;
    if (remaining == null) return 1;
    if (remaining <= Duration.zero) return 0;
    final total = _elevationTotal;
    if (total == null || remaining > total) {
      _elevationTotal = remaining;
      return 1;
    }
    final totalMs = total.inMilliseconds;
    if (totalMs <= 0) return 0;
    return remaining.inMilliseconds / totalMs;
  }
}

/// The bottom chrome: the send-tier switcher, the elevation life gauge and the
/// daemon status strip.
class _Footer extends ConsumerWidget {
  const _Footer({required this.elevationFraction});

  final double elevationFraction;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final sao = context.sao;
    final tier = ref.watch(selectedTierProvider);
    return Container(
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: sao.hairline)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 4,
        children: [
          SaoSelectionRow(
            key: const ValueKey('tier-row-1'),
            label: 'TIER 1',
            selected: tier == 1,
            onTap: () =>
                ref.read(shellControllerProvider.notifier).selectTier(1),
          ),
          SaoSelectionRow(
            key: const ValueKey('tier-row-2'),
            label: 'TIER 2',
            selected: tier == 2,
            onTap: () =>
                ref.read(shellControllerProvider.notifier).selectTier(2),
          ),
          const SizedBox(height: 2),
          Row(
            children: [
              LifeGauge(fraction: elevationFraction, width: 120),
              const SizedBox(width: 10),
              const Expanded(child: _StatusStrip()),
            ],
          ),
        ],
      ),
    );
  }
}

/// `ONLINE` while the daemon answers, else the age of the cached data.
class _StatusStrip extends ConsumerWidget {
  const _StatusStrip();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final sao = context.sao;
    final online = ref.watch(daemonStatusProvider) == DaemonStatus.online;
    // Only an offline strip needs the cache footprint, so online never
    // triggers the database read.
    final cache = online ? null : ref.watch(cacheInfoProvider);
    final text = online
        ? 'ONLINE'
        : 'OFFLINE - cached as of ${_hhmm(cache?.value?.lastSync)}';

    return Text(
      text,
      key: const ValueKey('shell-status'),
      textAlign: TextAlign.right,
      style: TextStyle(
        fontFamily: 'SAOUI',
        fontSize: 9,
        letterSpacing: 1,
        color: online ? sao.selectionText : sao.muted,
      ),
    );
  }

  /// `HH:MM` in local time, or `--:--` when nothing was ever cached.
  String _hhmm(DateTime? at) {
    if (at == null) return '--:--';
    final local = at.toLocal();
    final h = local.hour.toString().padLeft(2, '0');
    final m = local.minute.toString().padLeft(2, '0');
    return '$h:$m';
  }
}
