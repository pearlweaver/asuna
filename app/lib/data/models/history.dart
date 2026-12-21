/// A file Perla sent during a turn, as recorded in the history log.
class FileRef {
  const FileRef({required this.filename, required this.id});

  factory FileRef.fromJson(Map<String, dynamic> json) => FileRef(
        filename: (json['filename'] as String?) ?? '',
        id: (json['id'] as String?) ?? '',
      );

  final String filename;
  final String id;
}

/// One logged exchange from the daemon's history endpoint.
class HistoryEntry {
  const HistoryEntry({
    required this.time,
    required this.tier,
    required this.source,
    required this.input,
    required this.response,
    this.file,
    this.voice,
  });

  factory HistoryEntry.fromJson(Map<String, dynamic> json) {
    final file = json['file'];
    return HistoryEntry(
      time: (json['time'] as String?) ?? '',
      tier: (json['tier'] as num?)?.toInt() ?? 0,
      source: (json['source'] as String?) ?? '',
      input: (json['input'] as String?) ?? '',
      response: (json['response'] as String?) ?? '',
      file: file is Map<String, dynamic> ? FileRef.fromJson(file) : null,
      voice: json['voice'] as String?,
    );
  }

  final String time;
  final int tier;
  final String source;
  final String input;
  final String response;
  final FileRef? file;
  final String? voice;
}
