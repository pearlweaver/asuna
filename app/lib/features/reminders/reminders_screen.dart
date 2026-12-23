import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:asuna/core/api/api_exception.dart';
import 'package:asuna/data/models/reminders.dart';
import 'package:asuna/data/repositories/cached.dart';
import 'package:asuna/core/audio/sfx.dart';
import 'package:asuna/ui/theme/sao_theme.dart';
import 'package:asuna/ui/widgets/panel.dart';
import 'package:asuna/ui/widgets/sao_window.dart';
import 'package:asuna/ui/widgets/section_label.dart';
import 'package:asuna/ui/widgets/selection_bar.dart';

import 'reminders_providers.dart';

/// The reminders destination.
///
/// Three hairline lists (PENDING / MISSED / DELIVERED) plus a composer and
/// per-pending-row edit/cancel actions. The daemon is the only writer to
/// Reminders.md and its route accepts any authenticated session, so the
/// phone gets the same controls as the desktop. Every successful load
/// resyncs scheduled notifications through [remindersProvider].
class RemindersScreen extends ConsumerStatefulWidget {
  const RemindersScreen({super.key});

  @override
  ConsumerState<RemindersScreen> createState() => _RemindersScreenState();
}

class _RemindersScreenState extends ConsumerState<RemindersScreen> {
  /// The last cancel failure, shown under the header until the next attempt.
  ({String text, bool error})? _cancelStatus;

  /// The reminder the composer is editing, if any; null means create mode.
  Reminder? _editing;

  void _beginEdit(Reminder reminder) {
    setState(() {
      _cancelStatus = null;
      _editing = reminder;
    });
  }

  void _stopEditing() {
    if (_editing == null) return;
    setState(() => _editing = null);
  }

