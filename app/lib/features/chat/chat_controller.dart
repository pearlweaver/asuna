import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:asuna/core/api/api_exception.dart';
import 'package:asuna/core/clock.dart';
import 'package:asuna/core/notifications/notification_service.dart';
import 'package:asuna/core/widgets/home_widget_bridge.dart';
import 'package:asuna/data/models/turn_outcome.dart';
import 'package:asuna/data/queue/send_item.dart';
import 'package:asuna/data/queue/send_queue.dart';
import 'package:asuna/data/repositories/history_repository.dart';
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
/// mixes into another. A sent message stays in the transcript while its queue
/// status moves from queued to running and finally settles as
/// [MessageStatus.sent]; the reply is appended after it, so a live turn reads
/// exactly like a history-seeded one.
class ChatController extends ChangeNotifier {
  ChatController({
    required this._queue,
    required this._history,
    required this._notifier,
    required this._clock,
    bool Function()? isVisible,
    HomeWidgetPublisher? widgetPublisher,
  }) : _isVisible = isVisible ?? _alwaysVisible,
       _widgetPublisher =
           widgetPublisher ?? const UnsupportedHomeWidgetPublisher() {
    _subscription = _queue.events.listen(_onEvent);
  }

  final SendQueue _queue;
  final HistoryReader _history;
  final ReplyNotifier _notifier;
  final Clock _clock;
  final bool Function() _isVisible;
  final HomeWidgetPublisher _widgetPublisher;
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

  /// Starts the single transcript entry that stands for one voice call.
  ///
  /// Call mode already talks to the daemon over its own requests (the avatar
  /// page owns playback and the call controller owns the prompts), so this
  /// writes the entry directly: no outbox item, no queue events. The entry is
  /// appended when the call starts, grows one line per turn through
  /// [appendCallLine] and is settled by [finishCallEntry]. Returns the entry's
  /// message id.
  String startCallEntry({required int tier, required String callId}) {
    final id = 'call-$callId';
    final at = _clock.now();
    _append(
      ChatMessage(
        id: id,
        role: MessageRole.assistant,
        text: '',
        tier: tier,
        at: at,
        call: CallEntry(callId: callId, startedAt: at),
      ),
    );
    _publish();
    return id;
  }

  /// Adds one spoken line to the call entry [entryId].
  void appendCallLine(
    String entryId, {
    required MessageRole role,
    required String text,
    bool interrupted = false,
  }) {
    final found = _update(entryId, (message) {
      final call = message.call;
      if (call == null) return message;
      return message.copyWith(
        call: call.copyWith(
          lines: [
            ...call.lines,
            CallLine(role: role, text: text, interrupted: interrupted),
          ],
        ),
      );
    });
    if (found) _publish();
  }

  /// Finalizes the call entry [entryId]: stamps its end, and drops it when no
  /// line ever landed (a call with nothing said is not a conversation).
  void finishCallEntry(String entryId) {
    final message = _find(entryId);
    final call = message?.call;
    if (call == null) return;
    if (call.isEmpty) {
      _remove(entryId);
    } else {
      _update(
        entryId,
        (message) => message.copyWith(call: call.copyWith(endedAt: _clock.now())),
      );
    }
    _publish();
  }

