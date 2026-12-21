import 'package:perla/core/api/api_client.dart';
import 'package:perla/core/audio/daemon_tts_player.dart';
import 'package:perla/core/audio/just_audio_tts_player.dart';

/// Speaks assistant replies, either on this device or through the daemon.
abstract class TtsPlayer {
  /// Speaks [text].
  ///
  /// [audioUrl] is the daemon-rendered audio for [text]; players that cannot
  /// reach it (the daemon speaking on its own speakers) simply ignore it.
  Future<void> speak({required String text, String? audioUrl});

  /// Stops playback and releases the current source.
  Future<void> stop();
}

/// Picks the player for this device.
///
/// On Linux, a local token source means the app runs on the same machine as
/// the daemon, so the daemon can speak through its own speakers. Everywhere
/// else the returned MP3 is played on the device with `just_audio`.
TtsPlayer createTtsPlayer({
  required bool isLinux,
  required bool isLocalSource,
  required ApiClient api,
  required String Function() baseUrl,
  required String? Function() token,
}) {
  if (isLinux && isLocalSource) return DaemonTtsPlayer(api: api);
  return JustAudioTtsPlayer(baseUrl: baseUrl, token: token);
}
