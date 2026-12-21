import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:perla/core/api/api_exception.dart';
import 'package:perla/core/clock.dart';
import 'package:perla/core/notifications/notification_service.dart';
import 'package:perla/data/models/turn_outcome.dart';
import 'package:perla/data/queue/send_item.dart';
import 'package:perla/data/queue/send_queue.dart';
import 'package:perla/data/repositories/history_repository.dart';
import 'package:uuid/uuid.dart';

import 'chat_message.dart';

/// The chat surface's whole state: one transcript per tier plus the prompt.
class ChatState {
  const ChatState({this.byTier = const {}, this.prompt, this.lastError});

  /// Transcripts keyed by tier; a tier only appears once it has messages.
  final Map<int, List<ChatMessage>> byTier;

  /// The interactive prompt the user has to answer, if any.
  final PromptState? prompt;

  /// The error of the last failed operation, if any.
  final String? lastError;

  /// The transcript of [tier] (empty when the tier has none yet).
  List<ChatMessage> messagesFor(int tier) => byTier[tier] ?? const [];
}

/// Turns [SendQueue] events into the chat transcript and prompt state.
///
/// The transcript is per tier: every message carries its tier and only that
/// tier's list is ever touched, so a parked or failed turn on one tier never
/// mixes into another. A sent message stays in the transcript and settles from
/// [MessageStatus.pending] to [MessageStatus.sent]; the reply is appended
/// after it, so a live turn reads exactly like a history-seeded one.
class ChatController extends ChangeNotifier {
  ChatController({
    required this._queue,
    required this._history,
    required this._notifier,
    required this._clock,
    bool Function()? isVisible,
  }) : _isVisible = isVisible ?? _alwaysVisible {
    _subscription = _queue.events.listen(_onEvent);
  }

  final SendQueue _queue;
  final HistoryReader _history;
  final ReplyNotifier _notifier;
  final Clock _clock;
  final bool Function() _isVisible;
  final Uuid _uuid = const Uuid();

  /// Transcripts, mutated in place and copied into [state] on every publish.
  final Map<int, List<ChatMessage>> _byTier = {};

  late final StreamSubscription<QueueEvent> _subscription;

  PromptState? _prompt;
  String? _lastError;
  ChatState _state = const ChatState();

  /// Set once [dispose] ran; late events from the queue are then ignored.
  bool _disposed = false;

  /// The latest snapshot; replaced (never mutated) on every change.
  ChatState get state => _state;

  /// Seeds the transcripts from today's history.
  ///
  /// Each entry becomes a user message (its input) followed by an assistant
  /// message (its response) under the entry's tier, in the daemon's order and
  /// skipping empty strings. This replaces the current transcripts, so it is
  /// meant for opening the chat, not for refreshing it under live turns.
  Future<void> loadToday() async {
    final date = _dateString(_clock.now());
    try {
      final day = await _history.day(date);
      _byTier.clear();
      for (var i = 0; i < day.value.length; i++) {
        final entry = day.value[i];
        final at = _entryAt(date, entry.time);
        if (entry.input.isNotEmpty) {
          _append(
            ChatMessage(
              id: 'history-$date-$i-user',
              role: MessageRole.user,
              text: entry.input,
              tier: entry.tier,
              at: at,
            ),
          );
        }
        if (entry.response.isNotEmpty) {
          _append(
            ChatMessage(
              id: 'history-$date-$i-assistant',
              role: MessageRole.assistant,
              text: entry.response,
              tier: entry.tier,
              at: at,
            ),
          );
        }
      }
      _lastError = null;
      _publish();
    } on ApiException catch (error) {
      _lastError = error.message;
      _publish();
    }
  }

  /// Appends a pending user message and queues it for [tier].
  Future<void> sendText(
    String text, {
    int tier = 1,
    List<String> imageDataUrls = const [],
    List<TextAttachment> textFiles = const [],
  }) async {
    final item = SendItem(
      id: _uuid.v4(),
      message: text,
      tier: tier,
      imageDataUrls: imageDataUrls,
      textFiles: textFiles,
    );
    _lastError = null;
    _append(
      ChatMessage(
        id: item.id,
        role: MessageRole.user,
        text: text,
        tier: tier,
        at: _clock.now(),
        status: MessageStatus.pending,
        imageUrl: imageDataUrls.isEmpty ? null : imageDataUrls.first,
      ),
    );
    _publish();
    await _queue.enqueue(item);
  }

  /// Appends a pending voice message and queues the clip for [tier].
  ///
  /// The bubble starts as the placeholder `Voice message`: the daemon's
  /// transcript of the clip is not part of the queue's reply events.
  Future<void> sendVoice(String filePath, {int tier = 1}) async {
    final item = SendItem(
      id: _uuid.v4(),
      message: '',
      tier: tier,
      voiceFilePath: filePath,
    );
    _lastError = null;
    _append(
      ChatMessage(
        id: item.id,
        role: MessageRole.user,
        text: 'Voice message',
        tier: tier,
        at: _clock.now(),
        status: MessageStatus.pending,
      ),
    );
    _publish();
    await _queue.enqueue(item);
  }

