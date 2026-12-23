import 'package:flutter/material.dart';

import 'package:asuna/core/audio/sfx.dart';
import 'package:asuna/data/models/turn_outcome.dart';
import 'package:asuna/data/queue/send_queue.dart';
import 'package:asuna/ui/theme/sao_theme.dart';
import 'package:asuna/ui/widgets/sao_window.dart';
import 'package:asuna/ui/widgets/section_label.dart';
import 'package:asuna/ui/widgets/selection_bar.dart';

/// The window for whichever interactive prompt the daemon raised: a
/// question form, a permission request or a confirmation.
///
/// The shell mounts it globally (a prompt is never chat-only); this widget
/// only renders [prompt] and forwards the three kinds of answer.
class PromptWindow extends StatelessWidget {
  const PromptWindow({
    super.key,
    required this.prompt,
    required this.onAnswerQuestion,
    required this.onAnswerPermission,
    required this.onConfirm,
  });

  final PromptState prompt;

  /// The per-question answer lists, exactly as the daemon expects them.
  final ValueChanged<List<List<String>>> onAnswerQuestion;

  /// `once`, `always` or `reject`.
  final ValueChanged<String> onAnswerPermission;

  /// True confirms, false rejects.
  final ValueChanged<bool> onConfirm;

  @override
  Widget build(BuildContext context) {
    return switch (prompt) {
      QuestionPrompt prompt => SaoWindow(
        title: 'QUESTION',
        child: QuestionPromptBody(
          // A fresh form per prompt: selections never leak across prompts.
          key: ValueKey('question-${prompt.itemId}-${prompt.requestId}'),
          questions: prompt.questions,
          onAnswer: onAnswerQuestion,
        ),
      ),
      PermissionPrompt prompt => SaoWindow(
        title: 'PERMISSION',
        child: PermissionPromptBody(
          permission: prompt.permission,
          patterns: prompt.patterns,
          command: prompt.command,
          directories: prompt.directories,
          onAnswer: onAnswerPermission,
        ),
      ),
      ConfirmPrompt prompt => SaoWindow(
        title: 'CONFIRM',
        confirmTooltip: 'Confirm',
        cancelTooltip: 'Reject',
        onConfirm: () => onConfirm(true),
        onCancel: () => onConfirm(false),
        child: ConfirmPromptBody(text: prompt.text, action: prompt.action),
      ),
    };
  }
}

// --- questions -------------------------------------------------------------

/// One section per [QuestionField]: option rows, an optional free-text field,
/// and a submit action that sends every answer at once.
///
/// A lone single-choice field answers as soon as an option is tapped (there is
/// nothing left to collect); anything else - several fields, a multi-select
/// field - waits for SUBMIT. Shared by the global prompt window and the call
/// screen.
class QuestionPromptBody extends StatefulWidget {
  const QuestionPromptBody({
    super.key,
    required this.questions,
    required this.onAnswer,
  });

  final List<QuestionField> questions;
  final ValueChanged<List<List<String>>> onAnswer;

  @override
  State<QuestionPromptBody> createState() => _QuestionPromptBodyState();
}

class _QuestionPromptBodyState extends State<QuestionPromptBody> {
  late final List<Set<String>> _chosen = [
    for (final _ in widget.questions) <String>{},
  ];
  late final List<TextEditingController> _custom = [
    for (final _ in widget.questions) TextEditingController(),
  ];

  @override
  void dispose() {
    for (final controller in _custom) {
      controller.dispose();
    }
    super.dispose();
  }

  List<List<String>> get _answers => [
    for (var i = 0; i < widget.questions.length; i++)
      [
        ..._chosen[i],
        if (_custom[i].text.trim().isNotEmpty) _custom[i].text.trim(),
      ],
  ];

  void _select(int index, QuestionField field, String label) {
    setState(() {
      if (field.multiple) {
        _chosen[index].contains(label)
            ? _chosen[index].remove(label)
            : _chosen[index].add(label);
      } else {
        _chosen[index] = {label};
      }
    });
    // A lone single-choice field with no free-text option can be answered by
    // the tap itself; anything else still needs the SUBMIT action.
    if (_autoSubmits) {
      widget.onAnswer(_answers);
    }
  }

