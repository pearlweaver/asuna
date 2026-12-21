import 'package:path_provider/path_provider.dart';
import 'package:perla/core/voice/voice_recorder.dart';
import 'package:record/record.dart';

/// Android voice capture backed by the `record` plugin.
///
/// Records AAC-LC into an `.m4a` file in the app's temporary directory. The
/// daemon sniffs the uploaded content with ffmpeg, so if whisper ever rejects
/// m4a, switching [RecordConfig.encoder] to PCM16 WAV is the only change
/// needed here.
class RecordVoiceRecorder implements VoiceRecorder {
  RecordVoiceRecorder({AudioRecorder Function()? createRecorder})
    : _createRecorder = createRecorder ?? AudioRecorder.new;

  /// Encoder for the captured file.
  static const RecordConfig config = RecordConfig(encoder: AudioEncoder.aacLc);

  final AudioRecorder Function() _createRecorder;
  AudioRecorder? _recorder;

  @override
  bool get isSupported => true;

  /// Created lazily so the class can be constructed without the plugin.
  AudioRecorder get _recorderInstance => _recorder ??= _createRecorder();

  @override
  Future<void> start() async {
    final dir = await getTemporaryDirectory();
    final path =
        '${dir.path}/voice-${DateTime.now().millisecondsSinceEpoch}.m4a';
    await _recorderInstance.start(config, path: path);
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
}
