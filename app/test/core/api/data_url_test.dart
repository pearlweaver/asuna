import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:asuna/core/api/data_url.dart';

void main() {
  test('decodes a base64 data URL', () {
    final url = 'data:image/png;base64,${base64Encode([1, 2, 3, 250])}';
    expect(decodeDataUrl(url), [1, 2, 3, 250]);
  });

  test('ignores extra media-type parameters', () {
    final url = 'data:text/plain;charset=utf-8;base64,${base64Encode(utf8.encode('hi'))}';
    expect(utf8.decode(decodeDataUrl(url)), 'hi');
  });

  test('rejects a URL that is not a data URL', () {
    expect(() => decodeDataUrl('/api/screenshot/x.png'), throwsFormatException);
  });

  test('rejects a non-base64 data URL', () {
    expect(() => decodeDataUrl('data:text/plain,hello'), throwsFormatException);
  });
}
