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
    this.audioUrl,
    this.file,
    this.voiceUrl,
  });

  final String id;
  final MessageRole role;
  final String text;
  final int tier;
  final DateTime at;
  final MessageStatus status;

  /// Image attached to (user) or sent by (assistant) this message.
  final String? imageUrl;

  /// Audio the assistant generated for this reply.
  final String? audioUrl;

  /// A file the assistant sent with this reply.
  final SentFile? file;

  /// The assistant's spoken version of this reply, when the daemon made one.
  final String? voiceUrl;

  ChatMessage copyWith({
    String? id,
    MessageRole? role,
    String? text,
    int? tier,
    DateTime? at,
    MessageStatus? status,
    Object? imageUrl = _unset,
    Object? audioUrl = _unset,
    Object? file = _unset,
    Object? voiceUrl = _unset,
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
      audioUrl: identical(audioUrl, _unset)
          ? this.audioUrl
          : audioUrl as String?,
      file: identical(file, _unset) ? this.file : file as SentFile?,
      voiceUrl: identical(voiceUrl, _unset)
          ? this.voiceUrl
          : voiceUrl as String?,
    );
  }
}

/// Sentinel for [ChatMessage.copyWith]: distinguishes "not given" from null.
const Object _unset = Object();
