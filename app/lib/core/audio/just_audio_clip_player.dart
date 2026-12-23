import 'dart:io';

import 'package:just_audio/just_audio.dart';
import 'package:just_audio_media_kit/just_audio_media_kit.dart';
import 'package:asuna/core/audio/clip_player.dart';

/// Plays daemon clips on this device with `just_audio`.
///
/// Android uses the native ExoPlayer path. On Linux, playback goes through
/// media_kit (libmpv), which must be initialized once before the first
/// player is created.
class JustAudioClipPlayer implements ClipPlayer {
  JustAudioClipPlayer({
    required String Function() baseUrl,
    required String? Function() token,
  }) : this._(baseUrl, token);

  JustAudioClipPlayer._(this._baseUrl, this._token);

  final String Function() _baseUrl;
  final String? Function() _token;

  AudioPlayer? _player;
  bool _mediaKitReady = false;

  @override
  Future<void> playClip(String clipPath) async {
    _ensureMediaKit();
    final player = _player ??= AudioPlayer();
    final token = _token();
    await player.setUrl(
      '${_baseUrl()}$clipPath',
      headers: {if (token != null) 'Authorization': 'Bearer $token'},
    );
    await player.play();
  }

  @override
  Future<void> stop() async {
    final player = _player;
    _player = null;
    await player?.stop();
    await player?.dispose();
  }

  /// Initializes media_kit once, and only on Linux.
  void _ensureMediaKit() {
    if (_mediaKitReady || !Platform.isLinux) return;
    JustAudioMediaKit.ensureInitialized();
    _mediaKitReady = true;
  }
}
