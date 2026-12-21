import 'dart:async';

import 'package:perla/core/api/api_client.dart';
import 'package:perla/core/api/endpoints.dart';
import 'package:perla/core/clock.dart';

/// Daemon reachability as last observed by [ConnectivityController].
enum DaemonStatus {
  /// No check has finished yet.
  unknown,

  /// The daemon answered its health endpoint.
  online,

  /// The daemon did not answer.
  offline,
}

/// The narrow reachability seam repositories depend on.
///
/// Tests fake this instead of the concrete controller.
abstract class OnlineStatus {
  bool get isOnline;
}

/// Polls the daemon's health endpoint and publishes its reachability.
///
/// Reachability of the daemon is the source of truth, not internet
/// connectivity: every check is a `GET /api/health`, and any failure
/// (transport error, timeout or an error status) means offline.
class ConnectivityController implements OnlineStatus {
  ConnectivityController({
    required ApiClient api,
    Clock clock = const SystemClock(),
    Duration interval = const Duration(seconds: 30),
    Duration healthTimeout = const Duration(seconds: 5),
  }) : this._(api, interval, healthTimeout);

  ConnectivityController._(
    this._api,
    this._interval,
    this._healthTimeout,
  );

  final ApiClient _api;
  final Duration _interval;
  final Duration _healthTimeout;
  final StreamController<DaemonStatus> _changes =
      StreamController<DaemonStatus>.broadcast();

  DaemonStatus _status = DaemonStatus.unknown;
  Timer? _timer;

  @override
  bool get isOnline => _status == DaemonStatus.online;

  /// The last observed reachability.
  DaemonStatus get status => _status;

  /// Status transitions, for the UI and for refresh-on-reconnect.
  Stream<DaemonStatus> get changes => _changes.stream;

  /// Checks the daemon once; never throws.
  Future<void> checkNow() async {
    DaemonStatus next;
    try {
      await _api.getJson(Api.health).timeout(_healthTimeout);
      next = DaemonStatus.online;
    } catch (_) {
      next = DaemonStatus.offline;
    }
    _setStatus(next);
  }

  /// Checks now, then keeps checking every `interval` until [stop].
  void start() {
    if (_timer != null) return;
    unawaited(checkNow());
    _timer = Timer.periodic(_interval, (_) => unawaited(checkNow()));
  }

  /// Cancels the periodic checks.
  void stop() {
    _timer?.cancel();
    _timer = null;
  }

  void _setStatus(DaemonStatus next) {
    if (next == _status) return;
    _status = next;
    _changes.add(next);
  }
}