  Future<void> _confirmCancel(Reminder reminder) async {
    final confirmed = await _showSaoDialog<bool>(
      context,
      builder: (dialogContext) => SaoWindow(
        title: 'Cancel reminder',
        confirmTooltip: 'Cancel the reminder',
        cancelTooltip: 'Keep it',
        onConfirm: () => Navigator.of(dialogContext).pop(true),
        onCancel: () => Navigator.of(dialogContext).pop(false),
        child: Text(
          reminder.text,
          style: TextStyle(
            fontFamily: 'SAOUI',
            fontSize: 13,
            height: 1.35,
            color: context.sao.text,
          ),
        ),
      ),
    );
    if (confirmed != true || !mounted) return;

    try {
      final result = await ref
          .read(remindersRepositoryProvider)
          .cancel(reminder.id);
      if (!mounted) return;
      if (result.ok) {
        setState(() => _cancelStatus = null);
        ref.invalidate(remindersProvider);
      } else {
        setState(
          () => _cancelStatus = (
            text: result.error ?? 'Could not cancel the reminder.',
            error: true,
          ),
        );
      }
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() => _cancelStatus = (text: e.message, error: true));
    }
  }

  @override
  Widget build(BuildContext context) {
    final sao = context.sao;
    final reminders = ref.watch(remindersProvider);
    final fetchedAt = reminders.value?.fetchedAt;
    final status = _cancelStatus;

    return ColoredBox(
      color: sao.canvas,
      child: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 10, 12, 6),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: 6,
                children: [
                  Row(
                    children: [
                      const SaoSectionLabel('Reminders'),
                      const Spacer(),
                      _GlyphRing(
                        key: const ValueKey('reminders-refresh'),
                        glyph: _Glyph.refresh,
                        onTap: () => ref.invalidate(remindersProvider),
                      ),
                    ],
                  ),
                  if (fetchedAt != null)
                    _CachedBanner(
                      key: const ValueKey('reminders-cached'),
                      text: _asOf(fetchedAt),
                    ),
                ],
              ),
            ),
            if (status != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 0, 12, 6),
                child: Text(
                  status.text,
                  key: const ValueKey('reminders-status'),
                  style: TextStyle(
                    fontFamily: 'SAOUI',
                    fontSize: 11,
                    color: status.error ? sao.danger : sao.muted,
                  ),
                ),
              ),
            Expanded(
              child: reminders.when(
                data: _buckets,
                loading: () => const _Loading(),
                error: (error, stack) =>
                    _Failure(onRetry: () => ref.invalidate(remindersProvider)),
              ),
            ),
            _CreateForm(
              key: ValueKey('composer-${_editing?.id ?? 'new'}'),
              editing: _editing,
              onDone: _stopEditing,
            ),
          ],
        ),
      ),
    );
  }

  Widget _buckets(Cached<ReminderBuckets> cached) {
    final buckets = cached.value;
    if (buckets.pending.isEmpty &&
        buckets.missed.isEmpty &&
        buckets.delivered.isEmpty) {
      return const _Empty('NO REMINDERS');
    }
    // A live snapshot means the daemon just answered; cache-only data means we
    // cannot reach it, so mutations are not offered.
    final online = cached.hasLiveConnection;

    return ListView(
      children: [
        if (buckets.pending.isNotEmpty)
          _section('Pending', [
            for (final reminder in buckets.pending)
              _row(reminder, bucket: _Bucket.pending, online: online),
          ]),
        if (buckets.missed.isNotEmpty)
          _section('Missed', [
            for (final reminder in buckets.missed)
              _row(reminder, bucket: _Bucket.missed, online: online),
          ]),
        if (buckets.delivered.isNotEmpty)
          _section('Delivered', [
            for (final reminder in buckets.delivered)
              _row(reminder, bucket: _Bucket.delivered, online: online),
          ]),
      ],
    );
  }

  Widget _section(String title, List<Widget> rows) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(12, 12, 12, 4),
        child: SaoSectionLabel(title),
      ),
      ...rows,
    ],
  );

  Widget _row(
    Reminder reminder, {
    required _Bucket bucket,
    required bool online,
  }) {
    final sao = context.sao;
    final overdue = bucket == _Bucket.pending && reminder.overdue;
    final stamp = bucket == _Bucket.delivered
        ? (reminder.delivered ?? reminder.due)
        : reminder.due;

    final row = SaoSelectionRow(
      key: ValueKey('reminder-${reminder.id}'),
      leading: overdue
          ? _WarningGlyph(key: ValueKey('reminder-overdue-${reminder.id}'))
          : null,
      label: reminder.text,
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 8,
        children: [
          Text(
            _dueLabel(stamp),
            style: _metaStyle(overdue ? sao.danger : sao.muted),
          ),
          if (bucket == _Bucket.pending) ...[
            _GlyphRing(
              key: ValueKey('reminder-edit-${reminder.id}'),
              glyph: _Glyph.edit,
              size: 24,
              onTap: online ? () => _beginEdit(reminder) : null,
            ),
            _GlyphRing(
              key: ValueKey('reminder-cancel-${reminder.id}'),
              glyph: _Glyph.cross,
              size: 24,
              onTap: online ? () => _confirmCancel(reminder) : null,
            ),
          ],
        ],
      ),
    );
    if (!overdue) return row;

    // SaoSelectionRow paints its label with SaoColors.text, so the overdue row
    // scopes a danger-tinted palette to itself rather than growing the shared
    // widget's API for one colour.
    return Theme(
      data: Theme.of(context)
          .copyWith(extensions: [sao.copyWith(text: sao.danger)]),
      child: row,
    );
  }
}

/// Which list a reminder row belongs to.
enum _Bucket { pending, missed, delivered }

/// The composer: text, due date and time, repeat and a ring. In edit mode it
/// is prefilled from [editing] and saves through the same validation gate as
/// a create.
class _CreateForm extends ConsumerStatefulWidget {
  const _CreateForm({super.key, this.editing, this.onDone});

  /// The pending reminder being edited, or null for create mode.
  final Reminder? editing;

  /// Called when the edit ends (saved or abandoned) so the screen can drop
  /// back to create mode.
  final VoidCallback? onDone;

  @override
  ConsumerState<_CreateForm> createState() => _CreateFormState();
}

class _CreateFormState extends ConsumerState<_CreateForm> {
  final _text = TextEditingController();
  final _repeat = TextEditingController();
  late DateTime _due;
  bool _busy = false;
  ({String text, bool error})? _status;

