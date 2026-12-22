import 'package:asuna/core/api/api_exception.dart';
import 'package:asuna/core/connectivity/connectivity_controller.dart';

/// A repository snapshot together with its freshness.
///
/// [fetchedAt] is set only when the snapshot came from the local cache: it is
/// the moment the daemon originally served that data. A live API result has
/// no timestamp, which is what [hasLiveConnection] reports.
class Cached<T> {
  const Cached({required this.value, this.fetchedAt});

  final T value;
  final DateTime? fetchedAt;

  /// Whether this snapshot came from a live call rather than the cache.
  bool get hasLiveConnection => fetchedAt == null;
}

/// The read-through rule shared by every cache-aware repository.
///
/// - Offline and not [refresh]: return the cache when there is one.
/// - Otherwise call [fetch] (which upserts the cache on success).
/// - On a network [ApiException] fall back to the cache when present.
/// - On a 401 report it through [onUnauthorized] (the app returns to the gate
///   while online) and still serve the cache when present, so the cached view
///   never disappears; with nothing cached the error is rethrown.
/// - On any other [ApiException] (4xx, 5xx) rethrow, leaving the cache
///   untouched.
///
/// With nothing cached and no connection there is no cache to return, so the
/// call still goes out and its error surfaces.
Future<Cached<T>> readThrough<T>({
  required bool refresh,
  required OnlineStatus online,
  required Future<Cached<T>?> Function() readCache,
  required Future<Cached<T>> Function() fetch,
  void Function()? onUnauthorized,
}) async {
  final cached = await readCache();
  if (!online.isOnline && !refresh && cached != null) return cached;
  try {
    return await fetch();
  } on ApiException catch (e) {
    if (e.isUnauthorized) {
      onUnauthorized?.call();
      if (cached != null) return cached;
    } else if (e.isNetwork && cached != null) {
      return cached;
    }
    rethrow;
  }
}
