/// The parsed outcome of one daemon turn: a final reply, or one of the
/// interactive states that expects an answer before the turn can continue.
sealed class TurnOutcome {
  const TurnOutcome();
}

/// A normal assistant reply, with optional media and voice extras.
class TurnReply extends TurnOutcome {
  const TurnReply({
    required this.text,
    this.image,
    this.clip,
    this.file,
    this.transcript,
    this.voiceUrl,
  });

  final String text;
  final String? image;

  /// The authentic voice clip for this reply (`/api/clip/<id>`), when the
  /// daemon resolved one.
  final String? clip;

  final SentFile? file;
  final String? transcript;

  /// The user's own recording of the turn (`/api/voice/<file>`), when the
  /// turn came from a voice message.
  final String? voiceUrl;
}

/// The model is asking the user a question and the turn is blocked on it.
class TurnQuestion extends TurnOutcome {
  const TurnQuestion({
    required this.requestId,
    required this.questions,
    required this.tier,
  });

  final String requestId;
  final List<QuestionField> questions;
  final int tier;
}

/// A tool call needs permission before the turn can continue.
class TurnPermission extends TurnOutcome {
  const TurnPermission({
    required this.requestId,
    required this.permission,
    required this.patterns,
    this.command,
    required this.directories,
    required this.tier,
  });

  final String requestId;
  final String permission;
  final List<String> patterns;
  final String? command;
  final List<String> directories;
  final int tier;
}

/// The daemon wants confirmation before running an action.
class TurnConfirm extends TurnOutcome {
  const TurnConfirm({required this.text, this.action});

  final String text;
  final String? action;
}

/// The turn was stopped before it produced a reply.
class TurnInterrupted extends TurnOutcome {
  const TurnInterrupted({required this.text});

  final String text;
}

/// The daemon heard nothing in a voice clip: no turn ran and there is no
/// reply to show. The caller drops the optimistic bubble instead of
/// rendering an empty answer.
class TurnBlank extends TurnOutcome {
  const TurnBlank();
}

/// One field of an interactive question form.
class QuestionField {
  const QuestionField({
    required this.key,
    required this.question,
    required this.description,
    required this.options,
    required this.multiple,
    required this.custom,
  });

  factory QuestionField.fromJson(Map<String, dynamic> json) => QuestionField(
    key: (json['key'] as String?) ?? '',
    question: (json['question'] as String?) ?? '',
    description: (json['description'] as String?) ?? '',
    options: _parseOptions(json['options']),
    multiple: json['multiple'] == true,
    custom: json['custom'] == true,
  );

  final String key;
  final String question;
  final String description;
  final List<QuestionOption> options;
  final bool multiple;
  final bool custom;

  static List<QuestionOption> _parseOptions(dynamic value) => value is List
      ? value
            .whereType<Map<String, dynamic>>()
            .map(QuestionOption.fromJson)
            .toList()
      : const <QuestionOption>[];
}

/// One selectable answer in a [QuestionField].
class QuestionOption {
  const QuestionOption({required this.label, required this.description});

  factory QuestionOption.fromJson(Map<String, dynamic> json) => QuestionOption(
    label: (json['label'] as String?) ?? '',
    description: (json['description'] as String?) ?? '',
  );

  final String label;
  final String description;
}

/// A file the assistant sent in a reply.
class SentFile {
  const SentFile({required this.url, required this.filename});

  factory SentFile.fromJson(Map<String, dynamic> json) => SentFile(
    url: (json['url'] as String?) ?? '',
    filename: (json['filename'] as String?) ?? '',
  );

  final String url;
  final String filename;
}

/// Parse a daemon turn payload into its [TurnOutcome].
///
/// Precedence matters: a payload can carry several flags at once, so the
/// interactive states win over a plain reply in this exact order:
/// blank, permission, question, confirm, interrupted, reply.
TurnOutcome parseTurnOutcome(Map<String, dynamic> json) {
  if (json['blank'] == true) {
    // Nothing was heard in a voice clip: the daemon ran no turn, so there is
    // no reply (and `text` is null) - not an empty assistant answer.
    return const TurnBlank();
  }
  if (json['permission_required'] == true) {
    return TurnPermission(
      requestId: (json['request_id'] as String?) ?? '',
      permission: (json['permission'] as String?) ?? '',
      patterns: _stringList(json['patterns']),
      command: json['command'] as String?,
      directories: _stringList(json['directories']),
      tier: (json['tier'] as num?)?.toInt() ?? 0,
    );
  }
  if (json['question_required'] == true) {
    final questions = json['questions'];
    return TurnQuestion(
      requestId: (json['request_id'] as String?) ?? '',
      questions: questions is List
          ? questions
                .whereType<Map<String, dynamic>>()
                .map(QuestionField.fromJson)
                .toList()
          : const <QuestionField>[],
      tier: (json['tier'] as num?)?.toInt() ?? 0,
    );
  }
  if (json['confirm_required'] == true) {
    return TurnConfirm(
      text: (json['text'] as String?) ?? '',
      action: json['action'] as String?,
    );
  }
  if (json['interrupted'] == true) {
    return TurnInterrupted(text: (json['text'] as String?) ?? '');
  }
  final file = json['file'];
  return TurnReply(
    text: (json['text'] as String?) ?? '',
    image: json['image'] as String?,
    clip: json['clip'] as String?,
    file: file is Map<String, dynamic> ? SentFile.fromJson(file) : null,
    transcript: json['transcript'] as String?,
    voiceUrl: json['voice'] as String?,
  );
}

List<String> _stringList(dynamic value) =>
    value is List ? value.whereType<String>().toList() : const <String>[];
