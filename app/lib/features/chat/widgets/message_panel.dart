import 'package:flutter/material.dart';

import 'package:perla/features/chat/chat_message.dart';
import 'package:perla/ui/theme/sao_theme.dart';
import 'package:perla/ui/widgets/panel.dart';

import 'outbox_chip.dart';

/// The `T1` / `T2` tier marker shared by the transcript header and every
/// message panel.
class TierBadge extends StatelessWidget {
  const TierBadge({super.key, required this.tier});

  final int tier;

  @override
  Widget build(BuildContext context) {
    final sao = context.sao;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
      decoration: BoxDecoration(border: Border.all(color: sao.selection)),
      child: Text(
        'T$tier',
        style: TextStyle(
          fontFamily: 'SAOUI',
          fontSize: 9,
          letterSpacing: 1,
          color: sao.selection,
        ),
      ),
    );
  }
}

/// One message of the transcript as a SAO panel.
///
/// User rows carry the amber selection bar on their left edge and assistant
/// rows are plain hairline panels. Media attached to a message is summarised
/// as a chip (the app never loads remote images itself in v1), and the
/// message's queue status is the [OutboxChip] at the bottom.
class MessagePanel extends StatelessWidget {
  const MessagePanel(this.message, {super.key, this.onRetry, this.onDismiss});

  final ChatMessage message;
  final ValueChanged<String>? onRetry;
  final ValueChanged<String>? onDismiss;

  @override
  Widget build(BuildContext context) {
    final sao = context.sao;
    final user = message.role == MessageRole.user;
    final panel = SaoPanel(
      padding: const EdgeInsets.all(10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(
                user ? 'YOU' : 'PERLA',
                style: TextStyle(
                  fontFamily: 'SAOUI',
                  fontSize: 10,
                  letterSpacing: 1,
                  color: user ? sao.selection : sao.muted,
                ),
              ),
              const SizedBox(width: 8),
              TierBadge(
                key: ValueKey('message-tier-${message.id}'),
                tier: message.tier,
              ),
              const Spacer(),
              Text(
                _hhmm(message.at),
                style: TextStyle(
                  fontFamily: 'SAOUI',
                  fontSize: 10,
                  color: sao.muted,
                ),
              ),
            ],
          ),
          if (message.text.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(
              message.text,
              style: TextStyle(
                fontFamily: 'SAOUI',
                fontSize: 13,
                height: 1.35,
                color: sao.text,
              ),
            ),
          ],
          if (_media.isNotEmpty) ...[
            const SizedBox(height: 6),
            Wrap(
              spacing: 6,
              runSpacing: 4,
              children: [
                for (final label in _media)
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 1,
                    ),
                    decoration: BoxDecoration(
                      border: Border.all(color: sao.hairline),
                    ),
                    child: Text(
                      label,
                      style: TextStyle(
                        fontFamily: 'SAOUI',
                        fontSize: 9,
                        letterSpacing: 1,
                        color: sao.muted,
                      ),
                    ),
                  ),
              ],
            ),
          ],
          const SizedBox(height: 6),
          OutboxChip(
            key: ValueKey('outbox-${message.id}'),
            status: message.status,
            onRetry: onRetry == null ? null : () => onRetry!(message.id),
            onDismiss: onDismiss == null ? null : () => onDismiss!(message.id),
          ),
        ],
      ),
    );

    if (!user) return panel;
    return Container(
      decoration: BoxDecoration(
        border: Border(left: BorderSide(color: sao.selection, width: 3)),
      ),
      child: panel,
    );
  }

  /// Short labels of everything attached to this message.
  List<String> get _media => [
    if (message.imageUrl != null) 'IMAGE',
    if (message.audioUrl != null) 'AUDIO',
    if (message.voiceUrl != null) 'VOICE',
    if (message.file != null) message.file!.filename.toUpperCase(),
  ];

  String _hhmm(DateTime at) {
    final local = at.toLocal();
    final h = local.hour.toString().padLeft(2, '0');
    final m = local.minute.toString().padLeft(2, '0');
    return '$h:$m';
  }
}
