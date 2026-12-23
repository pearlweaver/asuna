// The Android foreground-service wrapper: what it asks the plugin for, when
// it stops, and how the notification's Hang up button reaches the call. The
// plugin's platform interface is faked here - no device, no method channel.
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:flutter_foreground_task/flutter_foreground_task_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:asuna/features/call/call_background_service.dart';

/// Records service calls instead of starting a real Android service.
class _FakeForegroundPlatform extends FlutterForegroundTaskPlatform {
  bool running = false;
  int starts = 0;
  int updates = 0;
  int stops = 0;
  Object? startError;

  List<ForegroundServiceTypes>? serviceTypes;
  ForegroundTaskOptions? options;
  String? notificationTitle;
  String? notificationText;
  List<NotificationButton>? notificationButtons;

  @override
  Future<void> startService({
    required AndroidNotificationOptions androidNotificationOptions,
    required IOSNotificationOptions iosNotificationOptions,
    required ForegroundTaskOptions foregroundTaskOptions,
    int? serviceId,
    List<ForegroundServiceTypes>? serviceTypes,
    required String notificationTitle,
    required String notificationText,
    NotificationIcon? notificationIcon,
    List<NotificationButton>? notificationButtons,
    String? notificationInitialRoute,
    Function? callback,
  }) async {
    final error = startError;
    if (error != null) throw error;
    starts++;
    running = true;
    this.serviceTypes = serviceTypes;
    options = foregroundTaskOptions;
    this.notificationTitle = notificationTitle;
    this.notificationText = notificationText;
    this.notificationButtons = notificationButtons;
  }

  @override
  Future<void> updateService({
    ForegroundTaskOptions? foregroundTaskOptions,
    String? notificationTitle,
    String? notificationText,
    NotificationIcon? notificationIcon,
    List<NotificationButton>? notificationButtons,
    String? notificationInitialRoute,
    Function? callback,
  }) async {
    updates++;
    this.notificationTitle = notificationTitle;
    this.notificationText = notificationText;
    this.notificationButtons = notificationButtons;
  }

  @override
  Future<void> stopService() async {
    stops++;
    running = false;
  }

  @override
  Future<bool> get isRunningService async => running;
}

void main() {
  late _FakeForegroundPlatform platform;

  setUp(() {
    platform = _FakeForegroundPlatform();
    FlutterForegroundTaskPlatform.instance = platform;
    FlutterForegroundTask.resetStatic();
  });

  tearDown(() {
    FlutterForegroundTask.resetStatic();
  });

  test('off Android it reports unavailable and never touches the plugin',
      () async {
    final service = ForegroundCallService(android: false);
    addTearDown(service.dispose);

    expect(service.isAvailable, isFalse);
    expect(await service.start(), isFalse);
    await service.stop();
    expect(platform.starts, 0);
    expect(platform.stops, 0);
  });

  test('a call starts a microphone + media playback service with a Hang up '
      'button', () async {
    final service = ForegroundCallService(android: true);
    addTearDown(service.dispose);

    expect(service.isAvailable, isTrue);
    expect(await service.start(), isTrue);
    expect(platform.starts, 1);
    expect(platform.running, isTrue);
    expect(
      platform.serviceTypes,
      containsAll([
        ForegroundServiceTypes.microphone,
        ForegroundServiceTypes.mediaPlayback,
      ]),
    );
    expect(platform.notificationTitle, 'Asuna call in progress');
    expect(platform.notificationButtons!.single.id, 'hang_up');
    expect(platform.notificationButtons!.single.text, 'Hang up');
  });

  test('starting an already running service updates its notification',
      () async {
    final service = ForegroundCallService(android: true);
    addTearDown(service.dispose);
    await service.start();

    expect(await service.start(), isTrue);
    expect(platform.starts, 1, reason: 'no second service');
    expect(platform.updates, 1);
  });

  test('the service is configured to outlive its task', () async {
    final service = ForegroundCallService(android: true);
    addTearDown(service.dispose);

    await service.start();

    // The plugin's persisted preference overrides android:stopWithTask in
    // the manifest, and with it false the plugin returns START_STICKY.
    expect(platform.options!.stopWithTask, isFalse);
    expect(platform.options!.allowAutoRestart, isFalse,
        reason: 'a handled hang-up must never be resurrected');
  });

  test('stop ends the running service and is idempotent', () async {
    final service = ForegroundCallService(android: true);
    addTearDown(service.dispose);
    await service.start();

    await service.stop();
    expect(platform.stops, 1);
    expect(platform.running, isFalse);

    await service.stop();
    expect(platform.stops, 1, reason: 'nothing is running to stop');
  });

  test('a refused start reports false instead of throwing', () async {
    platform.startError = StateError('not allowed to start');
    final service = ForegroundCallService(android: true);
    addTearDown(service.dispose);

    expect(await service.start(), isFalse);
  });

  test('the notification Hang up button surfaces on hangUpRequests', () async {
    final service = ForegroundCallService(android: true);
    addTearDown(service.dispose);
    await service.start();

    final hangUp = service.hangUpRequests.first;
    // What the task handler does when the button is pressed.
    FlutterForegroundTask.sendDataToMain({'type': 'hang-up'});

    await expectLater(hangUp, completes);
  });

  test('other task data does not hang up', () async {
    final service = ForegroundCallService(android: true);
    addTearDown(service.dispose);
    await service.start();

    final events = <void>[];
    final sub = service.hangUpRequests.listen(events.add);
    addTearDown(sub.cancel);
    FlutterForegroundTask.sendDataToMain({'type': 'something-else'});
    FlutterForegroundTask.sendDataToMain({'type': 'hang-up'});
    await pumpEventQueue();

    expect(events, hasLength(1));
  });
}
