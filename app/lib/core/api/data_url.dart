import 'dart:convert';
import 'dart:typed_data';

/// Decodes a `data:<mime>[;base64],<payload>` URL into its raw bytes.
///
/// Only base64 payloads are accepted: that is the only shape the daemon and
/// the app ever produce (image uploads and text attachments). Throws a
/// [FormatException] for anything else.
Uint8List decodeDataUrl(String url) {
  final comma = url.indexOf(',');
  if (!url.startsWith('data:') || comma < 0) {
    throw const FormatException('not a data: URL');
  }
  final meta = url.substring(5, comma);
  if (!meta.split(';').contains('base64')) {
    throw const FormatException('data: URL is not base64-encoded');
  }
  return base64Decode(url.substring(comma + 1));
}
