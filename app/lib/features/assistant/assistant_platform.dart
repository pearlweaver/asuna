import 'dart:async';
import 'dart:convert';
import 'dart:io';


import 'package:flutter/services.dart';

/// What opened the assistant sheet.
enum AssistantLaunchKind {
  /// A Home long-press / assist gesture.
  quickSheet,

  /// The "Ask Asuna" item in a text selection (ACTION_PROCESS_TEXT).
  processText,

  /// Share-to-Asuna (ACTION_SEND).
  send,
}

/// One launch of the assistant surface, as Android delivered it.
class AssistantLaunch {
  const AssistantLaunch({
    required this.kind,
    this.text,
    this.droppedImage = false,
  });

  final AssistantLaunchKind kind;

  /// The selected/shared text, when the launch carried any.
  final String? text;

  /// A shared image was dropped: Android shares it as a content URI, which
  /// the daemon's `/api/text` does not accept; the quick sheet's screenshot
  /// route is the supported image path.
  final bool droppedImage;

  /// Whether the launch can return text to the app that started it.
  bool get canReturnText => kind == AssistantLaunchKind.processText;

  Map<String, dynamic> toMap() => {
    'kind': switch (kind) {
      AssistantLaunchKind.quickSheet => 'quick-sheet',
      AssistantLaunchKind.processText => 'process-text',
      AssistantLaunchKind.send => 'send',
    },
    'text': text,
    if (droppedImage) 'droppedImage': true,
  };

  /// Parses the platform payload; unknown kinds are ignored (null).
  static AssistantLaunch? fromMap(Map<String, dynamic>? map) {
    if (map == null) return null;
    final kind = switch (map['kind']) {
      'quick-sheet' => AssistantLaunchKind.quickSheet,
      'process-text' => AssistantLaunchKind.processText,
      'send' => AssistantLaunchKind.send,
      _ => null,
    };
    if (kind == null) return null;
    return AssistantLaunch(
      kind: kind,
      text: map['text'] as String?,
      droppedImage: map['droppedImage'] == true,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is AssistantLaunch &&
      other.kind == kind &&
      other.text == text &&
      other.droppedImage == droppedImage;

  @override
  int get hashCode => Object.hash(kind, text, droppedImage);

  @override
  String toString() => 'AssistantLaunch($kind, ${text ?? ''})';
}

/// The Android assistant surfaces: launch intents, the default-assistant
/// role and consented screenshots.
///
/// A seam, so the quick sheet is testable with a fake and Linux simply has no
/// assistant integration ([isSupported] false, every method a no-op).
abstract class AssistantPlatform {
  /// Whether this platform has the Android assistant surfaces at all.
  bool get isSupported;

  /// Launch requests that arrive while the app is running.
  Stream<AssistantLaunch> get launches;

  /// The intent that started the app, consumed once.
  Future<AssistantLaunch?> initialLaunch();

  /// Whether Asuna currently holds the assistant role.
  Future<bool> isAssistantRoleHeld();

  /// Asks for the assistant role; resolves with whether it was granted.
  /// Falls back to the system assistant settings when the role is missing.
  Future<bool> requestAssistantRole();

  /// Opens the system assistant settings (the fallback path).
  Future<void> openAssistantSettings();

  /// One consented screenshot as PNG bytes, or null when the user declined.
  Future<Uint8List?> captureScreenshot();

  /// Returns [text] to the app that launched ACTION_PROCESS_TEXT and closes.
  Future<void> finishWithText(String text);

  /// Closes the activity without a result.
  Future<void> finish();
}

/// [AssistantPlatform] over the `asuna/assistant` method channel.
class MethodChannelAssistantPlatform implements AssistantPlatform {
  MethodChannelAssistantPlatform({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel('asuna/assistant') {
    _channel.setMethodCallHandler(_onCall);
  }

  final MethodChannel _channel;
  final StreamController<AssistantLaunch> _launches =
      StreamController<AssistantLaunch>.broadcast();

  Future<dynamic> _onCall(MethodCall call) async {
    if (call.method == 'launch') {
      final launch = AssistantLaunch.fromMap(_asMap(call.arguments));
      if (launch != null) _launches.add(launch);
    }
    return null;
  }

  static Map<String, dynamic>? _asMap(Object? value) =>
      value is Map ? Map<String, dynamic>.from(value) : null;

  @override
  bool get isSupported => true;

  @override
  Stream<AssistantLaunch> get launches => _launches.stream;

  @override
  Future<AssistantLaunch?> initialLaunch() async =>
      AssistantLaunch.fromMap(_asMap(await _channel.invokeMethod('initialLaunch')));

  @override
  Future<bool> isAssistantRoleHeld() async =>
      await _channel.invokeMethod<bool>('assistantRoleHeld') ?? false;

  @override
  Future<bool> requestAssistantRole() async =>
      await _channel.invokeMethod<bool>('requestAssistantRole') ?? false;

  @override
  Future<void> openAssistantSettings() =>
      _channel.invokeMethod('openAssistantSettings');

  @override
  Future<Uint8List?> captureScreenshot() async {
    final encoded = await _channel.invokeMethod<String>('captureScreenshot');
    if (encoded == null) return null;
    return base64Decode(encoded);
  }

  @override
  Future<void> finishWithText(String text) =>
      _channel.invokeMethod('finishWithText', {'text': text});

  @override
  Future<void> finish() => _channel.invokeMethod('finish');
}

/// The no-op platform for every non-Android target (Linux desktop).
class UnsupportedAssistantPlatform implements AssistantPlatform {
  const UnsupportedAssistantPlatform();

  @override
  bool get isSupported => false;

  @override
  Stream<AssistantLaunch> get launches => const Stream<AssistantLaunch>.empty();

  @override
  Future<AssistantLaunch?> initialLaunch() async => null;

  @override
  Future<bool> isAssistantRoleHeld() async => false;

  @override
  Future<bool> requestAssistantRole() async => false;

  @override
  Future<void> openAssistantSettings() async {}

  @override
  Future<Uint8List?> captureScreenshot() async => null;

  @override
  Future<void> finishWithText(String text) async {}

  @override
  Future<void> finish() async {}
}

/// The platform's assistant surfaces: Android has them, everything else
/// gets the no-op implementation.
AssistantPlatform createAssistantPlatform({required bool isAndroid}) =>
    isAndroid
    ? MethodChannelAssistantPlatform()
    : const UnsupportedAssistantPlatform();

/// Whether the app runs on Android (kept injectable for tests).
bool get isAndroidPlatform => Platform.isAndroid;
