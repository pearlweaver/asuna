/// Plays daemon audio clips on this device: authentic reply clips and the
/// user's own voice recordings.
///
/// Every clip is a daemon-relative URL (`/api/clip/<id>`, `/api/voice/<file>`)
/// that the bearer token unlocks; the daemon no longer synthesizes speech, so
/// there is nothing else to play.
abstract class ClipPlayer {
  /// Plays the clip at [clipPath], completing when playback ends.
  ///
  /// Callers that only want the sound (not the wait) ignore the future; a
  /// failure means nothing was heard, never that the turn failed.
  Future<void> playClip(String clipPath);

  /// Stops playback and releases the current source.
  Future<void> stop();
}
