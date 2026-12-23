import 'dart:async';

import 'package:audio_session/audio_session.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

/// The device services a call needs besides the mic and the avatar: keeping
/// the screen awake and owning the audio session (focus and interruptions).
///
/// A seam, so the call screen can be widget-tested without plugins; the
/// device implementation is [DeviceCallPlatform].
abstract class CallPlatform {
  /// Keeps the screen on for the call's duration.
  Future<void> acquireWakeLock();

  /// Releases the wake lock (idempotent).
  Future<void> releaseWakeLock();

  /// Configures and activates the speech audio session.
  Future<void> beginAudioSession();

  /// Deactivates the audio session and stops listening for interruptions.
  Future<void> endAudioSession();

  /// Interruptions while a call is active: an incoming call or another app
  /// taking the audio focus.
  Stream<void> get interruptions;
}

/// The audio session one call runs on: voice communication in both
/// directions, so playback (greeting, reply clips) and the mic share one
/// focus instead of each plugin asking for its own.
const AudioSessionConfiguration callAudioSessionConfiguration =
    AudioSessionConfiguration(
      // iOS: a call plays and records at once, on the speaker by default.
      avAudioSessionCategory: AVAudioSessionCategory.playAndRecord,
      avAudioSessionCategoryOptions:
          AVAudioSessionCategoryOptions.defaultToSpeaker,
      avAudioSessionMode: AVAudioSessionMode.voiceChat,
      // Android: a call is voice communication, not media playback.
      androidAudioAttributes: AndroidAudioAttributes(
        contentType: AndroidAudioContentType.speech,
        usage: AndroidAudioUsage.voiceCommunication,
      ),
      androidAudioFocusGainType: AndroidAudioFocusGainType.gain,
      // A can-duck event stays a duck (a navigation prompt dipping the
      // volume) instead of being reported as a pause. `willPauseWhenDucked`
      // would turn every duck into an interruption the call ends for.
      androidWillPauseWhenDucked: false,
    );

/// [CallPlatform] backed by `wakelock_plus` and `audio_session`.
class DeviceCallPlatform implements CallPlatform {
  final StreamController<void> _interruptions =
      StreamController<void>.broadcast();

  AudioSession? _session;
  StreamSubscription<AudioInterruptionEvent>? _interruptionEvents;
  bool _wakeLock = false;

  @override
  Stream<void> get interruptions => _interruptions.stream;

  /// Whether an audio-session event is a focus loss the call must react to.
  ///
  /// Only a begin counts: an end is the other app letting go. A duck is a
  /// volume dip, not a loss. Both `pause` (an incoming call or another app
  /// taking focus temporarily) and `unknown` (permanent loss) are real; the
  /// controller decides whether one was caused by the call's own audio.
  static bool forwardsInterruption(AudioInterruptionEvent event) =>
      event.begin && event.type != AudioInterruptionType.duck;

  @override
  Future<void> acquireWakeLock() async {
    if (_wakeLock) return;
    try {
      await WakelockPlus.enable();
      _wakeLock = true;
    } catch (_) {
      // Unsupported platforms simply keep their normal screen timeout.
    }
  }

  @override
  Future<void> releaseWakeLock() async {
    if (!_wakeLock) return;
    _wakeLock = false;
    try {
      await WakelockPlus.disable();
    } catch (_) {
      // Nothing to release where enabling was unsupported.
    }
  }

  @override
  Future<void> beginAudioSession() async {
    try {
      final session = await AudioSession.instance;
      await session.configure(callAudioSessionConfiguration);
      await session.setActive(true);
      _interruptionEvents ??= session.interruptionEventStream.listen((event) {
        if (!forwardsInterruption(event)) return;
        _interruptions.add(null);
      });
      _session = session;
    } catch (_) {
      // Without an audio session the call still works, just without focus.
    }
  }

  @override
  Future<void> endAudioSession() async {
    await _interruptionEvents?.cancel();
    _interruptionEvents = null;
    final session = _session;
    _session = null;
    try {
      await session?.setActive(false);
    } catch (_) {
      // The session may already be gone.
    }
  }

  /// Closes the interruption stream; the provider calls it on dispose.
  void dispose() {
    unawaited(_interruptions.close());
  }
}

/// Device services for one call; tests override it with a fake.
final callPlatformProvider = Provider<CallPlatform>((ref) {
  final platform = DeviceCallPlatform();
  ref.onDispose(platform.dispose);
  return platform;
});
