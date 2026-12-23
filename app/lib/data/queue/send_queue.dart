import 'dart:async';

import 'package:dio/dio.dart';
import 'package:path/path.dart' as p;

import '../../core/api/api_client.dart';
import '../../core/api/api_exception.dart';
import '../../core/api/endpoints.dart';
import '../../core/clock.dart';
import '../db/app_database.dart';
import '../db/daos/outbox_dao.dart';
import '../models/turn_outcome.dart';
import 'outbox.dart';
import 'send_item.dart';

/// An interactive prompt the daemon raised mid-turn.
///
/// Exactly one prompt is active at a time: a prompt from any tier takes the
/// single slot, and another tier's prompt waits for it to clear.
sealed class PromptState {
  const PromptState({required this.itemId, required this.tier});

  /// The queued item whose turn is parked on this prompt.
  final String itemId;

  /// The tier whose daemon session is parked.
  final int tier;
}

/// The model is asking the user a question.
final class QuestionPrompt extends PromptState {
  const QuestionPrompt({
    required super.itemId,
    required this.requestId,
    required this.questions,
    required super.tier,
  });

  final String requestId;
  final List<QuestionField> questions;
}

/// A tool call needs the user's permission.
final class PermissionPrompt extends PromptState {
  const PermissionPrompt({
    required super.itemId,
    required this.requestId,
    required this.permission,
    required this.patterns,
    this.command,
    required this.directories,
    required super.tier,
  });

  final String requestId;
  final String permission;
  final List<String> patterns;
  final String? command;
  final List<String> directories;
}

/// The daemon wants confirmation before running an action.
final class ConfirmPrompt extends PromptState {
  const ConfirmPrompt({
    required super.itemId,
    required this.text,
    this.action,
    required super.tier,
  });

  final String text;
  final String? action;
}

/// Everything the queue reports to its listeners.
sealed class QueueEvent {
  const QueueEvent();
}

/// An item changed status (queued, sending, awaiting a prompt, done).
final class ItemUpdated extends QueueEvent {
  const ItemUpdated(this.item);

  final SendItem item;
}

/// A turn finished with a reply.
final class ReplyReceived extends QueueEvent {
  const ReplyReceived(this.itemId, this.reply);

  final String itemId;
  final TurnReply reply;
}

/// A prompt is now waiting for the user.
final class PromptRaised extends QueueEvent {
  const PromptRaised(this.prompt);

  final PromptState prompt;
}

/// The prompt for [itemId] is gone (answered, expired or interrupted).
final class PromptCleared extends QueueEvent {
  const PromptCleared(this.itemId);

  final String itemId;
}

/// The daemon heard nothing in a voice clip: no turn ran, so there is no
/// reply and the optimistic bubble is dropped.
final class BlankTurn extends QueueEvent {
  const BlankTurn(this.itemId);

  final String itemId;
}

/// An item failed and stays in the outbox for retry or dismissal.
final class ItemFailed extends QueueEvent {
  const ItemFailed(this.item);

  final SendItem item;
}

/// The FIFO send pipeline, one worker per tier, backed by the outbox.
///
/// The daemon serializes turns per tier, so the queue does too: an item only
/// starts when its tier has no other item in flight. Items wait while the app
/// is offline or backgrounded, and a turn that raises an interactive prompt
/// parks its worker until the prompt is answered (or its guard expires).
///
/// Every state change is written to the outbox first, so a crash never loses
/// a queued message; [recover] reconciles the rows on the next start.
class SendQueue {
  SendQueue({
    required this._api,
    required OutboxDao outbox,
    required Clock clock,
    this._onUnauthorized,
    this._questionGuard = defaultQuestionGuard,
    this._permissionGuard = defaultPermissionGuard,
  }) : _outbox = Outbox(outbox, clock);

  /// Mirrors the daemon's auto-dismiss of an unanswered question.
  static const Duration defaultQuestionGuard = Duration(seconds: 600);

  /// Mirrors the daemon's auto-reject of an unanswered permission.
  static const Duration defaultPermissionGuard = Duration(seconds: 90);

