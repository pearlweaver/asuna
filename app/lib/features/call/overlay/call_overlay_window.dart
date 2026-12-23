import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_overlay_window/flutter_overlay_window.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'call_overlay_layout.dart';

/// The Android window that floats the call bubble over other apps.
///
/// A seam like [CallBackgroundService]: the call screen talks to this
/// interface, tests use a fake, and on platforms without the window (Linux)
/// [UnavailableCallOverlayWindow] answers "not supported" without ever
/// touching a plugin channel.
///
/// The window is only the surface. The call stays in the main isolate and the
/// overlay is a view of it, fed over [IsolateOverlayChannel] (see
/// `call_overlay_protocol.dart` for the wire format).
abstract interface class CallOverlayWindow {
  /// Whether this platform can float a bubble at all.
  bool get isSupported;

  /// Whether "display over other apps" is granted (SYSTEM_ALERT_WINDOW).
  Future<bool> hasPermission();

  /// Opens the system "display over other apps" settings page and resolves
  /// with the permission's state when the user comes back.
  Future<bool> requestPermission();

  /// Creates (or re-attaches) the overlay window for this call.
  Future<void> show();

  /// Removes the overlay window; idempotent.
  Future<void> close();

  /// Brings Asuna's activity back to the front (the bubble's tap).
  Future<void> bringAppToFront();
}

/// The fallback where no overlay can exist (Linux, tests): every action is a
/// no-op and [isSupported] is false, so callers skip the whole feature.
class UnavailableCallOverlayWindow implements CallOverlayWindow {
  const UnavailableCallOverlayWindow();

  @override
  bool get isSupported => false;

  @override
  Future<bool> hasPermission() async => false;

  @override
  Future<bool> requestPermission() async => false;

  @override
  Future<void> show() async {}

  @override
  Future<void> close() async {}

  @override
  Future<void> bringAppToFront() async {}
}

/// [CallOverlayWindow] backed by `flutter_overlay_window` (pinned 1.0.2) and
/// a small method channel for bringing the activity back.
///
/// The plugin owns the hard Android parts: the SYSTEM_ALERT_WINDOW settings
/// flow, the `TYPE_APPLICATION_OVERLAY` window, its drag, edge clamping and
/// the second Flutter engine the bubble renders in. Writing that natively in
/// the existing foreground service would mean a custom WindowManager view, a
/// second engine and its own drag handling - more untestable native code for
/// the same result. The plugin's extra service is a second foreground service
/// during a call, accepted because it is the plugin's supported lifecycle and
/// is stopped with the call.
class AndroidCallOverlayWindow implements CallOverlayWindow {
  static const MethodChannel _appChannel = MethodChannel('asuna/call_overlay');

  @override
  bool get isSupported => !kIsWeb && Platform.isAndroid;

  @override
  Future<bool> hasPermission() async {
    if (!isSupported) return false;
    try {
      return await FlutterOverlayWindow.isPermissionGranted();
    } on Object catch (error) {
      debugPrint('[call/overlay] permission check failed: $error');
      return false;
    }
  }

  @override
  Future<bool> requestPermission() async {
    if (!isSupported) return false;
    try {
      return await FlutterOverlayWindow.requestPermission() ?? false;
    } on Object catch (error) {
      debugPrint('[call/overlay] permission request failed: $error');
      return false;
    }
  }

  @override
  Future<void> show() async {
    if (!isSupported) return;
    try {
      await FlutterOverlayWindow.showOverlay(
        width: CallOverlayLayout.headOnlyWidth,
        height: CallOverlayLayout.headOnlyHeight,
        alignment: OverlayAlignment.centerRight,
        // Not focusable: the bubble never takes keyboard focus from the app
        // below. Touch events inside its small rectangle still reach it.
        flag: OverlayFlag.defaultFlag,
        // The plugin drags the whole window; taps keep working because it
        // only starts a drag after the touch slop.
        enableDrag: true,
        positionGravity: PositionGravity.none,
        overlayTitle: 'Asuna call in progress',
        overlayContent: 'The floating bubble follows your call',
      );
    } on Object catch (error) {
      debugPrint('[call/overlay] could not show the bubble: $error');
    }
  }

  @override
  Future<void> close() async {
    if (!isSupported) return;
    try {
      await FlutterOverlayWindow.closeOverlay();
    } on Object catch (error) {
      debugPrint('[call/overlay] could not close the bubble: $error');
    }
  }

  @override
  Future<void> bringAppToFront() async {
    if (!isSupported) return;
    try {
      await _appChannel.invokeMethod<void>('bringToFront');
    } on Object catch (error) {
      debugPrint('[call/overlay] could not return to the app: $error');
    }
  }
}

/// The overlay window for this platform: the real one on Android, the no-op
/// elsewhere.
final callOverlayWindowProvider = Provider<CallOverlayWindow>((ref) {
  const unavailable = UnavailableCallOverlayWindow();
  if (kIsWeb || !Platform.isAndroid) return unavailable;
  return AndroidCallOverlayWindow();
});
