import 'package:flutter_test/flutter_test.dart';
import 'package:perla/core/voice/record_voice_recorder.dart';
import 'package:perla/core/voice/voice_recorder.dart';

void main() {
  test('voice recording is unsupported on Linux', () {
    final recorder = createVoiceRecorder(isAndroid: false);
    expect(recorder.isSupported, isFalse);
    expect(recorder, isA<UnsupportedVoiceRecorder>());
  });

  test('voice recording is supported on Android', () {
    final recorder = createVoiceRecorder(isAndroid: true);
    expect(recorder.isSupported, isTrue);
    expect(recorder, isA<RecordVoiceRecorder>());
  });

  test('the unsupported recorder degrades gracefully', () async {
    final recorder = createVoiceRecorder(isAndroid: false);
    await recorder.start();
    expect(await recorder.stop(), isNull);
    await recorder.cancel();
  });
}
