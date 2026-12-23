import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_timezone/flutter_timezone.dart';
import 'package:asuna/core/notifications/notification_backend.dart';
import 'package:asuna/core/notifications/notification_reply.dart';
import 'package:timezone/data/latest_all.dart' as tzdata;
import 'package:timezone/timezone.dart' as tz;

/// [NotificationBackend] backed by `flutter_local_notifications`.
///
/// Payloads are opaque here and stored verbatim; callers namespace them
/// (the reminder service uses `reminder:<id>`).
class FlutterNotificationBackend implements NotificationBackend {
  FlutterNotificationBackend({FlutterLocalNotificationsPlugin? plugin})
    : _plugin = plugin ?? FlutterLocalNotificationsPlugin();

  static const _channelId = 'asuna_main';
  static const _channelName = 'Asuna';
  static const _channelDescription = 'Reminders and companion replies';

  static const _details = NotificationDetails(
    android: AndroidNotificationDetails(
      _channelId,
      _channelName,
      channelDescription: _channelDescription,
      importance: Importance.high,
      priority: Priority.high,
    ),
    linux: LinuxNotificationDetails(),
  );

  /// The details for one notification: reply notifications carry the inline
  /// text reply action (see [replyPayloadPrefix]), everything else - reminders
  /// included - is plain.
  static NotificationDetails detailsFor(String? payload) {
    final isReply = payload != null && payload.startsWith(replyPayloadPrefix);
    if (!isReply) return _details;
    return const NotificationDetails(
      android: AndroidNotificationDetails(
        _channelId,
        _channelName,
        channelDescription: _channelDescription,
        importance: Importance.high,
        priority: Priority.high,
        actions: [
          AndroidNotificationAction(
            replyActionId,
            'Reply',
            // The reply is typed into the notification itself; the text comes
            // back to [notificationTapBackground] in its own isolate.
            inputs: [AndroidNotificationActionInput(label: 'Reply to Asuna')],
            showsUserInterface: false,
            cancelNotification: true,
          ),
        ],
      ),
      linux: LinuxNotificationDetails(),
    );
  }

  final FlutterLocalNotificationsPlugin _plugin;

  /// Android schedules in the background; the Linux plugin only shows
  /// notifications while the app runs.
  @override
  bool get supportsScheduling => defaultTargetPlatform != TargetPlatform.linux;

  @override
  Future<void> init() async {
    tzdata.initializeTimeZones();
    final localTimezone = await FlutterTimezone.getLocalTimezone();
    tz.setLocalLocation(tz.getLocation(localTimezone));

    await _plugin.initialize(
      settings: const InitializationSettings(
        android: AndroidInitializationSettings('@mipmap/ic_launcher'),
        linux: LinuxInitializationSettings(defaultActionName: 'Open Asuna'),
      ),
      // An inline reply runs with the app possibly dead: the callback is a
      // top-level entry point in its own isolate (notification_reply.dart).
      onDidReceiveBackgroundNotificationResponse: notificationTapBackground,
    );
    await _plugin
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >()
        ?.requestNotificationsPermission();
  }

  @override
  Future<void> zonedSchedule({
    required int id,
    required String title,
    required String body,
    required String payload,
    required DateTime when,
  }) => _plugin.zonedSchedule(
    id: id,
    title: title,
    body: body,
    payload: payload,
    scheduledDate: tz.TZDateTime.from(when, tz.local),
    notificationDetails: detailsFor(payload),
    // Inexact needs no SCHEDULE_EXACT_ALARM permission; reminders only need
    // minute-level accuracy.
    androidScheduleMode: AndroidScheduleMode.inexactAllowWhileIdle,
  );

  @override
  Future<void> show({
    required int id,
    required String title,
    required String body,
    String? payload,
  }) => _plugin.show(
    id: id,
    title: title,
    body: body,
    payload: payload,
    notificationDetails: detailsFor(payload),
  );

  @override
  Future<List<PendingNotification>> pending() async {
    // The Linux plugin cannot schedule, so nothing ever is pending there
    // (and the platform implementation does not implement this call).
    if (!supportsScheduling) return const [];
    final requests = await _plugin.pendingNotificationRequests();
    return [
      for (final request in requests)
        PendingNotification(id: request.id, payload: request.payload),
    ];
  }

  @override
  Future<void> cancel(int id) => _plugin.cancel(id: id);
}
