import 'package:asuna/core/api/api_client.dart';
import 'package:asuna/core/api/api_exception.dart';
import 'package:asuna/core/api/endpoints.dart';
import 'package:asuna/core/clock.dart';
import 'package:asuna/core/connectivity/connectivity_controller.dart';
import 'package:asuna/data/db/app_database.dart';
import 'package:asuna/data/models/actions.dart';
import 'package:asuna/data/models/reminders.dart';

import 'cached.dart';

/// Cache-aware access to the daemon's reminders.
///
/// [load] follows the shared read-through rule in [readThrough]; the three
/// buckets are cached one row per reminder. [create], [edit] and [cancel] are
/// plain daemon calls: the daemon is the only writer to Reminders.md, and any
/// authenticated session (the desktop or the phone) may ask it to mutate.
class RemindersRepository {
  RemindersRepository({
    required this._api,
    required this._db,
    required this._online,
    required this._clock,
    this._onUnauthorized,
  });

  static const String _pending = 'pending';
  static const String _missed = 'missed';
  static const String _delivered = 'delivered';

  final ApiClient _api;
  final AppDatabase _db;
  final OnlineStatus _online;
  final Clock _clock;

  /// Called when the daemon answers a read with a 401.
  final void Function()? _onUnauthorized;

  /// Pending, missed and delivered reminders.
  Future<Cached<ReminderBuckets>> load({bool refresh = false}) {
    return readThrough<ReminderBuckets>(
      refresh: refresh,
      online: _online,
      readCache: _readCache,
      fetch: _fetch,
      onUnauthorized: _onUnauthorized,
    );
  }

  /// Creates a reminder; the daemon's id is carried in [ActionResult.output].
  Future<ActionResult> create({
    required String text,
    required String due,
    String? repeat,
  }) {
    return _post({
      'action': 'create',
      'text': text,
      'due': due,
      'repeat': repeat,
    });
  }

  /// Edits the pending reminder with [id]; only the given fields change.
  ///
  /// An empty [repeat] clears the recurrence, while omitting it keeps the
  /// current one - the daemon treats a present-but-empty token as "none".
  Future<ActionResult> edit({
    required String id,
    String? text,
    String? due,
    String? repeat,
  }) {
    return _post({
      'action': 'edit',
      'id': id,
      'text': ?text,
      'due': ?due,
      'repeat': ?repeat,
    });
  }

  /// Cancels the reminder with [id].
  Future<ActionResult> cancel(String id) {
    return _post({'action': 'cancel', 'id': id});
  }

  Future<Cached<ReminderBuckets>?> _readCache() async {
    final fetchedAt = await _db.remindersDao.fetchedAt();
    if (fetchedAt == null) return null;
    final rows = await _db.remindersDao.all();
    return Cached(value: _bucketsFromRows(rows), fetchedAt: fetchedAt);
  }

  Future<Cached<ReminderBuckets>> _fetch() async {
    final body = await _api.getJson(Api.reminders);
    final buckets = ReminderBuckets.fromJson(body);
    await _db.remindersDao.replaceAll(_rowsFromBuckets(buckets), _clock.now());
    return Cached(value: buckets);
  }

  /// Runs one reminder action and folds the daemon's `{ok, id, error}` into
  /// an [ActionResult].
  ///
  /// A daemon-level error becomes `ok: false` with the daemon's message in
  /// [ActionResult.error]; a 401 still throws so auth can recover.
  Future<ActionResult> _post(Map<String, dynamic> body) async {
    try {
      final response = await _api.postJson(Api.reminders, body: body);
      return ActionResult(
        ok: response['ok'] == true,
        output: response['id'] as String?,
        error: response['error'] as String?,
      );
    } on ApiException catch (e) {
      if (e.isUnauthorized) rethrow;
      return ActionResult(
        ok: false,
        error: (e.body?['error'] as String?) ?? e.message,
      );
    }
  }

  List<ReminderRow> _rowsFromBuckets(ReminderBuckets buckets) {
    final rows = <ReminderRow>[];
    for (final (bucket, reminders) in [
      (_pending, buckets.pending),
      (_missed, buckets.missed),
      (_delivered, buckets.delivered),
    ]) {
      for (final reminder in reminders) {
        rows.add(
          ReminderRow(
            bucket: bucket,
            id: reminder.id,
            due: reminder.due,
            repeatToken: reminder.repeat,
            body: reminder.text,
            overdue: reminder.overdue,
            delivered: reminder.delivered,
          ),
        );
      }
    }
    return rows;
  }

  ReminderBuckets _bucketsFromRows(List<ReminderRow> rows) {
    List<Reminder> pick(String bucket) {
      final selected = rows.where((row) => row.bucket == bucket).toList()
        ..sort((a, b) => a.due.compareTo(b.due));
      return [for (final row in selected) _reminderFromRow(row)];
    }

    return ReminderBuckets(
      pending: pick(_pending),
      missed: pick(_missed),
      delivered: pick(_delivered),
    );
  }

  Reminder _reminderFromRow(ReminderRow row) => Reminder(
    id: row.id,
    due: row.due,
    repeat: row.repeatToken,
    text: row.body,
    overdue: row.overdue,
    delivered: row.delivered,
  );
}
