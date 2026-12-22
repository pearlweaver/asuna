import 'package:flutter_test/flutter_test.dart';
import 'package:perla/core/audio/sfx.dart';

class _RecordingSfx implements SfxPlayer {
  int clicks = 0;

  @override
  Future<void> click() async => clicks++;
}

void main() {
  late SfxPlayer original;

  setUp(() {
    original = Sfx.instance;
    Sfx.instance = _RecordingSfx();
  });

  tearDown(() => Sfx.instance = original);

  test('withClick plays the click and runs the action', () {
    var ran = 0;
    withClick(() => ran++)!();

    expect(ran, 1);
    expect((Sfx.instance as _RecordingSfx).clicks, 1);
  });

  test('a disabled action stays null and silent', () {
    expect(withClick(null), isNull);
    expect((Sfx.instance as _RecordingSfx).clicks, 0);
  });
}