  /// Never auto-retried: the turn may still be running server-side and a
  /// re-send would interrupt it.
  static const String _connectionLost =
      'connection lost - the reply may still arrive; check history';

  static const String _promptExpired = 'prompt expired without an answer';

  final ApiClient _api;
  final Outbox _outbox;
  final void Function()? _onUnauthorized;
  final Duration _questionGuard;
  final Duration _permissionGuard;
  final StreamController<QueueEvent> _events =
      StreamController<QueueEvent>.broadcast();

  /// In-memory items in enqueue order, which is what makes each tier FIFO.
  final Map<String, SendItem> _items = {};

  /// Tiers with a worker loop running (an item in flight or parked).
  final Set<int> _busyTiers = {};

  /// The transcript of a voice turn, kept so a confirm can be re-sent as text.
  final Map<String, String> _transcripts = {};

  PromptState? _prompt;
  _PromptSession? _session;

  /// Serializes prompts across tiers: only one is shown at a time.
  Future<void> _promptGate = Future<void>.value();

  bool _online = false;
  bool _foreground = true;
  bool _disposed = false;

  /// Queue events; broadcast so any number of listeners can subscribe.
  Stream<QueueEvent> get events => _events.stream;

  /// The prompt the user has to answer, if any.
  PromptState? get activePrompt => _prompt;

  /// Adds [item] to the outbox and starts its tier's pipeline when allowed.
  Future<void> enqueue(SendItem item) async {
    if (_disposed) return;
    item.status = SendStatus.queued;
    item.lastError = null;
    _items[item.id] = item;
    await _save(item);
    _emit(ItemUpdated(item));
    _kick();
  }

  /// Daemon reachability, from the connectivity controller.
  void setOnline(bool online) {
    if (_online == online) return;
    _online = online;
    if (online) _kick();
  }

  /// Whether the app is in front; nothing new starts in the background.
  void setForeground(bool foreground) {
    if (_foreground == foreground) return;
    _foreground = foreground;
    if (foreground) _kick();
  }

  /// Reconciles the outbox after a restart.
  ///
  /// Rows left `sending` or `awaitingPrompt` belong to turns killed with the
  /// app, so they become `failed` (the reply may still be on the daemon -
  /// history is the source of truth). A prompt row in particular has no prompt
  /// left to answer it, so it could never drain otherwise. Still-`queued` rows
  /// are rehydrated and drain again; their attachments were never persisted,
  /// so only the message text is re-sent.
  Future<void> recover() async {
    for (final row in await _outbox.all()) {
      if (row.status == SendStatus.sending.name ||
          row.status == SendStatus.awaitingPrompt.name) {
        final item = itemFromRow(row)
          ..status = SendStatus.failed
          ..lastError = 'app was closed mid-turn - check history';
        await _outbox.save(item);
        _emit(ItemFailed(item));
      } else if (row.status == SendStatus.queued.name &&
          !_items.containsKey(row.id)) {
        final item = itemFromRow(row);
        _items[row.id] = item;
        _emit(ItemUpdated(item));
      }
    }
    _kick();
  }

  /// Answers the active question prompt and resumes the parked turn.
  Future<void> answerQuestion(List<List<String>> answers) async {
    final prompt = _prompt;
    final session = _session;
    if (prompt is! QuestionPrompt || session == null) return;
    await _answer(
      session,
      () => _api.postJson(
        Api.question,
        body: {
          'tier': prompt.tier,
          'request_id': prompt.requestId,
          'answers': answers,
          'dismiss': false,
        },
        receiveTimeout: ApiClient.turnTimeout,
      ),
    );
  }

  /// Replies to the active permission prompt (`once`, `always` or `reject`).
  Future<void> answerPermission(String reply) async {
    final prompt = _prompt;
    final session = _session;
    if (prompt is! PermissionPrompt || session == null) return;
    await _answer(
      session,
      () => _api.postJson(
        Api.permission,
        body: {
          'tier': prompt.tier,
          'request_id': prompt.requestId,
          'reply': reply,
        },
        receiveTimeout: ApiClient.turnTimeout,
      ),
    );
  }

