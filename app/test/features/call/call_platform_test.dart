// The device audio seam: what a call configures and which raw audio-session
// events reach the state machine. No plugin is touched - the configuration and
// the event filter are pure.
import 'package:audio_session/audio_session.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:asuna/features/call/call_platform.dart';

void main() {
  test('a call configures one voice-communication session', () {
    final config = callAudioSessionConfiguration;
    expect(
      config.androidAudioAttributes!.usage,
      AndroidAudioUsage.voiceCommunication,
    );
    expect(
      config.androidAudioAttributes!.contentType,
      AndroidAudioContentType.speech,
    );
    expect(config.avAudioSessionCategory, AVAudioSessionCategory.playAndRecord);
    expect(config.avAudioSessionMode, AVAudioSessionMode.voiceChat);
    expect(
      config.androidWillPauseWhenDucked,
      isFalse,
      reason: 'a duck must stay a duck, not become a pause the call ends for',
    );
  });

  test('only a begin that is not a duck reaches the call', () {
    bool forwards(bool begin, AudioInterruptionType type) =>
        DeviceCallPlatform.forwardsInterruption(
          AudioInterruptionEvent(begin, type),
        );

    // A real incoming call (`pause`) or another app taking focus (`unknown`).
    expect(forwards(true, AudioInterruptionType.pause), isTrue);
    expect(forwards(true, AudioInterruptionType.unknown), isTrue);
    // A volume dip and the end of an interruption are not focus losses.
    expect(forwards(true, AudioInterruptionType.duck), isFalse);
    expect(forwards(false, AudioInterruptionType.pause), isFalse);
    expect(forwards(false, AudioInterruptionType.unknown), isFalse);
  });
}
