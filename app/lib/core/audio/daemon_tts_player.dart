import 'package:asuna/core/api/api_client.dart';
import 'package:asuna/core/api/endpoints.dart';
import 'package:asuna/core/audio/tts_player.dart';

/// Speaks through the daemon's own speakers.
///
/// Used when the app runs on the same machine as the daemon (Linux with a
/// local token): the daemon renders and plays the audio, so the app only
/// sends the text and never touches the returned audio URL.
///
/// Stored clips are the exception: [playClip] replays the file URL through
/// [clipPlayer] because the daemon's speakers have nothing to synthesize for
/// an existing recording.
class DaemonTtsPlayer implements TtsPlayer {
  DaemonTtsPlayer({required ApiClient api, required TtsPlayer clipPlayer})
    : this._(api, clipPlayer);

  DaemonTtsPlayer._(this._api, this._clipPlayer);

  final ApiClient _api;

  /// The URL-playing backend used for clip replays.
  final TtsPlayer _clipPlayer;

  @override
  Future<void> speak({required String text, String? audioUrl}) async {
    await _api.postJson(Api.speakLocal, body: {'text': text});
  }

  @override
  Future<void> playClip(String audioUrl) => _clipPlayer.playClip(audioUrl);

  @override
  Future<void> stop() => _clipPlayer.stop();
}
