import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:perla/core/connectivity/connectivity_controller.dart';

import 'destinations.dart';

/// Everything the shell chrome shows: the open destination, the send tier and
/// whether the settings overlay is up.
class ShellState {
  const ShellState({
    this.destination = Destination.chat,
    this.tier = 1,
    this.settingsOpen = false,
  });

  final Destination destination;
  final int tier;
  final bool settingsOpen;

  ShellState copyWith({
    Destination? destination,
    int? tier,
    bool? settingsOpen,
  }) => ShellState(
    destination: destination ?? this.destination,
    tier: tier ?? this.tier,
    settingsOpen: settingsOpen ?? this.settingsOpen,
  );
}

/// Owns the shell's navigation state: which destination is open, which tier
/// sends go to, and whether settings overlays the shell.
class ShellController extends Notifier<ShellState> {
  @override
  ShellState build() => const ShellState();

  /// Opens [destination].
  void select(Destination destination) =>
      state = state.copyWith(destination: destination);

  /// Sets the send tier to [tier].
  void selectTier(int tier) => state = state.copyWith(tier: tier);

  /// Raises the settings overlay.
  void openSettings() => state = state.copyWith(settingsOpen: true);

  /// Dismisses the settings overlay.
  void closeSettings() => state = state.copyWith(settingsOpen: false);
}

/// The shell's navigation state.
final shellControllerProvider = NotifierProvider<ShellController, ShellState>(
  ShellController.new,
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
