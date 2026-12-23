import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';

/// Keeps a call alive while the app is in the background.
///
/// Android blocks the microphone for a backgrounded app; a foreground service
/// with the microphone type is the platform's sanctioned way to keep
/// capturing. [CallController] asks [start] when a call begins: a true answer
/// means backgrounding no longer pauses listening. Without it (Linux, an OS
/// refusal, tests) the call falls back to pause-and-resume.
abstract class CallBackgroundService {
  /// Whether this platform can run the service at all.
  bool get isAvailable;

  /// Starts (or updates) the service; true when it is running.
  Future<bool> start();

  /// Stops the service; idempotent.
  Future<void> stop();

  /// Fires when the user hangs up from the ongoing-call notification.
  Stream<void> get hangUpRequests;

  /// Releases the service's own resources (not the running service).
  void dispose();
}

/// The fallback on platforms without a foreground call service (Linux, iOS,
/// tests): nothing runs, so backgrounding pauses the microphone.
class UnavailableCallBackgroundService implements CallBackgroundService {
  const UnavailableCallBackgroundService();

  @override
  bool get isAvailable => false;

  @override
  Future<bool> start() async => false;

  @override
  Future<void> stop() async {}

  @override
  Stream<void> get hangUpRequests => const Stream<void>.empty();

  @override
  void dispose() {}
}

/// The Android foreground service (microphone + media playback types) that
/// keeps a call recording, detecting turns and playing replies while the app
/// is switched away, with an ongoing notification whose Hang up button ends
/// the call.
///
/// Backed by `flutter_foreground_task` (pinned 11.0.3): it already owns the
/// Android 14 service-type handling, the task isolate and the notification
/// button plumbing, so no custom Kotlin service is needed. The platform check
/// is injectable ([android]) so the class can be constructed in tests.
class ForegroundCallService implements CallBackgroundService {
  ForegroundCallService({bool? android})
    : _android = android ?? (!kIsWeb && Platform.isAndroid);

  final bool _android;
  final StreamController<void> _hangUps = StreamController<void>.broadcast();
  bool _initialized = false;

  static const List<NotificationButton> _buttons = [
    NotificationButton(id: 'hang_up', text: 'Hang up'),
  ];

  @override
  bool get isAvailable => _android;

  @override
  Stream<void> get hangUpRequests => _hangUps.stream;

  @override
  Future<bool> start() async {
    if (!_android) return false;
    _init();
    try {
      if (await FlutterForegroundTask.isRunningService) {
        await FlutterForegroundTask.updateService(
          notificationTitle: 'Asuna call in progress',
          notificationText: 'Tap to return to the call',
          notificationButtons: _buttons,
          callback: _callServiceCallback,
        );
        return true;
      }
      final result = await FlutterForegroundTask.startService(
        // Microphone keeps capture alive in the background; media playback
        // keeps the avatar's reply clips audible.
        serviceTypes: const [
          ForegroundServiceTypes.microphone,
          ForegroundServiceTypes.mediaPlayback,
        ],
        notificationTitle: 'Asuna call in progress',
        notificationText: 'Tap to return to the call',
        notificationButtons: _buttons,
        callback: _callServiceCallback,
      );
      return result is ServiceRequestSuccess;
    } catch (error) {
      debugPrint('[call/service] could not start: $error');
      return false;
    }
  }

  @override
  Future<void> stop() async {
    if (!_android) return;
    try {
      if (await FlutterForegroundTask.isRunningService) {
        await FlutterForegroundTask.stopService();
      }
    } catch (error) {
      debugPrint('[call/service] could not stop: $error');
    }
  }

  @override
  void dispose() {
    if (_initialized) {
      FlutterForegroundTask.removeTaskDataCallback(_onTaskData);
      _initialized = false;
    }
    unawaited(_hangUps.close());
  }

  void _init() {
    if (_initialized) return;
    // The task handler isolate reports back through this port (the Hang up
    // button), so it must exist before the service starts.
    FlutterForegroundTask.initCommunicationPort();
    FlutterForegroundTask.init(
      androidNotificationOptions: AndroidNotificationOptions(
        channelId: 'asuna_call',
        channelName: 'Asuna call',
        channelDescription: 'Shown while an Asuna call is in progress.',
        onlyAlertOnce: true,
      ),
      iosNotificationOptions: const IOSNotificationOptions(
        showNotification: false,
        playSound: false,
      ),
      foregroundTaskOptions: ForegroundTaskOptions(
        // The call loop runs in the main isolate; the task isolate only
        // relays notification buttons.
        eventAction: ForegroundTaskEventAction.nothing(),
        autoRunOnBoot: false,
        autoRunOnMyPackageReplaced: false,
        allowWakeLock: true,
        allowWifiLock: false,
        // The alarm-based restart stays off: a call that was hung up (or
        // ended by a 401) must never come back on its own. START_STICKY,
        // below, is what revives a call the system killed.
        allowAutoRestart: false,
        // A call outlives its task: swiping the app away must not stop the
        // service or its ongoing notification. The plugin reads this
        // preference first and returns START_STICKY when it is false, so
        // Android restarts the service after a system kill. The manifest
        // declares the same attribute for the case where no preference is
        // stored yet.
        stopWithTask: false,
      ),
    );
    FlutterForegroundTask.addTaskDataCallback(_onTaskData);
    _initialized = true;
  }

  void _onTaskData(Object data) {
    if (data is Map && data['type'] == 'hang-up') _hangUps.add(null);
  }
}

@pragma('vm:entry-point')
void _callServiceCallback() {
  FlutterForegroundTask.setTaskHandler(_CallTaskHandler());
}

/// The service isolate's handler: it does no work of its own, only forwarding
/// the notification's Hang up button to the main isolate.
class _CallTaskHandler extends TaskHandler {
  @override
  Future<void> onStart(DateTime timestamp, TaskStarter starter) async {}

  @override
  void onRepeatEvent(DateTime timestamp) {}

  @override
  Future<void> onDestroy(DateTime timestamp, bool isTimeout) async {}

  @override
  void onNotificationButtonPressed(String id) {
    if (id == 'hang_up') {
      FlutterForegroundTask.sendDataToMain({'type': 'hang-up'});
    }
  }
}
