/// Where a queued message is in its journey to the daemon.
enum SendStatus {
  /// Waiting in the outbox for its tier's pipeline to pick it up.
  queued,

  /// A turn for this item is running on the daemon.
  sending,

  /// The turn is parked on a question, permission or confirm prompt.
  awaitingPrompt,

  /// The turn finished; the item leaves the outbox.
  done,

  /// The turn (or the prompt answering it) failed; the item stays in the
  /// outbox so it can be retried or dismissed.
  failed,
}

/// One text/code attachment riding along with a message.
///
/// [dataUrl] is the daemon's upload shape: a `data:` URL carrying the file.
class TextAttachment {
  const TextAttachment({required this.filename, required this.dataUrl});

  final String filename;
  final String dataUrl;
}

/// One message waiting to be sent, with everything the daemon needs.
///
/// [status], [attempts] and [lastError] are mutable because a single item is
/// carried through the queue's state machine; the message payload itself is
/// fixed at enqueue time.
class SendItem {
  SendItem({
    required this.id,
    required this.message,
    required this.tier,
    this.imageDataUrls = const [],
    this.textFiles = const [],
    this.voiceFilePath,
    this.status = SendStatus.queued,
    this.attempts = 0,
    this.lastError,
  });

  /// Stable identity across the in-memory queue and the outbox row.
  final String id;

  /// The typed message, or the transcript for a voice item.
  final String message;

  /// The tier whose daemon session serializes this turn.
  final int tier;

  /// Image uploads as `data:` URLs.
  final List<String> imageDataUrls;

  /// Text/code/document attachments.
  final List<TextAttachment> textFiles;

  /// A recorded clip to send to `/api/voice` instead of text.
  final String? voiceFilePath;

  SendStatus status;
  int attempts;
  String? lastError;
}
