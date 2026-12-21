import 'package:perla/core/clock.dart';
import 'package:perla/data/db/app_database.dart';
import 'package:perla/data/db/daos/outbox_dao.dart';

import 'send_item.dart';

/// Persists [SendItem]s in the drift outbox.
///
/// The outbox table stores the durable subset of an item: identity, message,
/// tier, attempts, last error and status. Attachments and the voice clip only
/// live in memory for the current session; after a restart the message text
/// is all that can be re-sent.
///
/// A row's creation time is kept for as long as the row lives, so repeated
/// saves never reorder the queue.
class Outbox {
  Outbox(this._dao, this._clock);

  final OutboxDao _dao;
  final Clock _clock;

  /// Creation times by item id, seeded from the database on [all].
  final Map<String, DateTime> _createdAt = {};

  /// Ids known to have a row: [OutboxDao.update] only rewrites existing rows.
  final Set<String> _persisted = {};

  /// Insert or rewrite [item]'s row.
  Future<void> save(SendItem item) async {
    final row = OutboxRow(
      id: item.id,
      message: item.message,
      tier: item.tier,
      createdAt: _createdAt[item.id] ??= _clock.now(),
      attempts: item.attempts,
      lastError: item.lastError,
      status: item.status.name,
    );
    if (_persisted.contains(item.id)) {
      await _dao.update(row);
    } else {
      await _dao.insert(row);
      _persisted.add(item.id);
    }
  }

  /// Every row, oldest first.
  Future<List<OutboxRow>> all() async {
    final rows = await _dao.all();
    for (final row in rows) {
      _persisted.add(row.id);
      _createdAt[row.id] = row.createdAt;
    }
    return rows;
  }

  /// Drop [id] from the outbox.
  Future<void> remove(String id) async {
    _persisted.remove(id);
    _createdAt.remove(id);
    await _dao.deleteById(id);
  }
}

/// Rebuilds the in-memory item for a persisted row.
///
/// Only the durable fields survive; attachments and the voice clip are not
/// stored in the outbox, so a rehydrated item is text-only.
SendItem itemFromRow(OutboxRow row) => SendItem(
  id: row.id,
  message: row.message,
  tier: row.tier,
  status: statusFromName(row.status),
  attempts: row.attempts,
  lastError: row.lastError,
);

/// Parses a persisted status name, tolerating rows from a newer schema.
SendStatus statusFromName(String name) => SendStatus.values.firstWhere(
  (status) => status.name == name,
  orElse: () => SendStatus.queued,
);
