/// The app's source of "now".
///
/// Time-dependent logic takes a [Clock] instead of calling [DateTime.now]
/// directly, so tests can pin time with a fake.
abstract class Clock {
  DateTime now();
}

/// [Clock] backed by the system wall clock.
class SystemClock implements Clock {
  const SystemClock();

  @override
  DateTime now() => DateTime.now();
}
