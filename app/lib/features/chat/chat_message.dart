import 'package:asuna/data/models/turn_outcome.dart';

/// Who authored one message in a chat transcript.
enum MessageRole {
  /// The user's own message (typed text, attachments or a voice clip).
  user,

  /// Asuna's reply.
  assistant,
}

/// Where a chat message is in its journey through the send queue.
enum MessageStatus {
  /// Waiting in the outbox: not sent yet.
  pending,

  /// A turn for this message is running on the daemon.
  sending,

  /// The turn is parked on a question, permission or confirm prompt.
  awaitingPrompt,

  /// The turn finished; the message is part of the settled transcript.
  sent,

  /// The turn failed; the message stays so it can be retried or dismissed.
  failed,

  /// The user stopped the turn before it produced a final reply.
  interrupted,
}

/// One spoken line of a call's transcript.
class CallLine {
  const CallLine({
    required this.role,
    required this.text,
    this.interrupted = false,
  });

  /// Who spoke: [MessageRole.user] is `You`, [MessageRole.assistant] `Asuna`.
  final MessageRole role;

  /// What was said (the partial reply for an interrupted turn).
  final String text;

  /// The turn was stopped before it finished; the line is marked.
  final bool interrupted;

  /// The line as plain text: `You: hello`, `Asuna: hi [interrupted]`.
  String get rendered {
    final label = role == MessageRole.user ? 'You' : 'Asuna';
    final body = [
      if (text.isNotEmpty) text,
      if (interrupted) '[interrupted]',
    ].join(' ');
    return '$label: $body';
  }
}

/// The chat entry that stands for one whole voice call.
///
/// A call is one conversation, not a pile of voice bubbles: the entry is
/// appended when the call starts, grows one [CallLine] per spoken turn and is
/// finalized (with its end time) on hang-up. [summary] is the collapsed
/// header; the lines are the expandable transcript.
class CallEntry {
  const CallEntry({
    required this.callId,
    required this.startedAt,
    this.endedAt,
    this.lines = const [],
  });

  /// The id shared with the daemon (the vault groups the call's turns by it).
  final String callId;

  /// When the call began: the summary's hour and the duration's origin.
  final DateTime startedAt;

  /// When the call was hung up; null while it runs.
  final DateTime? endedAt;

  /// The spoken turns, in order.
  final List<CallLine> lines;

  bool get ended => endedAt != null;

  bool get isEmpty => lines.isEmpty;

  /// How long the call lasted; zero while it is still running.
  Duration get duration => (endedAt ?? startedAt).difference(startedAt);

  /// `Voice call · 4 min · 14:32`: the collapsed header.
  String get summary {
    final local = startedAt.toLocal();
    final h = local.hour.toString().padLeft(2, '0');
    final m = local.minute.toString().padLeft(2, '0');
    return 'Voice call · ${_durationLabel(duration)} · $h:$m';
  }

  CallEntry copyWith({DateTime? endedAt, List<CallLine>? lines}) => CallEntry(
    callId: callId,
    startedAt: startedAt,
    endedAt: endedAt ?? this.endedAt,
    lines: lines ?? this.lines,
  );
}

/// `42 s` under a minute, `4 min` from then on.
String _durationLabel(Duration duration) {
  final seconds = duration.inSeconds < 0 ? 0 : duration.inSeconds;
  if (seconds < 60) return '$seconds s';
  return '${Duration(seconds: seconds).inMinutes} min';
}

/// One immutable message in a tier's chat transcript.
///
/// [id] is the identity the controller tracks a message by: a [SendItem]
/// id for messages the user sent (so [ChatController.retry] can find them),
/// or a synthetic id for history and reply messages.
class ChatMessage {
  const ChatMessage({
    required this.id,
    required this.role,
    required this.text,
    required this.tier,
    required this.at,
    this.status = MessageStatus.sent,
    this.imageUrl,
    this.clipUrl,
    this.file,
    this.voiceUrl,
    this.call,
  });

  final String id;
  final MessageRole role;
  final String text;
  final int tier;
  final DateTime at;
  final MessageStatus status;

  /// Image attached to (user) or sent by (assistant) this message.
  final String? imageUrl;

  /// The authentic voice clip the daemon attached to this reply.
  final String? clipUrl;

  /// A file the assistant sent with this reply.
  final SentFile? file;

  /// The user's own voice recording of the message that produced this reply,
  /// when it came from a voice message.
  final String? voiceUrl;

  /// Set when this message is a whole call's entry instead of a bubble.
  final CallEntry? call;

  ChatMessage copyWith({
    String? id,
    MessageRole? role,
    String? text,
    int? tier,
    DateTime? at,
    MessageStatus? status,
    Object? imageUrl = _unset,
    Object? clipUrl = _unset,
    Object? file = _unset,
    Object? voiceUrl = _unset,
    Object? call = _unset,
  }) {
    return ChatMessage(
      id: id ?? this.id,
      role: role ?? this.role,
      text: text ?? this.text,
      tier: tier ?? this.tier,
      at: at ?? this.at,
      status: status ?? this.status,
      imageUrl: identical(imageUrl, _unset)
          ? this.imageUrl
          : imageUrl as String?,
      clipUrl: identical(clipUrl, _unset) ? this.clipUrl : clipUrl as String?,
      file: identical(file, _unset) ? this.file : file as SentFile?,
      voiceUrl: identical(voiceUrl, _unset)
          ? this.voiceUrl
          : voiceUrl as String?,
      call: identical(call, _unset) ? this.call : call as CallEntry?,
    );
  }
}

/// Sentinel for [ChatMessage.copyWith]: distinguishes "not given" from null.
const Object _unset = Object();
