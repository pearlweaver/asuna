// test/smoke_test.dart
import 'package:flutter_test/flutter_test.dart';
import 'package:perla/main.dart' as app;

void main() {
  test('app entrypoint exists', () => expect(app.main, isA<Function>()));
}
