import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:perla/core/connectivity/connectivity_controller.dart';
import 'package:perla/data/models/drive.dart';
import 'package:perla/data/repositories/cached.dart';
import 'package:perla/data/repositories/drive_repository.dart';

/// The daemon's drive behind the browser.
///
/// Startup wires it from the API client, database and reachability providers;
/// tests override it with a fake so the screen never touches the network.
final driveRepositoryProvider = Provider<DriveRepository>(
  (ref) => throw UnimplementedError(
    'driveRepositoryProvider must be overridden with a DriveRepository',
  ),
);

/// Daemon reachability, for disabling mutations while offline.
///
/// The repository already falls back to cached listings; this seam tells the
/// UI whether an action would reach the daemon at all.
final driveOnlineProvider = Provider<OnlineStatus>(
  (ref) => throw UnimplementedError(
    'driveOnlineProvider must be overridden with an OnlineStatus',
  ),
);

/// The directory the browser is showing; `''` is the drive root.
class DrivePath extends Notifier<String> {
  @override
  String build() => '';

  /// Opens [path], or the root when it is empty.
  void open(String path) => state = path;
}

/// Which directory the browser is showing.
final drivePathProvider = NotifierProvider<DrivePath, String>(DrivePath.new);

/// Whether dotfiles are included in listings.
class DriveShowHidden extends Notifier<bool> {
  @override
  bool build() => false;

  /// Flips the hidden-files filter.
  void toggle() => state = !state;
}

/// Whether the hidden-files toggle is on.
final driveShowHiddenProvider = NotifierProvider<DriveShowHidden, bool>(
  DriveShowHidden.new,
);

/// The entries of one directory, as served or cached by the repository.
///
/// The family key carries the hidden flag too: with dotfiles shown the daemon
/// answers a different listing. Auto-disposed so leaving a directory releases
/// its snapshot; the repository's cache still serves it offline.
final driveListingProvider = FutureProvider.autoDispose
    .family<Cached<DriveListing>, ({String path, bool hidden})>(
      (ref, key) =>
          ref.watch(driveRepositoryProvider).list(key.path, hidden: key.hidden),
    );
