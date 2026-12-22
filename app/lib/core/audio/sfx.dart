import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:just_audio/just_audio.dart';
import 'package:just_audio_media_kit/just_audio_media_kit.dart';

/// A UI sound-effect source.
abstract class SfxPlayer {
  Future<void> click();
}

/// Does nothing - the default, so tests and headless runs never touch audio.
class SilentSfxPlayer implements SfxPlayer {
  const SilentSfxPlayer();

  @override
  Future<void> click() async {}
}

/// Plays the bundled SAO click through just_audio.
///
/// The asset is loaded once and replayed from the start on every tap; a
/// failure (no audio device, missing codec) stays silent instead of taking
/// the UI down.
class AssetSfxPlayer implements SfxPlayer {
  AssetSfxPlayer() {
    if (!kIsWeb && Platform.isLinux) {
      JustAudioMediaKit.ensureInitialized();
    }
    unawaited(_load());
  }

  static const _asset = 'assets/sounds/sao_click.mp3';

  final AudioPlayer _player = AudioPlayer();
  bool _ready = false;

  Future<void> _load() async {
    try {
      await _player.setAsset(_asset);
      _ready = true;
    } catch (error) {
      debugPrint('sfx unavailable: $error');
    }
  }

  @override
  Future<void> click() async {
    if (!_ready) return;
    try {
      await _player.seek(Duration.zero);
      unawaited(_player.play());
    } catch (_) {
      // A UI sound must never break the tap it decorates.
    }
  }
}

/// The app-wide UI sound hook.
///
/// Startup installs [AssetSfxPlayer]; the silent default keeps tests and
/// widget code free of audio plugins.
abstract final class Sfx {
  static SfxPlayer instance = const SilentSfxPlayer();

  static void click() => unawaited(instance.click());
}

/// Wraps [onTap] so an accepted tap also plays the UI click; a disabled
/// action stays null and silent.
VoidCallback? withClick(VoidCallback? onTap) => onTap == null
    ? null
    : () {
        Sfx.click();
        onTap();
      };