  @override
  void initState() {
    super.initState();
    final editing = widget.editing;
    // The next quarter hour: a sensible default the due editor adjusts.
    _due =
        (editing == null ? null : DateTime.tryParse(editing.due)) ??
        _nextQuarterHour(ref.read(remindersClockProvider).now());
    if (editing != null) {
      _text.text = editing.text;
      _repeat.text = editing.repeat ?? '';
    }
  }

  @override
  void dispose() {
    _text.dispose();
    _repeat.dispose();
    super.dispose();
  }

  String get _dateLabel => _formatDate(_due);

  String get _timeLabel => _formatTime(_due);

  Future<void> _editDue() async {
    final picked = await _showSaoDialog<DateTime>(
      context,
      builder: (_) => _DueEditor(initial: _due),
    );
    if (picked == null || !mounted) return;
    setState(() => _due = picked);
  }

  Future<void> _save() async {
    final text = _text.text.trim();
    if (text.isEmpty) {
      setState(() => _status = (text: 'Enter reminder text', error: true));
      return;
    }
    setState(() {
      _busy = true;
      _status = null;
    });
    try {
      final repeat = _repeat.text.trim();
      final due = '${_dateLabel}T$_timeLabel';
      final repository = ref.read(remindersRepositoryProvider);
      final editing = widget.editing;
      final result = editing == null
          ? await repository.create(
              text: text,
              due: due,
              repeat: repeat.isEmpty ? null : repeat,
            )
          : await repository.edit(
              id: editing.id,
              text: text,
              due: due,
              // An empty token clears the recurrence.
              repeat: repeat,
            );
      if (!mounted) return;
      if (result.ok) {
        _text.clear();
        _repeat.clear();
        // Reload the buckets; the reload resyncs the notifications.
        ref.invalidate(remindersProvider);
        widget.onDone?.call();
      } else {
        setState(
          () => _status = (
            text: result.error ?? 'Could not save the reminder.',
            error: true,
          ),
        );
      }
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() => _status = (text: e.message, error: true));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final sao = context.sao;
    final online =
        ref.watch(remindersProvider).value?.hasLiveConnection ?? false;
    final canEdit = online && !_busy;
    final status = _status;
    final editing = widget.editing;

    return Material(
      type: MaterialType.transparency,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
        child: SaoPanel(
          padding: const EdgeInsets.all(10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 8,
            children: [
              SaoSectionLabel(editing == null ? 'New reminder' : 'Edit reminder'),
              _field(
                context,
                key: const ValueKey('reminder-text'),
                controller: _text,
                hint: 'What should I remind you about?',
                enabled: canEdit,
              ),
              Row(
                spacing: 8,
                children: [
                  _DueChip(
                    key: const ValueKey('reminder-due'),
                    label: '$_dateLabel $_timeLabel',
                    onTap: canEdit ? _editDue : null,
                  ),
                  Expanded(
                    child: _field(
                      context,
                      key: const ValueKey('reminder-repeat'),
                      controller: _repeat,
                      hint: 'Repeat (optional)',
                      enabled: canEdit,
                    ),
                  ),
                ],
              ),
              Row(
                children: [
                  Expanded(
                    child: status == null
                        ? const SizedBox.shrink()
                        : Text(
                            status.text,
                            key: const ValueKey('reminder-status'),
                            style: TextStyle(
                              fontFamily: 'SAOUI',
                              fontSize: 11,
                              color: status.error ? sao.danger : sao.muted,
                            ),
                          ),
                  ),
                  if (editing != null) ...[
                    _GlyphRing(
                      key: const ValueKey('reminder-edit-cancel'),
                      glyph: _Glyph.cross,
                      size: 30,
                      onTap: _busy ? null : () => widget.onDone?.call(),
                    ),
                    const SizedBox(width: 8),
                  ],
                  _GlyphRing(
                    key: ValueKey(
                      editing == null ? 'reminder-create' : 'reminder-save',
                    ),
                    glyph: editing == null ? _Glyph.plus : _Glyph.check,
                    size: 30,
                    onTap: canEdit ? _save : null,
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// A bordered tappable value, used for the combined due date and time.
class _DueChip extends StatelessWidget {
  const _DueChip({super.key, required this.label, this.onTap});

  final String label;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final sao = context.sao;
    return GestureDetector(
      onTap: withClick(onTap),
      behavior: HitTestBehavior.opaque,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
        decoration: BoxDecoration(border: Border.all(color: sao.hairline)),
        child: Text(
          label,
          style: TextStyle(
            fontFamily: 'SAOUI',
            fontSize: 12,
            color: onTap == null ? sao.muted : sao.text,
          ),
        ),
      ),
    );
  }
}

/// Shows [builder]'s window over the SAO barrier and returns its result.
///
/// The builder receives the dialog's context so its actions pop the dialog,
/// not the screen underneath; the content is Material-transparent, exactly
/// like [showSaoWindow].
Future<T?> _showSaoDialog<T>(
  BuildContext context, {
  required Widget Function(BuildContext dialogContext) builder,
}) {
  final sao = context.sao;
  return showGeneralDialog<T>(
    context: context,
    barrierDismissible: true,
    barrierLabel: 'Dismiss',
    barrierColor: sao.canvas.withValues(alpha: .7),
    transitionDuration: const Duration(milliseconds: 160),
    pageBuilder: (dialogContext, animation, secondaryAnimation) => SafeArea(
      child: Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 480),
            child: Material(
              type: MaterialType.transparency,
              child: builder(dialogContext),
            ),
          ),
        ),
      ),
    ),
    transitionBuilder: (context, animation, secondaryAnimation, child) {
      final curved = CurvedAnimation(parent: animation, curve: Curves.easeOut);
      return FadeTransition(opacity: curved, child: child);
    },
  );
}

/// The SAO due editor: `YYYY-MM-DD` and `HH:MM` fields inside a [SaoWindow].
///
/// Confirming validates both fields; invalid input shows an inline danger
/// message and leaves the window open. No Material pickers or icons.
class _DueEditor extends StatefulWidget {
  const _DueEditor({required this.initial});

  final DateTime initial;

  @override
  State<_DueEditor> createState() => _DueEditorState();
}

class _DueEditorState extends State<_DueEditor> {
  late final _date = TextEditingController(text: _formatDate(widget.initial));
  late final _time = TextEditingController(text: _formatTime(widget.initial));
  String? _error;

  @override
  void dispose() {
    _date.dispose();
    _time.dispose();
    super.dispose();
  }

  void _confirm() {
    final due = _parseDue(_date.text.trim(), _time.text.trim());
    if (due == null) {
      setState(
        () => _error = 'Enter a valid date (YYYY-MM-DD) and time (HH:MM).',
      );
      return;
    }
    Navigator.of(context).pop(due);
  }

  @override
  Widget build(BuildContext context) {
    final sao = context.sao;
    return SaoWindow(
      title: 'Due',
      confirmTooltip: 'Set the due time',
      cancelTooltip: 'Keep the current due time',
      onConfirm: _confirm,
      onCancel: () => Navigator.of(context).pop(),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 10,
        children: [
          Row(
            spacing: 8,
            children: [
              Expanded(
                child: _field(
                  context,
                  key: const ValueKey('reminder-due-date-field'),
                  controller: _date,
                  hint: 'YYYY-MM-DD',
                ),
              ),
              SizedBox(
                width: 90,
                child: _field(
                  context,
                  key: const ValueKey('reminder-due-time-field'),
                  controller: _time,
                  hint: 'HH:MM',
                ),
              ),
            ],
          ),
          if (_error != null)
            Text(
              _error!,
              key: const ValueKey('reminder-due-error'),
              style: TextStyle(
                fontFamily: 'SAOUI',
                fontSize: 11,
                color: sao.danger,
              ),
            ),
        ],
      ),
    );
  }
}

/// A themed [TextField] shared by the create form and the due editor.
Widget _field(
  BuildContext context, {
  required Key key,
  required TextEditingController controller,
  required String hint,
  bool enabled = true,
}) {
  final sao = context.sao;
  return TextField(
    key: key,
    controller: controller,
    enabled: enabled,
    style: TextStyle(fontFamily: 'SAOUI', fontSize: 13, color: sao.text),
    decoration: InputDecoration(hintText: hint),
  );
}

/// [at] moved to the next quarter hour, strictly after it.
DateTime _nextQuarterHour(DateTime at) => DateTime(
  at.year,
  at.month,
  at.day,
  at.hour,
).add(Duration(minutes: ((at.minute ~/ 15) + 1) * 15));

String _formatDate(DateTime at) =>
    '${at.year.toString().padLeft(4, '0')}-'
    '${at.month.toString().padLeft(2, '0')}-'
    '${at.day.toString().padLeft(2, '0')}';

String _formatTime(DateTime at) =>
    '${at.hour.toString().padLeft(2, '0')}:'
    '${at.minute.toString().padLeft(2, '0')}';

final _dateInput = RegExp(r'^\d{4}-\d{2}-\d{2}$');
final _timeInput = RegExp(r'^\d{2}:\d{2}$');

/// The due instant typed as `YYYY-MM-DD` + `HH:MM`, or null when invalid.
///
/// The regexes pin the shape; the round trip through [DateTime] rejects
/// impossible days like 2026-02-30 that the parser would roll over.
DateTime? _parseDue(String date, String time) {
  if (!_dateInput.hasMatch(date) || !_timeInput.hasMatch(time)) return null;
  final day = DateTime.tryParse(date);
  if (day == null) return null;
  final hour = int.parse(time.substring(0, 2));
  final minute = int.parse(time.substring(3));
  if (hour > 23 || minute > 59) return null;
  final due = DateTime(day.year, day.month, day.day, hour, minute);
  if (_formatDate(due) != date) return null;
  return due;
}

/// `as of HH:MM`: the age of cached data, never shown for live results.
String _asOf(DateTime fetchedAt) {
  final at = fetchedAt.toLocal();
  final h = at.hour.toString().padLeft(2, '0');
  final m = at.minute.toString().padLeft(2, '0');
  return 'as of $h:$m';
}

/// `MM-DD HH:MM` of a daemon timestamp, or the raw string when unparseable.
String _dueLabel(String raw) {
  final at = DateTime.tryParse(raw);
  if (at == null) return raw;
  final month = at.month.toString().padLeft(2, '0');
  final day = at.day.toString().padLeft(2, '0');
  final h = at.hour.toString().padLeft(2, '0');
  final m = at.minute.toString().padLeft(2, '0');
  return '$month-$day $h:$m';
}

TextStyle _metaStyle(Color color) =>
    TextStyle(fontFamily: 'SAOUI', fontSize: 9, letterSpacing: 1, color: color);

/// A hairline ring around a small painted glyph.
class _GlyphRing extends StatelessWidget {
  const _GlyphRing({
    super.key,
    required this.glyph,
    this.onTap,
    this.size = 28,
  });

  final _Glyph glyph;
  final VoidCallback? onTap;
  final double size;

  @override
  Widget build(BuildContext context) {
    final sao = context.sao;
    return GestureDetector(
      onTap: withClick(onTap),
      behavior: HitTestBehavior.opaque,
      child: Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          border: Border.all(color: sao.hairline),
        ),
        child: Transform.scale(
          scale: 1.6,
          child: CustomPaint(
            painter: _GlyphPainter(
              glyph: glyph,
              color: onTap == null ? sao.muted : sao.text,
            ),
          ),
        ),
      ),
    );
  }
}

