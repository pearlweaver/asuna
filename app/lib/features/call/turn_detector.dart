// ignore_for_file: constant_identifier_names
// The constants keep the web detector's names on purpose: this is a port of
// createTurnDetector in ui/asuna-companion.js and the two must stay
// comparable line by line.

/// One amplitude sample: [rms] (linear, 0..1) at [tMs] milliseconds since the
/// call's detector started.
class TurnSample {
  const TurnSample({required this.tMs, required this.rms});

  final int tMs;
  final double rms;
}

/// Why the detector ended an utterance.
enum TurnEndReason {
  /// 1.2 s of silence after speech: the normal end of a turn.
  silence,

  /// The 60 s cap: a stuck mic still gets sent instead of recording forever.
  maxUtterance,
}

/// Where the detector is in its small cycle.
enum TurnPhase { calibrating, waiting, speech }

/// What one [TurnSample] made the detector decide, if anything.
sealed class TurnEvent {
  const TurnEvent();
}

/// Calibration finished: [threshold] is what counts as voice in this room.
class TurnCalibrated extends TurnEvent {
  const TurnCalibrated(this.threshold);

  final double threshold;
}

/// Sustained voice began: the call starts recording.
class TurnSpeechStart extends TurnEvent {
  const TurnSpeechStart();
}

/// The utterance is over and should be sent, with how long the speech lasted
/// and why it ended.
class TurnSpeechEnd extends TurnEvent {
  const TurnSpeechEnd({required this.durationMs, required this.reason});

  final int durationMs;
  final TurnEndReason reason;
}

/// The segment was shorter than [TurnDetector.MIN_SPEECH_MS]: drop it.
class TurnDiscarded extends TurnEvent {
  const TurnDiscarded(this.durationMs);

  final int durationMs;
}

/// Turns a stream of amplitude samples into voice-turn boundaries.
///
/// Pure Dart, no plugins: feed it one sample every ~50 ms and it answers with
/// the events the call needs and nothing else - calibrated once, speech start
/// when sustained voice begins, then exactly one of speech end (send it) or
/// discard (too short). The threshold comes from the room's first 800 ms of
/// noise, not from a constant, so a quiet room still triggers and a loud one
/// does not trigger on everything.
class TurnDetector {
  TurnDetector();

  // Ported verbatim from the web detector's TURN_DEFAULTS.
  static const int calibrateMs = 800;
  static const double THRESHOLD_FACTOR = 2.5;
  static const double MIN_THRESHOLD = 0.015;
  static const int speechStartMs = 100;
  static const int SILENCE_END_MS = 1200;
  static const int MIN_SPEECH_MS = 300;
  static const int MAX_UTTERANCE_MS = 60000;

  TurnPhase _phase = TurnPhase.calibrating;
  int? _calibStart;
  double _noiseSum = 0;
  int _noiseCount = 0;
  double _threshold = MIN_THRESHOLD;
  int? _aboveSince;
  int? _belowSince;
  int? _speechStart;

  /// The voice threshold chosen at calibration (the floor before that).
  double get threshold => _threshold;

  /// Where the detector currently is.
  TurnPhase get phase => _phase;

  /// Ends the current utterance: silence-ended segments keep their measured
  /// length, a segment at the cap is sent as [TurnEndReason.maxUtterance].
  ///
  /// The reason is the branch that fired, never a guess from [_belowSince]:
  /// the cap can fire on a sample that was below the threshold, and calling
  /// that "silence" would misreport a 60 s cut as a normal end.
  TurnEvent _finishUtterance(TurnEndReason reason) {
    final endedOnSilence = reason == TurnEndReason.silence;
    final durationMs = endedOnSilence
        ? _belowSince! - _speechStart!
        : MAX_UTTERANCE_MS;
    _phase = TurnPhase.waiting;
    _aboveSince = null;
    _belowSince = null;
    _speechStart = null;
    if (endedOnSilence && durationMs < MIN_SPEECH_MS) {
      return TurnDiscarded(durationMs);
    }
    return TurnSpeechEnd(durationMs: durationMs, reason: reason);
  }

  /// Abandons an utterance in progress (the microphone was paused): back to
  /// waiting, keeping the calibrated threshold. A later speech run starts a
  /// fresh utterance instead of ending the old one on its stale timestamps.
  void resetUtterance() {
    if (_phase != TurnPhase.speech) return;
    _phase = TurnPhase.waiting;
    _aboveSince = null;
    _belowSince = null;
    _speechStart = null;
  }

  /// Feeds one sample and returns the event it produced, if any.
  TurnEvent? push({required int tMs, required double rms}) {
    final level = rms < 0 ? 0.0 : rms;

    if (_phase == TurnPhase.calibrating) {
      _calibStart ??= tMs;
      _noiseSum += level;
      _noiseCount += 1;
      if (tMs - _calibStart! >= calibrateMs) {
        final noise = _noiseCount > 0 ? _noiseSum / _noiseCount : 0.0;
        _threshold = _max(noise * THRESHOLD_FACTOR, MIN_THRESHOLD);
        _phase = TurnPhase.waiting;
        return TurnCalibrated(_threshold);
      }
      return null;
    }

    if (_phase == TurnPhase.waiting) {
      if (level > _threshold) {
        _aboveSince ??= tMs;
        if (tMs - _aboveSince! >= speechStartMs) {
          _phase = TurnPhase.speech;
          _speechStart = _aboveSince;
          _belowSince = null;
          return const TurnSpeechStart();
        }
      } else {
        _aboveSince = null;
      }
      return null;
    }

    // Speech. A sample above the threshold resets the silence run; the turn
    // ends on a long enough run below it, or at the hard cap.
    if (level > _threshold) {
      _belowSince = null;
    } else {
      _belowSince ??= tMs;
    }

    if (tMs - _speechStart! >= MAX_UTTERANCE_MS) {
      return _finishUtterance(TurnEndReason.maxUtterance);
    }
    if (_belowSince != null && tMs - _belowSince! >= SILENCE_END_MS) {
      return _finishUtterance(TurnEndReason.silence);
    }
    return null;
  }

  static double _max(double a, double b) => a > b ? a : b;
}
