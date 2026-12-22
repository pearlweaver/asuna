import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:asuna/data/models/actions.dart';
import 'package:asuna/data/repositories/actions_repository.dart';

/// The daemon's quick actions and scoped commands behind the screen.
///
/// Startup wires it from the API client; tests override it with a fake so the
/// screen never touches the network.
final actionsRepositoryProvider = Provider<ActionsRepository>(
  (ref) => throw UnimplementedError(
    'actionsRepositoryProvider must be overridden with an ActionsRepository',
  ),
);

/// The daemon's scoped commands, listed once per visit.
///
/// Failures surface immediately instead of the default exponential retry,
/// which would keep the section in LOADING for minutes; the screen offers a
/// manual retry row.
final scopedCommandsProvider = FutureProvider<List<ScopedCommand>>(
  (ref) => ref.watch(actionsRepositoryProvider).scopedCommands(),
  retry: (retryCount, error) => null,
);

/// Fetches raw bytes for an authenticated daemon path.
///
/// The screenshot route needs the bearer token, so its image can never be an
/// `Image.network` URL: it is downloaded through the shared API client and
/// painted from memory. Startup wires this to the client's byte GET; tests
/// override it with a fake.
typedef DaemonBytes = Future<List<int>> Function(String path);

final actionsBytesProvider = Provider<DaemonBytes>(
  (ref) => throw UnimplementedError(
    'actionsBytesProvider must be overridden with a bytes fetcher',
  ),
);
