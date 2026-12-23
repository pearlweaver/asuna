/// A notification the platform still holds scheduled (or shown) with [id].
class PendingNotification {
  const PendingNotification({required this.id, this.payload});

  final int id;
  final String? payload;
}

/// Payload prefix of a reply notification: `reply:<tier>`.
///
/// The inline reply action's text is sent to the tier's conversation, and the
/// background handler runs in its own isolate with no app state, so the tier
/// travels in the payload. The backend turns the prefix into the reply action.
const String replyPayloadPrefix = 'reply:';

/// The action id of the notification's inline reply.
const String replyActionId = 'asuna-reply';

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
