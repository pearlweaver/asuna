/// One item in a drive listing.
class DriveEntry {
  const DriveEntry({
    required this.name,
    required this.isDir,
    required this.size,
    required this.modified,
  });

  factory DriveEntry.fromJson(Map<String, dynamic> json) => DriveEntry(
        name: (json['name'] as String?) ?? '',
        isDir: json['is_dir'] == true,
        size: (json['size'] as num?)?.toInt() ?? 0,
        modified: (json['modified'] as String?) ?? '',
      );

  final String name;
  final bool isDir;
  final int size;
  final String modified;
}

/// The daemon's drive listing response for one directory.
class DriveListing {
  const DriveListing({required this.path, required this.entries});

  factory DriveListing.fromJson(Map<String, dynamic> json) => DriveListing(
        path: (json['path'] as String?) ?? '',
        entries: _parseEntries(json['entries']),
      );

  final String path;
  final List<DriveEntry> entries;

  static List<DriveEntry> _parseEntries(dynamic value) => value is List
      ? value
          .whereType<Map<String, dynamic>>()
          .map(DriveEntry.fromJson)
          .toList()
      : const <DriveEntry>[];
}