enum _Glyph { plus, cross, refresh, edit, check }

class _GlyphPainter extends CustomPainter {
  const _GlyphPainter({required this.glyph, required this.color});

  final _Glyph glyph;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final center = size.center(Offset.zero);
    final stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.3
      ..strokeCap = StrokeCap.round;

    switch (glyph) {
      case _Glyph.plus:
        final arm = size.shortestSide * 0.18;
        canvas.drawLine(
          center - Offset(arm, 0),
          center + Offset(arm, 0),
          stroke,
        );
        canvas.drawLine(
          center - Offset(0, arm),
          center + Offset(0, arm),
          stroke,
        );
      case _Glyph.cross:
        final arm = size.shortestSide * 0.16;
        canvas.drawLine(
          center + Offset(-arm, -arm),
          center + Offset(arm, arm),
          stroke,
        );
        canvas.drawLine(
          center + Offset(arm, -arm),
          center + Offset(-arm, arm),
          stroke,
        );
      case _Glyph.edit:
        final arm = size.shortestSide * 0.18;
        canvas.drawLine(
          center + Offset(-arm, arm),
          center + Offset(arm, -arm),
          stroke,
        );
        // The nib: a short cross-stroke at the pencil's low end.
        canvas.drawLine(
          center + Offset(-arm, arm),
          center + Offset(-arm * 0.3, arm * 0.3),
          stroke,
        );
      case _Glyph.check:
        final arm = size.shortestSide * 0.18;
        canvas.drawPath(
          Path()
            ..moveTo(center.dx - arm, center.dy)
            ..lineTo(center.dx - arm * 0.2, center.dy + arm * 0.7)
            ..lineTo(center.dx + arm, center.dy - arm * 0.7),
          stroke,
        );
      case _Glyph.refresh:
        final radius = size.shortestSide * 0.2;
        final rect = Rect.fromCircle(center: center, radius: radius);
        const start = -math.pi / 2;
        const sweep = math.pi * 1.5;
        canvas.drawArc(rect, start, sweep, false, stroke);
        final tip = center + Offset(math.cos(start), math.sin(start)) * radius;
        final head = radius * 0.55;
        canvas.drawPath(
          Path()
            ..moveTo(tip.dx + head, tip.dy)
            ..lineTo(tip.dx - head * 0.2, tip.dy - head)
            ..lineTo(tip.dx - head * 0.2, tip.dy + head)
            ..close(),
          Paint()..color = color,
        );
    }
  }

  @override
  bool shouldRepaint(_GlyphPainter oldDelegate) =>
      oldDelegate.glyph != glyph || oldDelegate.color != color;
}