  /// Stops [tier]'s running turn and drops its not-yet-sent items.
  ///
  /// The queue owns the `/api/interrupt` POST (and clears a parked prompt);
  /// queued items were never sent, so they are cancelled through the queue
  /// instead of being marked while the outbox still sends them. The
  /// controller settles the transcript to match.
  Future<void> interrupt(int tier) async {
    final queued = <String>[];
    final inFlight = <String>[];
    for (final message in _byTier[tier] ?? const <ChatMessage>[]) {
      if (message.role != MessageRole.user) continue;
      switch (message.status) {
        case MessageStatus.pending:
          queued.add(message.id);
        case MessageStatus.sending:
        case MessageStatus.awaitingPrompt:
          inFlight.add(message.id);
        case MessageStatus.sent:
        case MessageStatus.failed:
        case MessageStatus.interrupted:
          break;
      }
    }

    var changed = false;
    for (final id in queued) {
      if (await _queue.cancelQueued(id)) {
        _update(id, (m) => m.copyWith(status: MessageStatus.interrupted));
        changed = true;
      }
    }
    for (final id in inFlight) {
      _update(id, (m) => m.copyWith(status: MessageStatus.interrupted));
      changed = true;
    }
    if (changed) _publish();
    if (inFlight.isNotEmpty) await _queue.interrupt(tier);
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
        if (!_isVisible()) unawaited(_notifyPrompt(prompt));
      case PromptCleared():
        _prompt = null;
        _publish();
      case BlankTurn(:final itemId):
        // Nothing was heard: the voice bubble was optimistic, so take it
        // back - no assistant answer, no notification.
        if (_remove(itemId)) _publish();
      case ItemFailed(:final item):
        if (_update(
          item.id,
          (message) => message.copyWith(status: MessageStatus.failed),
        )) {
          _lastError = item.lastError;
          _publish();
        }
      case ItemUpdated(:final item):
        _applyItemStatus(item);
    }
  }

  /// Mirrors the queue's status onto the transcript bubble.
  ///
  /// The composer tells a merely queued item ([MessageStatus.pending]) from a
  /// turn that is actually running, so the send ring only becomes STOP for the
  /// latter.
  void _applyItemStatus(SendItem item) {
    final message = _find(item.id);
    if (message == null) return;
    final next = switch (item.status) {
      SendStatus.queued => MessageStatus.pending,
      SendStatus.sending => MessageStatus.sending,
      SendStatus.awaitingPrompt => MessageStatus.awaitingPrompt,
      // A finished item settles a running bubble, but never overwrites a
      // stop or failure the user already sees.
      SendStatus.done => switch (message.status) {
        MessageStatus.pending ||
        MessageStatus.sending ||
        MessageStatus.awaitingPrompt => MessageStatus.sent,
        _ => message.status,
      },
      SendStatus.failed => MessageStatus.failed,
    };
    if (next == message.status) return;
    _update(item.id, (message) => message.copyWith(status: next));
    _publish();
  }

  void _onReply(String itemId, TurnReply reply) {
    final pending = _find(itemId);
    if (pending != null) {
      if (pending.status == MessageStatus.pending ||
          pending.status == MessageStatus.sending ||
          pending.status == MessageStatus.awaitingPrompt) {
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
          clipUrl: reply.clip,
          file: reply.file,
          voiceUrl: reply.voiceUrl,
        ),
      );
      _publish();
    }
    if (reply.text.trim().isNotEmpty) {
      // The home-screen widget mirrors the last reply whether or not the app
      // is in front - that is what a widget is for.
      unawaited(_widgetPublisher.publish(lastReply: reply.text));
    }
    if (reply.text.trim().isNotEmpty && !_isVisible()) {
      // The notification's inline reply continues this same conversation:
      // its tier rides the payload into the background handler.
      unawaited(_notifier.notifyReply(reply.text, tier: pending?.tier ?? 1));
    }
  }

  /// Notifies about a prompt with a short hint on how to act on it.
  ///
  /// A prompt blocks the turn, so it matters even more than a reply when the
  /// user is not looking at the app.
  Future<void> _notifyPrompt(PromptState prompt) {
    final (text, hint) = switch (prompt) {
      QuestionPrompt(:final questions) => (
        questions.isEmpty ? 'Asuna has a question' : questions.first.question,
        'Open Asuna to answer',
      ),
      PermissionPrompt(:final permission, :final command) => (
        command == null || command.isEmpty
            ? 'Asuna needs permission: $permission'
            : 'Asuna needs permission: $permission · $command',
        'Open Asuna to allow or reject',
      ),
      ConfirmPrompt(:final text) => (
        text.isEmpty ? 'Asuna needs confirmation' : text,
        'Open Asuna to confirm or cancel',
      ),
    };
    return _notifier.notifyPrompt(text, hint: hint);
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
