import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:perla/core/auth/local_token_source.dart';

void main() {
  late Directory dir;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('perla-local-token');
  });

  tearDown(() => dir.delete(recursive: true));

  test('reads and trims the local token file', () async {
    final file = File('${dir.path}/local-token');
    await file.writeAsString('  secret-token\n');
    final source = LinuxLocalTokenSource(path: file.path);
    expect(await source.read(), 'secret-token');
  });

  test('returns null when the file is missing', () async {
    final source = LinuxLocalTokenSource(path: '${dir.path}/absent');
    expect(await source.read(), isNull);
  });

  test('returns null when the file is blank', () async {
    final file = File('${dir.path}/local-token');
    await file.writeAsString('   \n');
    final source = LinuxLocalTokenSource(path: file.path);
    expect(await source.read(), isNull);
  });
}