  /// Confirms or cancels the active confirm prompt.
  ///
  /// Confirming re-sends the original message with `confirm: true`; cancelling
  /// ends the item without a reply (the caller shows the cancellation).
  Future<void> confirm(bool yes) async {
    final prompt = _prompt;
    final session = _session;
    if (prompt is! ConfirmPrompt || session == null) return;
    if (!yes) {
      _complete(session, const _PromptCancelled());
      return;
    }
    final item = _items[prompt.itemId];
    if (item == null) {
      _complete(session, const _PromptCancelled());
      return;
    }
    await _answer(session, () => _send(item, confirm: true));
  }

  /// Stops whatever [tier] is doing: the in-flight turn and/or a parked prompt.
  Future<void> interrupt(int tier) async {
    try {
      await _api.postJson(Api.interrupt, body: {'tier': tier});
    } on ApiException {
      // Best effort: clearing the local prompt must not depend on the daemon.
    }
    final session = _session;
    if (session != null &&
        session.prompt.tier == tier &&
        !session.result.isCompleted) {
      _complete(session, const _PromptCancelled());
    }
  }

  /// Puts a failed item back in the queue and drains its tier again.
  Future<void> retry(String itemId) async {
    final row = await _row(itemId);
    if (row == null) return;
    final item = _items[itemId] ?? itemFromRow(row);
    item.status = SendStatus.queued;
    item.lastError = null;
    _items[itemId] = item;
    await _save(item);
    _emit(ItemUpdated(item));
    _kick();
  }

  /// Removes an item from the outbox.
  Future<void> dismiss(String itemId) async {
    _items.remove(itemId);
    _transcripts.remove(itemId);
    final session = _session;
    if (session != null &&
        session.prompt.itemId == itemId &&
        !session.result.isCompleted) {
      _complete(session, const _PromptCancelled());
    }
    await _outbox.remove(itemId);
  }

  /// Drops a not-yet-started item from the outbox.
  ///
  /// Returns false when the item is gone or a worker already claimed it (its
  /// turn may be running): only [interrupt] can stop that one. A cancelled
  /// item is never sent.
  Future<bool> cancelQueued(String itemId) async {
    final item = _items[itemId];
    if (item == null || item.status != SendStatus.queued) return false;
    _items.remove(itemId);
    _transcripts.remove(itemId);
    await _outbox.remove(itemId);
    return true;
  }

  /// Stops all work and closes [events].
  ///
  /// An active prompt is cancelled so its worker can unwind; pending turns are
  /// abandoned (their outbox rows stay for [recover] on the next start).
  Future<void> disposeQueue() async {
    if (_disposed) return;
    _disposed = true;
    final session = _session;
    session?.guard?.cancel();
    if (session != null && !session.result.isCompleted) {
      session.result.complete(const _PromptCancelled());
    }
    await _events.close();
  }

  // --- draining ------------------------------------------------------------

  /// Starts a worker for every tier that has queued work and no worker.
  void _kick() {
    if (_disposed || !_online || !_foreground) return;
    final tiers = <int>{
      for (final item in _items.values)
        if (item.status == SendStatus.queued) item.tier,
    };
    for (final tier in tiers) {
      if (_busyTiers.add(tier)) unawaited(_drain(tier));
    }
  }

  /// The FIFO loop of one tier: it keeps a single item in flight at a time.
  Future<void> _drain(int tier) async {
    try {
      while (!_disposed && _online && _foreground) {
        final item = _nextQueued(tier);
        if (item == null) return;
        await _process(item);
      }
    } finally {
      _busyTiers.remove(tier);
      if (!_disposed) _kick();
    }
  }

  SendItem? _nextQueued(int tier) {
    for (final item in _items.values) {
      if (item.tier == tier && item.status == SendStatus.queued) return item;
    }
    return null;
  }

