import 'package:perla/core/api/api_client.dart';
import 'package:perla/core/api/endpoints.dart';
import 'package:perla/core/audio/tts_player.dart';

/// Speaks through the daemon's own speakers.
///
/// Used when the app runs on the same machine as the daemon (Linux with a
/// local token): the daemon renders and plays the audio, so the app only
/// sends the text and never touches the returned audio URL.
class DaemonTtsPlayer implements TtsPlayer {
  DaemonTtsPlayer({required ApiClient api}) : this._(api);

  DaemonTtsPlayer._(this._api);

  final ApiClient _api;

  @override
  Future<void> speak({required String text, String? audioUrl}) async {
    await _api.postJson(Api.speakLocal, body: {'text': text});
  }

  @override
  Future<void> stop() async {}
}
