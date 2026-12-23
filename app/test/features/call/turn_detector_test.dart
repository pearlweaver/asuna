// The call's turn detector is a pure port of the web one
// (ui/asuna-companion.js, createTurnDetector) and keeps its exact numbers, so
// these cases are the web's tests/call_turn_test.js cases translated 1:1:
// threshold from the room's noise, short blips discarded, silence ending the
// turn, the 60 s cap, and a short dip not splitting one utterance.
import 'package:flutter_test/flutter_test.dart';
import 'package:asuna/features/call/turn_detector.dart';

/// Feeds one sample every 50 ms - the real sampler's cadence - and collects
/// whatever the detector decided.
List<TurnEvent> feed(
  TurnDetector detector,
  int fromMs,
  int toMs,
  double rms, {
  int stepMs = 50,
}) {
  final events = <TurnEvent>[];
  for (var t = fromMs; t <= toMs; t += stepMs) {
    final event = detector.push(tMs: t, rms: rms);
    if (event != null) events.add(event);
  }
  return events;
}

/// A detector calibrated against a room with [rms] ambient noise.
({TurnDetector detector, TurnCalibrated? calibrated}) calibrate([
  double rms = 0.004,
]) {
  final detector = TurnDetector();
  final events = feed(detector, 0, 800, rms);
  return (
    detector: detector,
    calibrated: events.whereType<TurnCalibrated>().firstOrNull,
  );
}

void main() {
  test('calibration takes the threshold from the room', () {
    final quiet = calibrate().calibrated;
    expect(quiet, isNotNull);
    expect(
      quiet!.threshold,
      0.015,
      reason: 'a quiet room floors the threshold at the minimum',
    );

    final loud = calibrate(0.02).calibrated;
    expect(loud!.threshold, closeTo(0.05, 1e-9));

    final detector = calibrate(0.02).detector;
    final events = feed(detector, 850, 1900, 0.02);
    expect(
      events.whereType<TurnSpeechStart>(),
      isEmpty,
      reason: 'ambient noise at the calibrated level never starts a turn',
    );
  });

  test('calibration is reported exactly once', () {
    final detector = TurnDetector();
    final events = feed(detector, 0, 1600, 0.004);
    expect(events.whereType<TurnCalibrated>().length, 1);
  });

  test('a short blip is discarded instead of sent', () {
    final detector = calibrate().detector;
    final events = [
      ...feed(detector, 850, 1000, 0.2), // 200 ms of voice
      ...feed(detector, 1050, 2300, 0),
    ];
    expect(events.map((e) => e.runtimeType), [
      TurnSpeechStart,
      TurnDiscarded,
    ]);
    expect(
      (events.last as TurnDiscarded).durationMs,
      200,
      reason: 'the discarded segment keeps its measured length',
    );
  });

  test('speech starts only after a sustained 100 ms above the threshold', () {
    final detector = calibrate().detector;
    // One 50 ms sample above, then back down: not a start.
    detector.push(tMs: 850, rms: 0.2);
    detector.push(tMs: 900, rms: 0);
    expect(detector.phase, TurnPhase.waiting);

    feed(detector, 950, 1050, 0.2);
    expect(detector.phase, TurnPhase.speech);
  });

  test('1200 ms of silence ends the turn and excludes the silence', () {
    final detector = calibrate().detector;
    final early = [
      ...feed(detector, 850, 1350, 0.2), // 500 ms of speech
      ...feed(detector, 1400, 2550, 0), // 1150 ms of silence
    ];
    expect(
      early.whereType<TurnSpeechEnd>(),
      isEmpty,
      reason: 'nothing ends before 1200 ms of silence',
    );

    final late = feed(detector, 2600, 2600, 0);
    expect(late, hasLength(1));
    final end = late.single as TurnSpeechEnd;
    expect(end.reason, TurnEndReason.silence);
    expect(end.durationMs, 550);
  });

  test('a continuous utterance auto-sends at the 60 s cap', () {
    final detector = calibrate().detector;
    final events = feed(detector, 850, 62000, 0.2);
    final ends = events.whereType<TurnSpeechEnd>().toList();
    expect(ends, hasLength(1));
    expect(ends.single.reason, TurnEndReason.maxUtterance);
    expect(ends.single.durationMs, TurnDetector.MAX_UTTERANCE_MS);
  });

  test('a cap that fires during a dip is still reported as the cap', () {
    final detector = calibrate().detector;
    final events = [
      ...feed(detector, 850, 60550, 0.2), // speech up to just before the cap
      ...feed(detector, 60600, 60850, 0), // the cap sample is in a silent dip
    ];
    final ends = events.whereType<TurnSpeechEnd>().toList();
    expect(ends, hasLength(1));
    expect(
      ends.single.reason,
      TurnEndReason.maxUtterance,
      reason: 'a 60 s cut during a dip is not a normal silence end',
    );
    expect(ends.single.durationMs, TurnDetector.MAX_UTTERANCE_MS);
  });

  test('a short dip does not split the utterance', () {
    final detector = calibrate().detector;
    final events = [
      ...feed(detector, 850, 1150, 0.2), // 300 ms of speech
      ...feed(detector, 1200, 2150, 0), // a 1000 ms dip, under the 1200 ms end
      ...feed(detector, 2200, 2500, 0.2), // speech again
      ...feed(detector, 2550, 3800, 0),
    ];
    final ends = events.whereType<TurnSpeechEnd>().toList();
    expect(ends, hasLength(1));
    expect(ends.single.durationMs, 2550 - 850);
  });

  test('resetUtterance abandons the turn instead of ending it later', () {
    final detector = calibrate().detector;
    feed(detector, 850, 1350, 0.2); // mid-utterance
    expect(detector.phase, TurnPhase.speech);

    // The microphone was paused: the in-progress utterance is dropped, the
    // calibrated threshold survives, and the trailing silence no longer ends
    // a turn that no longer exists.
    detector.resetUtterance();
    expect(detector.phase, TurnPhase.waiting);
    expect(feed(detector, 1400, 3200, 0).whereType<TurnSpeechEnd>(), isEmpty);

    // The next speech run is a fresh utterance.
    final events = [
      ...feed(detector, 3250, 3650, 0.2),
      ...feed(detector, 3700, 4900, 0),
    ];
    expect(events.whereType<TurnSpeechStart>(), hasLength(1));
    final end = events.whereType<TurnSpeechEnd>().single;
    expect(end.durationMs, 3700 - 3250);
  });

  test('the detector ignores samples after an utterance until fed again', () {
    final detector = calibrate().detector;
    feed(detector, 850, 1350, 0.2);
    feed(detector, 1400, 2600, 0);
    // A new utterance can start right after the previous one finished.
    final events = [
      ...feed(detector, 2650, 3050, 0.2),
      ...feed(detector, 3100, 4300, 0),
    ];
    final starts = events.whereType<TurnSpeechStart>();
    expect(starts, hasLength(1));
    expect(events.whereType<TurnSpeechEnd>(), hasLength(1));
  });
}