  /// Runs one item's turn until it finishes, fails or is parked on a prompt.
  Future<void> _process(SendItem item) async {
    item.status = SendStatus.sending;
    item.attempts += 1;
    item.lastError = null;
    await _save(item);
    _emit(ItemUpdated(item));

    Map<String, dynamic>? resumed;
    while (!_disposed) {
      final Map<String, dynamic> response;
      try {
        response = resumed ?? await _send(item);
        resumed = null;
      } catch (e) {
        await _fail(item, _errorText(e));
        return;
      }

      final transcript = response['transcript'];
      if (transcript is String && transcript.isNotEmpty) {
        _transcripts[item.id] = transcript;
      }

      switch (parseTurnOutcome(response)) {
        case TurnBlank():
          await _drop(item);
          return;
        case TurnReply reply:
          await _finish(item, reply);
          return;
        case TurnInterrupted interrupted:
          await _finish(item, TurnReply(text: interrupted.text));
          return;
        case TurnQuestion question:
          resumed = await _promptFor(
            item,
            QuestionPrompt(
              itemId: item.id,
              requestId: question.requestId,
              questions: question.questions,
              tier: item.tier,
            ),
            guard: _questionGuard,
          );
          if (resumed == null) return;
        case TurnPermission permission:
          resumed = await _promptFor(
            item,
            PermissionPrompt(
              itemId: item.id,
              requestId: permission.requestId,
              permission: permission.permission,
              patterns: permission.patterns,
              command: permission.command,
              directories: permission.directories,
              tier: item.tier,
            ),
            guard: _permissionGuard,
          );
          if (resumed == null) return;
        case TurnConfirm confirm:
          resumed = await _promptFor(
            item,
            ConfirmPrompt(
              itemId: item.id,
              text: confirm.text,
              action: confirm.action,
              tier: item.tier,
            ),
          );
          if (resumed == null) return;
      }
    }
  }

  /// Sends one turn: JSON text (with uploads) or multipart voice.
  Future<Map<String, dynamic>> _send(SendItem item, {bool confirm = false}) {
    final voicePath = item.voiceFilePath;
    if (voicePath != null && !confirm) return _sendVoice(item, voicePath);
    final message = confirm && item.message.isEmpty
        ? (_transcripts[item.id] ?? '')
        : item.message;
    return _api.postJson(
      Api.text,
      body: {
        'message': message,
        'tier': item.tier,
        if (item.imageDataUrls.isNotEmpty) 'images': item.imageDataUrls,
        if (item.textFiles.isNotEmpty)
          'text_files': [
            for (final file in item.textFiles)
              {'filename': file.filename, 'data': file.dataUrl},
          ],
        if (confirm) 'confirm': true,
      },
      receiveTimeout: ApiClient.turnTimeout,
    );
  }

  Future<Map<String, dynamic>> _sendVoice(SendItem item, String path) async {
    final form = FormData.fromMap({
      'audio': await MultipartFile.fromFile(path, filename: p.basename(path)),
      'tier': '${item.tier}',
    });
    return _api.postMultipart(
      Api.voice,
      form,
      receiveTimeout: ApiClient.turnTimeout,
    );
  }

  // --- prompts -------------------------------------------------------------

  /// Publishes [prompt], waits for its answer, and returns the resumed turn.
  ///
  /// Returns null when the item is over (cancelled, expired or failed). The
  /// caller must not continue the turn in that case.
  Future<Map<String, dynamic>?> _promptFor(
    SendItem item,
    PromptState prompt, {
    Duration? guard,
  }) async {
    item.status = SendStatus.awaitingPrompt;
    await _save(item);
    _emit(ItemUpdated(item));

    final result = await _raise(prompt, guard: guard);
    switch (result) {
      case _PromptResponse(:final json):
        item.status = SendStatus.sending;
        await _save(item);
        _emit(ItemUpdated(item));
        return json;
      case _PromptCancelled():
        await _finish(item, null);
        return null;
      case _PromptExpired():
        await _fail(item, _promptExpired);
        return null;
      case _PromptFailed(:final error):
        await _fail(item, _errorText(error));
        return null;
    }
  }