  /// Stops [tier] and marks its in-flight messages interrupted.
  ///
  /// The queue owns the `/api/interrupt` POST (and clears a parked prompt);
  /// the controller only settles the transcript.
  Future<void> interrupt(int tier) async {
    final inFlight = [
      for (final message in _byTier[tier] ?? const <ChatMessage>[])
        if (message.role == MessageRole.user &&
            message.status == MessageStatus.pending)
          message.id,
    ];
    for (final id in inFlight) {
      _update(
        id,
        (message) => message.copyWith(status: MessageStatus.interrupted),
      );
    }
    if (inFlight.isNotEmpty) _publish();
    await _queue.interrupt(tier);
  }

  /// Answers the active question prompt; the queue builds the request body.
  Future<void> answerQuestion(List<List<String>> answers) =>
      _queue.answerQuestion(answers);

  /// Answers the active permission prompt (`once`, `always` or `reject`).
  Future<void> answerPermission(String reply) => _queue.answerPermission(reply);

  /// Confirms or rejects the active confirm prompt.
  ///
  /// Confirming lets the queue re-send the original message; rejecting ends
  /// the turn without a reply, so a `cancelled` assistant message is appended
  /// and the user's message settles as interrupted.
  Future<void> confirm(bool yes) async {
    final prompt = _queue.activePrompt;
    if (!yes && prompt is ConfirmPrompt) {
      _update(
        prompt.itemId,
        (message) => message.copyWith(status: MessageStatus.interrupted),
      );
      _append(
        ChatMessage(
          id: _uuid.v4(),
          role: MessageRole.assistant,
          text: 'cancelled',
          tier: prompt.tier,
          at: _clock.now(),
        ),
      );
      _publish();
    }
    await _queue.confirm(yes);
  }

  /// Re-queues a failed message and clears its error.
  Future<void> retry(String itemId) async {
    final found = _update(
      itemId,
      (message) => message.copyWith(status: MessageStatus.pending),
    );
    if (found) {
      _lastError = null;
      _publish();
    }
    await _queue.retry(itemId);
  }

  /// Removes a message from the transcript and drops its outbox row.
  ///
  /// Used by the failed-message chip: the queue deletes the persisted item,
  /// so the transcript and the outbox agree again.
  Future<void> dismiss(String itemId) async {
    if (_remove(itemId)) {
      _lastError = null;
      _publish();
    }
    await _queue.dismiss(itemId);
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(_subscription.cancel());
    super.dispose();
  }

  // --- queue events --------------------------------------------------------

  void _onEvent(QueueEvent event) {
    switch (event) {
      case ReplyReceived(:final itemId, :final reply):
        _onReply(itemId, reply);
      case PromptRaised(:final prompt):
        _prompt = prompt;
        _publish();
      case PromptCleared():
        _prompt = null;
        _publish();
      case ItemFailed(:final item):
        if (_update(
          item.id,
          (message) => message.copyWith(status: MessageStatus.failed),
        )) {
          _lastError = item.lastError;
          _publish();
        }
      case ItemUpdated():
      // The transcript already reflects enqueue, prompts and replies; item
      // status changes alone (queued, sending, done) add nothing to it.
    }
  }

  void _onReply(String itemId, TurnReply reply) {
    final pending = _find(itemId);
    if (pending != null) {
      if (pending.status == MessageStatus.pending) {
        _update(
          itemId,
          (message) => message.copyWith(status: MessageStatus.sent),
        );
      }
      _append(
        ChatMessage(
          id: _uuid.v4(),
          role: MessageRole.assistant,
          text: reply.text,
          tier: pending.tier,
          at: _clock.now(),
          imageUrl: reply.image,
          audioUrl: reply.audio,
          file: reply.file,
          voiceUrl: reply.voiceUrl,
        ),
      );
      _publish();
    }
    if (!_isVisible()) unawaited(_notifier.notifyReply(reply.text));
  }

  // --- transcript plumbing ------------------------------------------------

  void _append(ChatMessage message) {
    (_byTier[message.tier] ??= <ChatMessage>[]).add(message);
  }

  ChatMessage? _find(String id) {
    for (final messages in _byTier.values) {
      for (final message in messages) {
        if (message.id == id) return message;
      }
    }
    return null;
  }

  bool _update(String id, ChatMessage Function(ChatMessage) update) {
    for (final messages in _byTier.values) {
      for (var i = 0; i < messages.length; i++) {
        if (messages[i].id == id) {
          messages[i] = update(messages[i]);
          return true;
        }
      }
    }
    return false;
  }

  /// Drops the message with [id] from its tier's transcript.
  bool _remove(String id) {
    for (final messages in _byTier.values) {
      final index = messages.indexWhere((message) => message.id == id);
      if (index >= 0) {
        messages.removeAt(index);
        return true;
      }
    }
    return false;
  }

  /// Publishes an immutable snapshot of the internal state.
  void _publish() {
    if (_disposed) return;
    _state = ChatState(
      byTier: Map.unmodifiable({
        for (final entry in _byTier.entries)
          entry.key: List<ChatMessage>.unmodifiable(entry.value),
      }),
      prompt: _prompt,
      lastError: _lastError,
    );
    notifyListeners();
  }

  // --- formatting ---------------------------------------------------------

  String _dateString(DateTime time) =>
      '${time.year.toString().padLeft(4, '0')}-'
      '${time.month.toString().padLeft(2, '0')}-'
      '${time.day.toString().padLeft(2, '0')}';

  /// A history entry's `HH:MM` time on [date], falling back to now.
  DateTime _entryAt(String date, String time) =>
      DateTime.tryParse('$date $time') ??
      DateTime.tryParse(time) ??
      _clock.now();

  static bool _alwaysVisible() => true;
}
