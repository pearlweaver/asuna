import 'dart:math' as math;

import 'package:path_provider/path_provider.dart';
import 'package:asuna/core/voice/voice_recorder.dart';
import 'package:record/record.dart';

/// Android voice capture backed by the `record` plugin.
///
/// Records AAC-LC into an `.m4a` file in the app's temporary directory. The
/// daemon sniffs the uploaded content with ffmpeg, so if whisper ever rejects
/// m4a, switching [RecordConfig.encoder] to PCM16 WAV is the only change
/// needed here.
class RecordVoiceRecorder implements VoiceRecorder {
  RecordVoiceRecorder({
    AudioRecorder Function()? createRecorder,
    this._requestPermission,
  }) : _createRecorder = createRecorder ?? AudioRecorder.new;

  /// Encoder for the captured file.
  static const RecordConfig config = RecordConfig(encoder: AudioEncoder.aacLc);

  /// Capture inside a call: the call's audio session owns the audio focus,
  /// so the recorder must not request it. `record` requests `AUDIOFOCUS_GAIN`
  /// whenever its interruption mode is not `none`, which makes the call's own
  /// session see a focus loss (and a call screen ends on that).
  static const RecordConfig callConfig = RecordConfig(
    encoder: AudioEncoder.aacLc,
    audioInterruption: AudioInterruptionMode.none,
  );

  final AudioRecorder Function() _createRecorder;

  /// Asks the platform for the microphone; defaults to the plugin's runtime
  /// request (Android only shows its dialog when `request` is true).
  final Future<bool> Function()? _requestPermission;
  AudioRecorder? _recorder;

  @override
  bool get isSupported => true;

  /// Created lazily so the class can be constructed without the plugin.
  AudioRecorder get _recorderInstance => _recorder ??= _createRecorder();

  Future<bool> _ensurePermission() {
    final request = _requestPermission;
    if (request != null) return request();
    return _recorderInstance.hasPermission(request: true);
  }

  @override
  Future<void> start({bool requestAudioFocus = true}) async {
    if (!await _ensurePermission()) {
      throw const MicrophonePermissionDenied();
    }
    final dir = await getTemporaryDirectory();
    final path =
        '${dir.path}/voice-${DateTime.now().millisecondsSinceEpoch}.m4a';
    await _recorderInstance.start(
      requestAudioFocus ? config : callConfig,
      path: path,
    );
  }

  @override
  Future<String?> stop() async {
    final recorder = _recorder;
    if (recorder == null) return null;
    return recorder.stop();
  }

  @override
  Future<void> cancel() async {
    await _recorder?.cancel();
  }

  /// Linear RMS (0..1) from the plugin's dBFS amplitude, one sample per
  /// [interval] while recording.
  ///
  /// The turn detector works in linear RMS like the web one (which reads a
  /// Float32 analyser buffer), so the dBFS value is converted here instead of
  /// leaking the plugin's unit into the call.
  @override
  Stream<double> amplitudes({
    Duration interval = const Duration(milliseconds: 50),
  }) => _recorderInstance
      .onAmplitudeChanged(interval)
      .map((amplitude) => dbfsToRms(amplitude.current));

  /// Converts dBFS to linear RMS, clamped to 0..1 (0 dBFS is full scale).
  static double dbfsToRms(double dbfs) {
    if (dbfs.isNaN || dbfs.isInfinite) return 0;
    final rms = math.pow(10, dbfs / 20).toDouble();
    return rms.clamp(0.0, 1.0);
  }
}
