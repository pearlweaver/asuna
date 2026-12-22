import 'dart:convert';

import 'package:path/path.dart' as p;
import 'package:asuna/core/api/api_client.dart';
import 'package:asuna/core/api/api_exception.dart';
import 'package:asuna/core/api/endpoints.dart';
import 'package:asuna/core/clock.dart';
import 'package:asuna/core/connectivity/connectivity_controller.dart';
import 'package:asuna/data/db/app_database.dart';
import 'package:asuna/data/models/drive.dart';

import 'cached.dart';

/// Cache-aware access to the daemon's drive.
///
/// Listings are cached per path in the drive table; every mutation re-fetches
/// the listing of the directory it changed so the cache never shows the old
/// tree. Reads follow the shared read-through rule in [readThrough].
class DriveRepository {
  DriveRepository({
    required this._api,
    required this._db,
    required this._online,
    required this._clock,
    this._onUnauthorized,
  });

  final ApiClient _api;
  final AppDatabase _db;
  final OnlineStatus _online;
  final Clock _clock;

  /// Called when the daemon answers a read with a 401.
  final void Function()? _onUnauthorized;

  /// The entries directly under [path].
  Future<Cached<DriveListing>> list(
    String path, {
    bool hidden = false,
    bool refresh = false,
  }) {
    return readThrough<DriveListing>(
      refresh: refresh,
      online: _online,
      readCache: () => _readListing(path),
      fetch: () => _fetchListing(path, hidden: hidden),
      onUnauthorized: _onUnauthorized,
    );
  }

  /// The text content of the file at [path].
  Future<String> view(String path) async {
    final body = await _api.getJson(Api.driveView, query: {'path': path});
    return (body['content'] as String?) ?? '';
  }

  /// The raw bytes of the file at [path].
  Future<List<int>> download(String path) {
    // ApiClient.getBytes takes no query map, so the path carries it.
    final uri = Uri(path: Api.driveDownload, queryParameters: {'path': path});
    return _api.getBytes(uri.toString());
  }

  /// Creates the folder [path] inside its parent.
  Future<void> mkdir(String path) async {
    final body = await _post('mkdir', {
      'path': _parent(path),
      'name': p.basename(path),
    });
    await _refreshParentOf(body);
  }

  /// Moves [path] to the daemon's trash.
  ///
  /// Returns the trash name the daemon assigned to the entry (null when it
  /// did not report one), so an undo can restore exactly that trash entry
  /// instead of guessing from the file name.
  Future<String?> delete(String path) async {
    final body = await _post('delete', {'path': path});
    await refreshListing(_parent(path));
    final trash = body['trash'];
    final trashName = trash is Map ? trash['trash_name'] : null;
    return trashName is String ? trashName : null;
  }

  /// Restores the trashed item named [path] to its original folder.
  Future<void> restore(String path) async {
    final body = await _post('restore', {'trash_name': path});
    await _refreshParentOf(body);
  }

  /// Copies [from] into the folder [to].
  Future<void> copy(String from, String to) async {
    final body = await _post('copy', {'path': from, 'dest': to});
    await _refreshParentOf(body);
  }

  /// Moves [from] into the folder [to].
  Future<void> move(String from, String to) async {
    final body = await _post('move', {'path': from, 'dest': to});
    await _refreshParentOf(body);
  }

  /// Uploads [bytes] as [filename] into the folder [dir].
  ///
  /// The daemon takes JSON, not multipart: a list of base64 data URLs. It
  /// only decodes the base64 payload, so the declared MIME type is a generic
  /// `application/octet-stream`.
  Future<void> upload(String dir, String filename, List<int> bytes) async {
    final dataUrl =
        'data:application/octet-stream;base64,${base64Encode(bytes)}';
    final body = await _api.postJson(
      Api.drive('upload'),
      body: {
        'path': dir,
        'files': [
          {'filename': filename, 'data': dataUrl},
        ],
      },
    );
    if (body['ok'] != true) {
      final errors = body['errors'];
      throw ApiException(
        statusCode: 200,
        message:
            (body['error'] as String?) ??
            (errors is List ? errors.join('; ') : 'upload failed'),
      );
    }
    await refreshListing(dir);
  }

  /// Hands the file at [path] to the chat pipeline, returning the reply text.
  Future<String> addToChat(String path) async {
    final body = await _api.postJson(
      Api.drive('add-to-chat'),
      body: {'path': path},
    );
    if (body['ok'] != true) {
      throw ApiException(
        statusCode: 200,
        message: (body['error'] as String?) ?? 'add to chat failed',
      );
    }
    return (body['text'] as String?) ?? '';
  }

  /// Re-fetches the listing of [path] and updates the cache.
  Future<void> refreshListing(String path) async {
    await list(path, refresh: true);
  }

  Future<Cached<DriveListing>?> _readListing(String path) async {
    final row = await _db.driveDao.listing(path);
    if (row == null) return null;
    return Cached(
      value: DriveListing.fromJson({
        'path': row.path,
        'entries': jsonDecode(row.entriesJson),
      }),
      fetchedAt: row.fetchedAt,
    );
  }

  Future<Cached<DriveListing>> _fetchListing(
    String path, {
    required bool hidden,
  }) async {
    final body = await _api.getJson(
      Api.driveList,
      query: {'path': path, 'hidden': hidden ? '1' : '0'},
    );
    final listing = DriveListing.fromJson(body);
    await _db.driveDao.upsertListing(
      path,
      jsonEncode(body['entries'] ?? const []),
      _clock.now(),
    );
    return Cached(value: listing);
  }

  /// POSTs one drive mutation, turning the daemon's `{ok: false, error}` into
  /// an [ApiException] (HTTP 200: the daemon answered, the operation failed).
  Future<Map<String, dynamic>> _post(
    String op,
    Map<String, dynamic> payload,
  ) async {
    final body = await _api.postJson(Api.drive(op), body: payload);
    if (body['ok'] != true) {
      throw ApiException(
        statusCode: 200,
        message: (body['error'] as String?) ?? 'drive $op failed',
      );
    }
    return body;
  }

  Future<void> _refreshParentOf(Map<String, dynamic> body) async {
    final path = body['path'];
    if (path is String) await refreshListing(_parent(path));
  }

  String _parent(String path) {
    final dir = p.dirname(path);
    return dir == '.' ? '' : dir;
  }
}