  /// True when the only question is single-choice and has no custom input,
  /// so tapping an option is a complete answer.
  bool get _autoSubmits {
    if (widget.questions.length != 1) return false;
    final only = widget.questions.single;
    return !only.multiple && !only.custom;
  }

  bool get _hasAnswer => _answers.any((a) => a.isNotEmpty);

  @override
  Widget build(BuildContext context) {
    final sao = context.sao;
    return SingleChildScrollView(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (var i = 0; i < widget.questions.length; i++)
            _section(i, widget.questions[i]),
          const SizedBox(height: 12),
          if (!_autoSubmits)
            _PromptAction(
              key: const ValueKey('question-submit'),
              label: 'SUBMIT',
              color: _hasAnswer ? sao.selectionText : sao.muted,
              onTap: () {
                if (!_hasAnswer) return;
                widget.onAnswer(_answers);
              },
            ),
        ],
      ),
    );
  }

  Widget _section(int index, QuestionField field) {
    final sao = context.sao;
    return Padding(
      padding: const EdgeInsets.only(bottom: 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 6,
        children: [
          Text(
            field.question,
            style: TextStyle(
              fontFamily: 'SAOUI',
              fontSize: 14,
              color: sao.text,
            ),
          ),
          if (field.description.isNotEmpty)
            Text(
              field.description,
              style: TextStyle(
                fontFamily: 'SAOUI',
                fontSize: 11,
                color: sao.muted,
              ),
            ),
          for (var o = 0; o < field.options.length; o++) ...[
            // The description belongs to the option's tap target, not beside
            // it: one gesture area per option.
            GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => _select(index, field, field.options[o].label),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  SaoSelectionRow(
                    key: ValueKey('question-$index-option-$o'),
                    label: field.options[o].label,
                    selected: _chosen[index].contains(field.options[o].label),
                    onTap: () => _select(index, field, field.options[o].label),
                  ),
                  if (field.options[o].description.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(left: 10, bottom: 2),
                      child: Text(
                        field.options[o].description,
                        style: TextStyle(
                          fontFamily: 'SAOUI',
                          fontSize: 10,
                          color: sao.muted,
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ],
          if (field.custom)
            TextField(
              key: ValueKey('question-$index-custom'),
              controller: _custom[index],
              style: TextStyle(
                fontFamily: 'SAOUI',
                fontSize: 13,
                color: sao.text,
              ),
              decoration: const InputDecoration(hintText: 'Type your answer'),
            ),
        ],
      ),
    );
  }
}

// --- permission ------------------------------------------------------------

/// The permission request's details plus its three circular answers.
class PermissionPromptBody extends StatelessWidget {
  const PermissionPromptBody({
    super.key,
    required this.permission,
    required this.patterns,
    this.command,
    this.directories = const [],
    required this.onAnswer,
  });

  final String permission;
  final List<String> patterns;
  final String? command;
  final List<String> directories;
  final ValueChanged<String> onAnswer;

  @override
  Widget build(BuildContext context) {
    final sao = context.sao;
    return SingleChildScrollView(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 8,
        children: [
          _Detail(label: 'Permission', value: permission),
          if (patterns.isNotEmpty)
            _Detail(label: 'Patterns', value: patterns.join(', ')),
          if (command != null) _Detail(label: 'Command', value: command!),
          if (directories.isNotEmpty)
            _Detail(label: 'Directories', value: directories.join('\n')),
          const SizedBox(height: 8),
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            spacing: 28,
            children: [
              _CircleAction(
                key: const ValueKey('permission-once'),
                label: 'ONCE',
                color: sao.link,
                glyph: _CircleGlyph.dot,
                onTap: () => onAnswer('once'),
              ),
              _CircleAction(
                key: const ValueKey('permission-always'),
                label: 'ALWAYS',
                color: sao.selectionText,
                glyph: _CircleGlyph.double,
                onTap: () => onAnswer('always'),
              ),
              _CircleAction(
                key: const ValueKey('permission-reject'),
                label: 'REJECT',
                color: sao.danger,
                glyph: _CircleGlyph.cross,
                onTap: () => onAnswer('reject'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// One `LABEL  value` line of a prompt's details.
class _Detail extends StatelessWidget {
  const _Detail({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(width: 92, child: SaoSectionLabel(label)),
        Expanded(
          child: Text(
            value,
            style: TextStyle(
              fontFamily: 'SAOUI',
              fontSize: 12,
              height: 1.3,
              color: context.sao.text,
            ),
          ),
        ),
      ],
    );
  }
}

// --- confirm ---------------------------------------------------------------

/// The confirmation's text and the action it would run.
class ConfirmPromptBody extends StatelessWidget {
  const ConfirmPromptBody({super.key, required this.text, this.action});

  final String text;
  final String? action;

  @override
  Widget build(BuildContext context) {
    final sao = context.sao;
    return SingleChildScrollView(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 8,
        children: [
          Text(
            text,
            style: TextStyle(
              fontFamily: 'SAOUI',
              fontSize: 13,
              height: 1.35,
              color: sao.text,
            ),
          ),
          if (action != null) _Detail(label: 'Action', value: action!),
        ],
      ),
    );
  }
}

// --- shared bits -----------------------------------------------------------

/// A rectangular hairline action, the same look as the gate's unlock button.
class _PromptAction extends StatelessWidget {
  const _PromptAction({
    super.key,
    required this.label,
    required this.color,
    required this.onTap,
  });

  final String label;
  final Color color;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: withClick(onTap),
      behavior: HitTestBehavior.opaque,
      child: Container(
        height: 36,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: color.withValues(alpha: .10),
          border: Border.all(color: color),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontFamily: 'SAOUI',
            fontSize: 12,
            letterSpacing: 3,
            color: color,
          ),
        ),
      ),
    );
  }
}

enum _CircleGlyph { dot, double, cross }

/// A circular ring action with a caption underneath.
class _CircleAction extends StatelessWidget {
  const _CircleAction({
    super.key,
    required this.label,
    required this.color,
    required this.glyph,
    required this.onTap,
  });

  final String label;
  final Color color;
  final _CircleGlyph glyph;
  final VoidCallback onTap;

  static const _size = 42.0;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        spacing: 4,
        children: [
          Container(
            width: _size,
            height: _size,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              border: Border.all(color: color),
            ),
            child: CustomPaint(
              painter: _CircleGlyphPainter(color: color, glyph: glyph),
            ),
          ),
          Text(
            label,
            style: TextStyle(
              fontFamily: 'SAOUI',
              fontSize: 9,
              letterSpacing: 1,
              color: color,
            ),
          ),
        ],
      ),
    );
  }
}

class _CircleGlyphPainter extends CustomPainter {
  const _CircleGlyphPainter({required this.color, required this.glyph});

  final Color color;
  final _CircleGlyph glyph;

  @override
  void paint(Canvas canvas, Size size) {
    final center = size.center(Offset.zero);
    final radius = size.shortestSide * .26;
    final stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.4
      ..strokeCap = StrokeCap.round;

    switch (glyph) {
      case _CircleGlyph.dot:
        canvas.drawCircle(center, radius, stroke);
        canvas.drawCircle(center, radius * .4, Paint()..color = color);
      case _CircleGlyph.double:
        canvas.drawCircle(center, radius, stroke);
        canvas.drawCircle(center, radius * .55, stroke);
      case _CircleGlyph.cross:
        canvas.drawLine(
          center + Offset(-radius, -radius),
          center + Offset(radius, radius),
          stroke,
        );
        canvas.drawLine(
          center + Offset(radius, -radius),
          center + Offset(-radius, radius),
          stroke,
        );
    }
  }

  @override
  bool shouldRepaint(_CircleGlyphPainter oldDelegate) =>
      oldDelegate.color != color || oldDelegate.glyph != glyph;
}
