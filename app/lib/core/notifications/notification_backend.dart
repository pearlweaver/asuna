/// A notification the platform still holds scheduled (or shown) with [id].
class PendingNotification {
  const PendingNotification({required this.id, this.payload});

  final int id;
  final String? payload;
}

/// The platform seam for local notifications.
///
/// [NotificationService] owns the scheduling policy; implementations only
/// talk to the operating system.
abstract class NotificationBackend {
  /// Whether the platform can schedule a notification for later while the
  /// app is not running.
  bool get supportsScheduling;

  Future<void> init();

  Future<void> zonedSchedule({
    required int id,
    required String title,
    required String body,
    required String payload,
    required DateTime when,
  });

  Future<void> show({
    required int id,
    required String title,
    required String body,
    String? payload,
  });

  Future<List<PendingNotification>> pending();

  Future<void> cancel(int id);
}
