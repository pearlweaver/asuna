import 'dart:convert';

import 'package:perla/core/api/api_client.dart';
import 'package:perla/core/api/endpoints.dart';
import 'package:perla/core/clock.dart';
import 'package:perla/core/connectivity/connectivity_controller.dart';
import 'package:perla/data/db/app_database.dart';
import 'package:perla/data/models/history.dart';

import 'cached.dart';

/// Reads one day of history.
///
/// Controllers depend on this narrow interface instead of the concrete
/// [HistoryRepository] so tests can fake it without subclassing.
abstract interface class HistoryReader {
  Future<Cached<List<HistoryEntry>>> day(String date, {bool refresh = false});
}

/// Cache-aware access to the daemon's conversation history.
///
/// The day list is cached as JSON in the key/value table; each day's entries
/// live in the history table through [HistoryDao]. Reads follow the shared
/// read-through rule in [readThrough].
class HistoryRepository implements HistoryReader {
  HistoryRepository({
    required this._api,
    required this._db,
    required this._online,
    required this._clock,
    this._onUnauthorized,
  });

  static const String _daysKey = 'history.days';
  static const String _daysFetchedAtKey = 'history.days.fetchedAt';

  final ApiClient _api;
  final AppDatabase _db;
  final OnlineStatus _online;
  final Clock _clock;

  /// Called when the daemon answers a read with a 401.
  final void Function()? _onUnauthorized;

  /// The dates that have a log file, newest first.
  Future<Cached<List<String>>> days({bool refresh = false}) {
    return readThrough<List<String>>(
      refresh: refresh,
      online: _online,
      readCache: _readDays,
      fetch: _fetchDays,
      onUnauthorized: _onUnauthorized,
    );
  }

  /// One day's exchanges, in the order the daemon logged them.
  @override
  Future<Cached<List<HistoryEntry>>> day(String date, {bool refresh = false}) {
    return readThrough<List<HistoryEntry>>(
      refresh: refresh,
      online: _online,
      readCache: () => _readDay(date),
      fetch: () => _fetchDay(date),
      onUnauthorized: _onUnauthorized,
    );
  }

  Future<Cached<List<String>>?> _readDays() async {
    final raw = await _db.kvDao.read(_daysKey);
    final rawFetchedAt = await _db.kvDao.read(_daysFetchedAtKey);
    if (raw == null || rawFetchedAt == null) return null;
    final decoded = jsonDecode(raw);
    if (decoded is! List) return null;
    return Cached(
      value: decoded.whereType<String>().toList(),
      fetchedAt: DateTime.parse(rawFetchedAt),
    );
  }

  Future<Cached<List<String>>> _fetchDays() async {
    final body = await _api.getJson(Api.historyDays);
    final days = [
      if (body['days'] is List)
        for (final day in body['days'] as List)
          if (day is String) day,
    ];
    final now = _clock.now();
    await _db.kvDao.write(_daysKey, jsonEncode(days));
    await _db.kvDao.write(_daysFetchedAtKey, now.toIso8601String());
    return Cached(value: days);
  }

  Future<Cached<List<HistoryEntry>>?> _readDay(String date) async {
    final fetchedAt = await _db.historyDao.fetchedAtFor(date);
    if (fetchedAt == null) return null;
    final rows = await _db.historyDao.entriesForDay(date);
    return Cached(
      value: [for (final row in rows) _entryFromRow(row)],
      fetchedAt: fetchedAt,
    );
  }

  Future<Cached<List<HistoryEntry>>> _fetchDay(String date) async {
    final body = await _api.getJson(Api.historyDay, query: {'date': date});
    final raw = body['entries'] is List
        ? (body['entries'] as List).whereType<Map<String, dynamic>>().toList()
        : const <Map<String, dynamic>>[];
    await _db.historyDao.replaceDay(date, [
      for (var i = 0; i < raw.length; i++) _rowFromJson(date, i, raw[i]),
    ], _clock.now());
    return Cached(
      value: [for (final entry in raw) HistoryEntry.fromJson(entry)],
    );
  }

  HistoryEntryRow _rowFromJson(
    String date,
    int ordinal,
    Map<String, dynamic> json,
  ) {
    final file = json['file'];
    return HistoryEntryRow(
      day: date,
      ordinal: ordinal,
      time: (json['time'] as String?) ?? '',
      tier: (json['tier'] as num?)?.toInt() ?? 0,
      source: (json['source'] as String?) ?? '',
      input: (json['input'] as String?) ?? '',
      response: (json['response'] as String?) ?? '',
      fileJson: file == null ? null : jsonEncode(file),
      voice: json['voice'] as String?,
    );
  }

  HistoryEntry _entryFromRow(HistoryEntryRow row) {
    final rawFile = row.fileJson;
    final decoded = rawFile == null ? null : jsonDecode(rawFile);
    return HistoryEntry(
      time: row.time,
      tier: row.tier,
      source: row.source,
      input: row.input,
      response: row.response,
      file: decoded is Map<String, dynamic> ? FileRef.fromJson(decoded) : null,
      voice: row.voice,
    );
  }
}
