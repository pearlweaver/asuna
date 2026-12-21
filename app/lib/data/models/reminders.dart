/// One row from Reminders.md as served by the daemon.
class Reminder {
  const Reminder({
    required this.id,
    required this.due,
    this.repeat,
    required this.text,
    this.overdue = false,
    this.delivered,
  });

  factory Reminder.fromJson(Map<String, dynamic> json) => Reminder(
        id: (json['id'] as String?) ?? '',
        due: (json['due'] as String?) ?? '',
        repeat: json['repeat'] as String?,
        text: (json['text'] as String?) ?? '',
        overdue: json['overdue'] == true,
        delivered: json['delivered'] as String?,
      );

  final String id;
  final String due;
  final String? repeat;
  final String text;
  final bool overdue;
  final String? delivered;
}

/// The three buckets the reminders endpoint returns.
class ReminderBuckets {
  const ReminderBuckets({
    required this.pending,
    required this.missed,
    required this.delivered,
  });

  factory ReminderBuckets.fromJson(Map<String, dynamic> json) =>
      ReminderBuckets(
        pending: _parseList(json['pending']),
        missed: _parseList(json['missed']),
        delivered: _parseList(json['delivered']),
      );

  final List<Reminder> pending;
  final List<Reminder> missed;
  final List<Reminder> delivered;

  static List<Reminder> _parseList(dynamic value) => value is List
      ? value
          .whereType<Map<String, dynamic>>()
          .map(Reminder.fromJson)
          .toList()
      : const <Reminder>[];
}
