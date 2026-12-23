import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:asuna/core/connectivity/connectivity_controller.dart';

import 'destinations.dart';

/// Everything the shell chrome shows: the open destination and whether the
/// settings overlay is up.
///
/// The send tier is deliberately not here: it is shared with the chat surface,
/// so it lives in [selectedTierProvider] instead.
class ShellState {
  const ShellState({
    this.destination = Destination.chat,
    this.settingsOpen = false,
  });

  final Destination destination;
  final bool settingsOpen;

  ShellState copyWith({Destination? destination, bool? settingsOpen}) =>
      ShellState(
        destination: destination ?? this.destination,
        settingsOpen: settingsOpen ?? this.settingsOpen,
      );
}

/// Owns the shell's navigation state: which destination is open and whether
/// settings overlays the shell.
class ShellController extends Notifier<ShellState> {
  @override
  ShellState build() => const ShellState();

  /// Opens [destination].
  void select(Destination destination) =>
      state = state.copyWith(destination: destination);

  /// Sets the shared send tier, the same one the chat surface reads.
  void selectTier(int tier) =>
      ref.read(selectedTierProvider.notifier).select(tier);

  /// Raises the settings overlay.
  void openSettings() => state = state.copyWith(settingsOpen: true);

  /// Dismisses the settings overlay.
  void closeSettings() => state = state.copyWith(settingsOpen: false);
}

/// The shell's navigation state.
final shellControllerProvider = NotifierProvider<ShellController, ShellState>(
  ShellController.new,
);

/// The selected send tier: one source of truth for the shell chrome and the
/// chat surface.
///
/// The desktop footer's tier rows and the chat header's tier toggle both write
/// it, and the chat composer and the call read it, so no two selectors can
/// disagree.
class SelectedTier extends Notifier<int> {
  @override
  int build() => 1;

  /// Selects [tier] for the shell and the chat surface.
  void select(int tier) => state = tier;
}

/// The selected send tier.
final selectedTierProvider = NotifierProvider<SelectedTier, int>(
  SelectedTier.new,
);

/// Daemon reachability for the shell's status strip.
///
/// The app's [ConnectivityController] is an [OnlineStatus]; startup (Task 28)
/// overrides this provider with it and tests override it with a fake. Keeping
/// the seam narrow lets the shell render the strip without owning the
/// connectivity poller.
final shellOnlineProvider = Provider<OnlineStatus>(
  (ref) => throw UnimplementedError('shellOnlineProvider must be overridden'),
);

/// Daemon reachability as reactive state for chrome that must repaint on a
/// transition.
///
/// [shellOnlineProvider] is a plain getter, so watching it never rebuilds.
/// This notifier mirrors the connectivity controller's status stream (or the
/// one-shot answer of a non-streaming fake), and the status strip watches it.
class DaemonStatusNotifier extends Notifier<DaemonStatus> {
  @override
  DaemonStatus build() {
    final online = ref.watch(shellOnlineProvider);
    if (online is ConnectivityController) {
      final subscription = online.changes.listen((status) => state = status);
      ref.onDispose(subscription.cancel);
      return online.status;
    }
    return online.isOnline ? DaemonStatus.online : DaemonStatus.offline;
  }
}

/// The daemon's current reachability, kept live from the connectivity poller.
final daemonStatusProvider =
    NotifierProvider<DaemonStatusNotifier, DaemonStatus>(
      DaemonStatusNotifier.new,
    );