  /// Shows [prompt] once the prompt slot is free and waits for its result.
  Future<_PromptResult> _raise(PromptState prompt, {Duration? guard}) async {
    final previous = _promptGate;
    final release = Completer<void>();
    _promptGate = release.future;
    await previous;
    if (_disposed) {
      release.complete();
      return const _PromptCancelled();
    }

    final session = _PromptSession(prompt);
    _session = session;
    _prompt = prompt;
    if (guard != null) {
      session.guard = Timer(guard, () {
        _complete(session, const _PromptExpired());
      });
    }
    _emit(PromptRaised(prompt));
    try {
      return await session.result.future;
    } finally {
      session.guard?.cancel();
      if (identical(_session, session)) {
        _session = null;
        _prompt = null;
      }
      _emit(PromptCleared(prompt.itemId));
      release.complete();
    }
  }

  /// Posts an answer and hands its outcome to the parked worker.
  Future<void> _answer(
    _PromptSession session,
    Future<Map<String, dynamic>> Function() post,
  ) async {
    // The guard only protects an *unanswered* prompt. Once the answer is
    // submitted, the resume POST is the rest of the turn and is bounded by
    // the HTTP timeout; leaving the guard armed could expire (and mis-fail)
    // a prompt that was answered while the daemon is still working.
    session.guard?.cancel();
    try {
      final json = await post();
      _complete(session, _PromptResponse(json));
    } catch (error) {
      _complete(session, _PromptFailed(error));
    }
  }

  void _complete(_PromptSession session, _PromptResult result) {
    if (!session.result.isCompleted) session.result.complete(result);
  }

  // --- item outcomes -------------------------------------------------------

  Future<void> _finish(SendItem item, TurnReply? reply) async {
    item.status = SendStatus.done;
    item.lastError = null;
    _items.remove(item.id);
    _transcripts.remove(item.id);
    if (!_disposed) await _outbox.remove(item.id);
    if (reply != null) _emit(ReplyReceived(item.id, reply));
    _emit(ItemUpdated(item));
  }

  /// Drops an item whose turn never happened (a blank voice clip): the
  /// optimistic bubble is pulled back and nothing is left in the outbox.
  Future<void> _drop(SendItem item) async {
    item.status = SendStatus.done;
    _items.remove(item.id);
    _transcripts.remove(item.id);
    if (!_disposed) await _outbox.remove(item.id);
    _emit(BlankTurn(item.id));
  }

  Future<void> _fail(SendItem item, String message) async {
    item.status = SendStatus.failed;
    item.lastError = message;
    await _save(item);
    _emit(ItemFailed(item));
  }

  /// Maps an error to the message the item is failed with.
  String _errorText(Object error) {
    if (error is! ApiException) return 'unexpected error: $error';
    if (error.isUnauthorized) {
      _onUnauthorized?.call();
      return error.message;
    }
    if (error.isNetwork) return _connectionLost;
    return error.message;
  }

  // --- plumbing ------------------------------------------------------------

  Future<void> _save(SendItem item) async {
    if (_disposed) return;
    await _outbox.save(item);
  }

  Future<OutboxRow?> _row(String id) async {
    for (final row in await _outbox.all()) {
      if (row.id == id) return row;
    }
    return null;
  }

  void _emit(QueueEvent event) {
    if (!_events.isClosed) _events.add(event);
  }
}

/// One prompt waiting for an answer: the shown state plus its result slot.
class _PromptSession {
  _PromptSession(this.prompt);

  final PromptState prompt;
  final Completer<_PromptResult> result = Completer<_PromptResult>();
  Timer? guard;
}

/// What an answer (or its absence) produced for a parked prompt.
sealed class _PromptResult {
  const _PromptResult();
}

/// The daemon answered the resume call with the turn's continuation.
final class _PromptResponse extends _PromptResult {
  const _PromptResponse(this.json);

  final Map<String, dynamic> json;
}

/// The answer call failed (the error is handled like any turn error).
final class _PromptFailed extends _PromptResult {
  const _PromptFailed(this.error);

  final Object error;
}

/// The prompt was cancelled by the user, an interrupt or disposal.
final class _PromptCancelled extends _PromptResult {
  const _PromptCancelled();
}

/// Nobody answered within the daemon's own guard.
final class _PromptExpired extends _PromptResult {
  const _PromptExpired();
}
