// The Android side of the call service: the plugin does not declare the
// service, the app manifest does. A swipe-away must not stop it, so the
// service is declared with android:stopWithTask="false" - Android 11 keeps a
// foreground service running when its task is removed, and the plugin then
// returns START_STICKY so Android restarts it after a system kill.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// The app manifest, found from the package root (where `flutter test` runs)
/// or from the repository root.
File manifestFile() {
  var dir = Directory.current;
  for (var i = 0; i < 4; i++) {
    final file = File('${dir.path}/android/app/src/main/AndroidManifest.xml');
    if (file.existsSync()) return file;
    dir = dir.parent;
  }
  fail('AndroidManifest.xml not found from ${Directory.current.path}');
}

void main() {
  test('the call service is declared to survive task removal', () {
    final manifest = manifestFile().readAsStringSync();

    expect(
      manifest,
      contains(
        'com.pravera.flutter_foreground_task.service.ForegroundService',
      ),
    );
    expect(manifest, contains('android:foregroundServiceType="microphone|mediaPlayback"'));
    expect(manifest, contains('android:stopWithTask="false"'),
        reason: 'swiping the app away must not stop the call service');
    expect(manifest, isNot(contains('android:stopWithTask="true"')));
    expect(
      manifest,
      contains('android.permission.FOREGROUND_SERVICE_MICROPHONE'),
    );
  });

  test('the floating call bubble declares its permission and service', () {
    final manifest = manifestFile().readAsStringSync();

    expect(manifest, contains('android.permission.SYSTEM_ALERT_WINDOW'),
        reason: 'the bubble is drawn over other apps');
    expect(manifest, contains('android.permission.FOREGROUND_SERVICE_SPECIAL_USE'));
    expect(
      manifest,
      contains(
        'flutter.overlay.window.flutter_overlay_window.OverlayService',
      ),
    );
    expect(manifest, contains('android:foregroundServiceType="specialUse"'));
  });
}
