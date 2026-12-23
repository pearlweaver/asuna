import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:asuna/core/clock.dart';
import 'package:asuna/core/notifications/flutter_notification_backend.dart';
import 'package:asuna/core/notifications/notification_backend.dart';
import 'package:asuna/data/models/reminders.dart';

/// The narrow seam for consumers that only need to raise reply notifications.
///
/// The chat and call controllers depend on this, not on [NotificationService].
abstract interface class ReplyNotifier {
  /// Asuna answered. [tier] is the conversation the answer belongs to, so a
  /// reply typed into the notification continues the right session.
  Future<void> notifyReply(String text, {int tier = 1});

  /// The turn is parked on a prompt the user has to act on; [hint] says how.
  Future<void> notifyPrompt(String text, {required String hint});
}

/// A [ReplyNotifier] that drops notifications while they are disabled.
///
/// [enabled] is read at notify time, so flipping the setting takes effect
/// immediately without rebuilding the controllers.
class GatedReplyNotifier implements ReplyNotifier {
  GatedReplyNotifier({required this.inner, required this.enabled});

  final ReplyNotifier inner;
  final bool Function() enabled;

  @override
  Future<void> notifyReply(String text, {int tier = 1}) async {
    if (!enabled()) return;
    await inner.notifyReply(text, tier: tier);
  }

  @override
  Future<void> notifyPrompt(String text, {required String hint}) async {
    if (!enabled()) return;
    await inner.notifyPrompt(text, hint: hint);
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

  /// Reminder ids are 4 hex chars, so they fit in 16 bits; the reply and
  /// prompt notifications use the next ids to never collide with one.
  static const _replyId = 0x10000;
  static const _promptId = 0x10001;

  static const _title = 'Asuna';

  /// A notification body is a glance, not the message: one line, capped.
  static const _replyMaxLength = 180;

  final NotificationBackend _backend;
  final Clock _clock;
  Timer? _timer;

  /// The body of the last notification raised: a repeated identical text is
  /// coalesced instead of alerting again (a call can repeat the same line).
  String? _lastBody;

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
  Future<void> notifyReply(String text, {int tier = 1}) async {
    final body = _notificationText(text);
    if (body.isEmpty) return;
    // The payload is what the background reply handler reads: its isolate has
    // no app state, so the tier has to travel with the notification.
    await _notify(
      id: _replyId,
      body: body,
      payload: '$replyPayloadPrefix$tier',
    );
  }

  @override
  Future<void> notifyPrompt(String text, {required String hint}) {
    final body = _notificationText(text);
    // No reply action on a prompt: the turn is parked on a question or a
    // permission, and a plain text message is not a valid answer to either.
    return _notify(
      id: _promptId,
      body: body.isEmpty ? hint : '$body · $hint',
    );
  }

  /// Shows one notification, dropping consecutive identical bodies and
  /// swallowing platform errors: notifications are best effort and a missing
  /// permission or plugin must never take the conversation down with them.
  Future<void> _notify({
    required int id,
    required String body,
    String? payload,
  }) async {
    if (body == _lastBody) return;
    try {
      await _backend.show(id: id, title: _title, body: body, payload: payload);
      _lastBody = body;
    } catch (error) {
      debugPrint('[notifications] dropped: $error');
    }
  }

  /// Collapses [text] to a single line and caps it at [_replyMaxLength].
  static String _notificationText(String text) {
    final line = text.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (line.length <= _replyMaxLength) return line;
    return '${line.substring(0, _replyMaxLength - 1)}…';
  }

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
