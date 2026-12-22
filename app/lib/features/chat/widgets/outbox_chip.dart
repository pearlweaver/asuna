import 'package:flutter/material.dart';

import 'package:perla/features/chat/chat_message.dart';
import 'package:perla/core/audio/sfx.dart';
import 'package:perla/ui/theme/sao_theme.dart';

/// The status chip of one message bubble.
///
/// Sent messages show nothing; pending and interrupted ones a muted label;
/// failed ones a danger chip with the retry and dismiss affordances. The
/// affordances only ever appear on a failed message: retrying a sent message
/// would re-send it, so the chip is the only safe place for them.
class OutboxChip extends StatelessWidget {
  const OutboxChip({
    super.key,
    required this.status,
    this.onRetry,
    this.onDismiss,
  });

  final MessageStatus status;
  final VoidCallback? onRetry;
  final VoidCallback? onDismiss;

  @override
  Widget build(BuildContext context) {
    final sao = context.sao;
    final (label, color) = switch (status) {
      MessageStatus.sent => ('', sao.muted),
      MessageStatus.pending => ('QUEUED', sao.muted),
      MessageStatus.sending => ('SENDING', sao.muted),
      MessageStatus.awaitingPrompt => ('WAITING', sao.muted),
      MessageStatus.interrupted => ('STOPPED', sao.muted),
      MessageStatus.failed => ('FAILED', sao.danger),
    };
    if (label.isEmpty) return const SizedBox.shrink();

    return Row(
      mainAxisSize: MainAxisSize.min,
      spacing: 6,
      children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
          decoration: BoxDecoration(
            border: Border.all(color: color.withValues(alpha: .6)),
          ),
          child: Text(
            label,
            style: TextStyle(
              fontFamily: 'SAOUI',
              fontSize: 9,
              letterSpacing: 1,
              color: color,
            ),
          ),
        ),
        if (status == MessageStatus.failed && onRetry != null)
          _ChipAction(
            key: const ValueKey('outbox-retry'),
            label: 'RETRY',
            color: sao.selectionText,
            onTap: onRetry!,
          ),
        if (status == MessageStatus.failed && onDismiss != null)
          _ChipAction(
            key: const ValueKey('outbox-dismiss'),
            label: 'DISMISS',
            color: sao.muted,
            onTap: onDismiss!,
          ),
      ],
    );
  }
}

/// A small hairline text action next to the status label.
class _ChipAction extends StatelessWidget {
  const _ChipAction({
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
        // Generous vertical padding: a 9 px label alone is a tiny tap target.
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 10),
        decoration: BoxDecoration(
          border: Border.all(color: color.withValues(alpha: .5)),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontFamily: 'SAOUI',
            fontSize: 9,
            letterSpacing: 1,
            color: color,
          ),
        ),
      ),
    );
  }
}