/// The small warning triangle that marks an overdue pending reminder.
class _WarningGlyph extends StatelessWidget {
  const _WarningGlyph({super.key});

  @override
  Widget build(BuildContext context) => SizedBox(
    width: 14,
    height: 14,
    child: CustomPaint(painter: _WarningPainter(color: context.sao.danger)),
  );
}

class _WarningPainter extends CustomPainter {
  const _WarningPainter({required this.color});

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    final stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.1
      ..strokeJoin = StrokeJoin.round
      ..strokeCap = StrokeCap.round;

    canvas.drawPath(
      Path()
        ..moveTo(w / 2, h * 0.1)
        ..lineTo(w * 0.95, h * 0.9)
        ..lineTo(w * 0.05, h * 0.9)
        ..close(),
      stroke,
    );
    canvas.drawLine(Offset(w / 2, h * 0.36), Offset(w / 2, h * 0.6), stroke);
    canvas.drawCircle(Offset(w / 2, h * 0.74), 0.8, Paint()..color = color);
  }

  @override
  bool shouldRepaint(_WarningPainter oldDelegate) => oldDelegate.color != color;
}

/// Bordered `as of HH:MM` label of cached data.
class _CachedBanner extends StatelessWidget {
  const _CachedBanner({super.key, required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    final sao = context.sao;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(border: Border.all(color: sao.hairline)),
      child: Text(text, style: _metaStyle(sao.muted)),
    );
  }
}

class _Loading extends StatelessWidget {
  const _Loading();

  @override
  Widget build(BuildContext context) => Center(
    child: Text(
      'LOADING',
      style: TextStyle(
        fontFamily: 'SAOUI',
        fontSize: 11,
        letterSpacing: 2,
        color: context.sao.muted,
      ),
    ),
  );
}

class _Empty extends StatelessWidget {
  const _Empty(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Center(
    child: Text(
      text,
      style: TextStyle(
        fontFamily: 'SAOUI',
        fontSize: 11,
        letterSpacing: 2,
        color: context.sao.muted,
      ),
    ),
  );
}

class _Failure extends StatelessWidget {
  const _Failure({required this.onRetry});

  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final sao = context.sao;
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        spacing: 10,
        children: [
          Text(
            'REMINDERS UNAVAILABLE',
            style: TextStyle(
              fontFamily: 'SAOUI',
              fontSize: 11,
              letterSpacing: 2,
              color: sao.danger,
            ),
          ),
          _GlyphRing(glyph: _Glyph.refresh, onTap: onRetry),
        ],
      ),
    );
  }
}
