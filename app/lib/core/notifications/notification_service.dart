import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:perla/core/clock.dart';
import 'package:perla/core/notifications/flutter_notification_backend.dart';
import 'package:perla/core/notifications/notification_backend.dart';
import 'package:perla/data/models/reminders.dart';

/// The narrow seam for consumers that only need to raise reply notifications.
///
/// The chat controller depends on this, not on [NotificationService].
abstract interface class ReplyNotifier {
  Future<void> notifyReply(String text);
}

/// A [ReplyNotifier] that drops replies while notifications are disabled.
///
/// [enabled] is read at notify time, so flipping the setting takes effect
/// immediately without rebuilding the chat controller.
class GatedReplyNotifier implements ReplyNotifier {
  GatedReplyNotifier({required this.inner, required this.enabled});

  final ReplyNotifier inner;
  final bool Function() enabled;

  @override
  Future<void> notifyReply(String text) async {
    if (!enabled()) return;
    await inner.notifyReply(text);
  }
}

/// Turns reminder buckets and chat replies into local notifications.
///
/// Rescheduling is stateless: every [syncReminders] cancels whatever reminder
/// notifications the platform still holds and schedules the current pending
/// ones again, so no ids are ever persisted on the app side.
class NotificationService implements ReplyNotifier {
  NotificationService({
    required NotificationBackend backend,
    required Clock clock,
  }) : this._(backend, clock);

  NotificationService._(this._backend, this._clock);

  /// Payload prefix marking a notification as a reminder.
  static const reminderPayloadPrefix = 'reminder:';

  /// Reminder ids are 4 hex chars, so they fit in 16 bits; the reply
  /// notification uses the next id to never collide with one.
  static const _replyId = 0x10000;

  static const _title = 'Perla';
  static const _replyMaxLength = 120;

  final NotificationBackend _backend;
  final Clock _clock;
  Timer? _timer;

  /// The notification id for a reminder: its hex id as an integer.
  static int notificationIdFor(String reminderId) =>
      int.parse(reminderId, radix: 16);

  Future<void> init() => _backend.init();

  /// Makes the platform's reminder notifications match [buckets].
  Future<void> syncReminders(ReminderBuckets buckets) async {
    _timer?.cancel();
    _timer = null;

    for (final notification in await _backend.pending()) {
      final payload = notification.payload;
      if (payload != null && payload.startsWith(reminderPayloadPrefix)) {
        await _backend.cancel(notification.id);
      }
    }

    final now = _clock.now();
    final upcoming = <({DateTime due, Reminder reminder})>[];
    for (final reminder in buckets.pending) {
      final due = DateTime.tryParse(reminder.due);
      if (due == null || !due.isAfter(now)) continue;
      upcoming.add((due: due, reminder: reminder));
    }
    upcoming.sort((a, b) => a.due.compareTo(b.due));

    if (_backend.supportsScheduling) {
      for (final entry in upcoming) {
        await _backend.zonedSchedule(
          id: notificationIdFor(entry.reminder.id),
          title: _title,
          body: entry.reminder.text,
          payload: '$reminderPayloadPrefix${entry.reminder.id}',
          when: entry.due,
        );
      }
      return;
    }

    // The platform cannot schedule: remind from memory while the app runs,
    // keeping at most one timer armed for the next due reminder.
    _armNext(upcoming);
  }

  @override
  Future<void> notifyReply(String text) => _backend.show(
    id: _replyId,
    title: _title,
    body: text.length <= _replyMaxLength
        ? text
        : text.substring(0, _replyMaxLength),
  );

  void _armNext(List<({DateTime due, Reminder reminder})> upcoming) {
    _timer?.cancel();
    _timer = null;
    if (upcoming.isEmpty) return;

    final next = upcoming.first;
    final delay = next.due.difference(_clock.now());
    _timer = Timer(delay.isNegative ? Duration.zero : delay, () {
      unawaited(
        _backend.show(
          id: notificationIdFor(next.reminder.id),
          title: _title,
          body: next.reminder.text,
          payload: '$reminderPayloadPrefix${next.reminder.id}',
        ),
      );
      _armNext(upcoming.sublist(1));
    });
  }

  /// Cancels the in-memory timer, if any.
  void dispose() {
    _timer?.cancel();
    _timer = null;
  }
}

/// The app-wide notification service.
///
/// Startup overrides this provider with a service backed by the real
/// platform; tests override it with a fake backend.
final notificationServiceProvider = Provider<NotificationService>(
  (ref) => NotificationService(
    backend: FlutterNotificationBackend(),
    clock: const SystemClock(),
  ),
);
