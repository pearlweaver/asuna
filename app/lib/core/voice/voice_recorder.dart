import 'package:asuna/core/voice/record_voice_recorder.dart';

/// Captures the user's voice into a local audio file.
///
/// The UI checks [isSupported] before offering the microphone; on platforms
/// without a recorder the methods degrade to no-ops.
abstract class VoiceRecorder {
  /// Whether this platform can record at all.
  bool get isSupported;

  /// Starts a new recording session.
  ///
  /// [requestAudioFocus] is false when the caller already owns the audio
  /// session (a call): a recorder that requests focus again would interrupt
  /// the very session it records for.
  Future<void> start({bool requestAudioFocus = true});

  /// Stops the session and returns the recorded file path, if any.
  Future<String?> stop();

  /// Stops the session and discards the recording.
  Future<void> cancel();

  /// Input-level samples while recording, as linear RMS in 0..1.
  ///
  /// Call mode feeds these to its turn detector. Platforms that cannot
  /// measure the input simply return an empty stream (call mode is
  /// Android-only anyway).
  Stream<double> amplitudes({
    Duration interval = const Duration(milliseconds: 50),
  }) => const Stream<double>.empty();
}

/// Thrown when the platform refused microphone access.
///
/// [toString] is exactly the copy the composer shows, so a caller that only
/// surfaces `error.toString()` still reads well.
class MicrophonePermissionDenied implements Exception {
  const MicrophonePermissionDenied();

  @override
  String toString() => 'Microphone permission denied';
}

/// The recorder used where no microphone capture exists (Linux).
class UnsupportedVoiceRecorder implements VoiceRecorder {
  const UnsupportedVoiceRecorder();

  @override
  bool get isSupported => false;

  @override
  Future<void> start({bool requestAudioFocus = true}) async {}

  @override
  Future<String?> stop() async => null;

  @override
  Future<void> cancel() async {}

  @override
  Stream<double> amplitudes({
    Duration interval = const Duration(milliseconds: 50),
  }) => const Stream<double>.empty();
}

/// Picks the platform recorder: `record` on Android, none on Linux.
VoiceRecorder createVoiceRecorder({required bool isAndroid}) =>
    isAndroid ? RecordVoiceRecorder() : const UnsupportedVoiceRecorder();
