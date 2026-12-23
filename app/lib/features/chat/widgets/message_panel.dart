import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:asuna/core/providers.dart';
import 'package:asuna/data/models/turn_outcome.dart';
import 'package:asuna/features/chat/chat_message.dart';
import 'package:asuna/core/audio/sfx.dart';
import 'package:asuna/ui/theme/sao_theme.dart';
import 'package:asuna/ui/widgets/panel.dart';
import 'package:asuna/ui/widgets/sao_window.dart';
import 'package:asuna/ui/widgets/selection_bar.dart';

import 'outbox_chip.dart';

/// One message of the transcript as a SAO panel.
///
/// User rows carry the amber selection bar on their left edge and assistant
/// rows are plain hairline panels, with their text rendered as markdown.
/// Attached media is a tappable row (image viewer / file viewer), the audio is
/// reached from the long-press menu instead of a tag, and the queue status is
/// the [OutboxChip] at the bottom.
class MessagePanel extends StatelessWidget {
  const MessagePanel(
    this.message, {
    super.key,
    this.onRetry,
    this.onDismiss,
    this.onOpenImage,
    this.onOpenFile,
    this.onPlayAudio,
  });

  final ChatMessage message;
  final ValueChanged<String>? onRetry;
  final ValueChanged<String>? onDismiss;

  /// Opens the authenticated image at this URL.
  final ValueChanged<String>? onOpenImage;

  /// Opens this sent file's contents.
  final ValueChanged<SentFile>? onOpenFile;

  /// Plays this voice URL (the user's own recording).
  final ValueChanged<String>? onPlayAudio;

  @override
  Widget build(BuildContext context) {
    final call = message.call;
    if (call != null) {
      return _CallEntryPanel(
        key: ValueKey('call-entry-${call.callId}'),
        entry: call,
      );
    }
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
                user ? 'YOU' : 'ASUNA',
                style: TextStyle(
                  fontFamily: 'SAOUI',
                  fontSize: 10,
                  letterSpacing: 1,
                  color: user ? sao.selectionText : sao.muted,
                ),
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
            if (user)
              Text(
                message.text,
                style: TextStyle(
                  fontFamily: 'SAOUI',
                  fontSize: 13,
                  height: 1.35,
                  color: sao.text,
                ),
              )
            else
              MarkdownBody(
                key: ValueKey('message-markdown-${message.id}'),
                data: message.text,
                styleSheet: _markdownStyle(sao),
                imageBuilder: (uri, title, alt) =>
                    _MarkdownImage(uri: uri, alt: alt),
              ),
          ],
          if (message.imageUrl != null)
            _MediaRow(
              key: ValueKey('message-image-${message.id}'),
              label: 'IMAGE',
              onTap: onOpenImage == null
                  ? null
                  : () => onOpenImage!(message.imageUrl!),
            ),
          if (message.file != null)
            _MediaRow(
              key: ValueKey('message-file-${message.id}'),
              label: message.file!.filename.toUpperCase(),
              onTap: onOpenFile == null
                  ? null
                  : () => onOpenFile!(message.file!),
            ),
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

    return GestureDetector(
      key: ValueKey('message-${message.id}'),
      onLongPress: () => _openContextMenu(context),
      child: user
          ? Container(
              decoration: BoxDecoration(
                border: Border(
                  left: BorderSide(color: sao.selection, width: 3),
                ),
              ),
              child: panel,
            )
          : panel,
    );
  }

  /// Long-press menu: copy the text, and replay the user's own recording of
  /// the turn when there is one. Authentic reply clips have no replay button -
  /// they play once when the reply arrives.
  Future<void> _openContextMenu(BuildContext context) async {
    final voice = message.voiceUrl;
    await showSaoWindow<void>(
      context,
      title: 'Message',
      onCancel: () => Navigator.of(context).pop(),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SaoSelectionRow(
            key: const ValueKey('message-copy'),
            label: 'Copy text',
            onTap: () {
              Clipboard.setData(ClipboardData(text: message.text));
              Navigator.of(context).pop();
            },
          ),
          if (voice != null)
            SaoSelectionRow(
              key: const ValueKey('message-play-voice'),
              label: 'Play voice',
              onTap: () {
                Navigator.of(context).pop();
                onPlayAudio?.call(voice);
              },
            ),
        ],
      ),
    );
  }

  MarkdownStyleSheet _markdownStyle(SaoColors sao) => MarkdownStyleSheet(
    p: TextStyle(
      fontFamily: 'SAOUI',
      fontSize: 13,
      height: 1.35,
      color: sao.text,
    ),
    h1: TextStyle(fontFamily: 'SAOUIWelcome', fontSize: 18, color: sao.text),
    h2: TextStyle(fontFamily: 'SAOUIWelcome', fontSize: 16, color: sao.text),
    h3: TextStyle(fontFamily: 'SAOUI', fontSize: 14, color: sao.text),
    a: TextStyle(color: sao.link, decoration: TextDecoration.underline),
    code: TextStyle(fontFamily: 'monospace', fontSize: 12, color: sao.link),
    codeblockDecoration: BoxDecoration(
      color: sao.panel,
      border: Border.all(color: sao.hairline),
    ),
    blockquoteDecoration: BoxDecoration(
      border: Border(left: BorderSide(color: sao.selection, width: 3)),
    ),
    listBullet: TextStyle(fontFamily: 'SAOUI', fontSize: 13, color: sao.text),
  );

  String _hhmm(DateTime at) {
    final local = at.toLocal();
    final h = local.hour.toString().padLeft(2, '0');
    final m = local.minute.toString().padLeft(2, '0');
    return '$h:$m';
  }
}

/// One whole call as a single panel: the summary header, expandable to the
/// plain-text transcript.
///
/// Deliberately not a bubble per turn: no waveform, no play button, no outbox
/// chip - the call already played its audio; this is the record of it.
class _CallEntryPanel extends StatefulWidget {
  const _CallEntryPanel({super.key, required this.entry});

  final CallEntry entry;

  @override
  State<_CallEntryPanel> createState() => _CallEntryPanelState();
}

class _CallEntryPanelState extends State<_CallEntryPanel> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final sao = context.sao;
    final entry = widget.entry;
    return SaoPanel(
      padding: const EdgeInsets.all(10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          GestureDetector(
            key: const ValueKey('call-entry-summary'),
            behavior: HitTestBehavior.opaque,
            onTap: entry.lines.isEmpty
                ? null
                : () => setState(() => _expanded = !_expanded),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    entry.summary,
                    style: TextStyle(
                      fontFamily: 'SAOUI',
                      fontSize: 11,
                      letterSpacing: 1,
                      color: sao.text,
                    ),
                  ),
                ),
                if (entry.lines.isNotEmpty)
                  Text(
                    _expanded ? '−' : '+',
                    style: TextStyle(
                      fontFamily: 'SAOUI',
                      fontSize: 12,
                      color: sao.muted,
                    ),
                  ),
              ],
            ),
          ),
          if (_expanded && entry.lines.isNotEmpty) ...[
            const SizedBox(height: 8),
            Container(height: 1, color: sao.hairline),
            const SizedBox(height: 8),
            Column(
              key: const ValueKey('call-entry-transcript'),
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 4,
              children: [
                for (var i = 0; i < entry.lines.length; i++)
                  Text(
                    entry.lines[i].rendered,
                    key: ValueKey('call-entry-line-$i'),
                    style: TextStyle(
                      fontFamily: 'SAOUI',
                      fontSize: 12,
                      height: 1.35,
                      color: entry.lines[i].role == MessageRole.user
                          ? sao.muted
                          : sao.text,
                    ),
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

/// A tappable hairline chip for one attached media item.
class _MediaRow extends StatelessWidget {
  const _MediaRow({super.key, required this.label, this.onTap});

  final String label;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final sao = context.sao;
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: GestureDetector(
        onTap: withClick(onTap),
        behavior: HitTestBehavior.opaque,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
          decoration: BoxDecoration(
            border: Border.all(
              color: onTap == null ? sao.hairline : sao.hairlineStrong,
            ),
          ),
          child: Text(
            label,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontFamily: 'SAOUI',
              fontSize: 9,
              letterSpacing: 1,
              color: onTap == null ? sao.muted : sao.link,
            ),
          ),
        ),
      ),
    );
  }
}

/// An image embedded in a markdown reply.
///
/// Daemon-relative URLs are fetched with the bearer token and shown from
/// memory; external URLs are never fetched (the app talks to the daemon
/// only) and render as their alt text instead.
class _MarkdownImage extends ConsumerWidget {
  const _MarkdownImage({required this.uri, this.alt});

  final Uri uri;
  final String? alt;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final sao = context.sao;
    if (uri.hasScheme) {
      return Text(
        '[${alt ?? uri.toString()}]',
        style: TextStyle(fontFamily: 'SAOUI', fontSize: 11, color: sao.muted),
      );
    }
    return FutureBuilder<List<int>>(
      future: ref.read(apiClientProvider).getBytes(uri.toString()),
      builder: (context, snapshot) {
        final bytes = snapshot.data;
        if (bytes == null) {
          return Text(
            '[image]',
            style: TextStyle(
              fontFamily: 'SAOUI',
              fontSize: 11,
              color: sao.muted,
            ),
          );
        }
        return Image.memory(
          Uint8List.fromList(bytes),
          key: ValueKey('markdown-image-${uri.toString()}'),
          fit: BoxFit.contain,
          gaplessPlayback: true,
        );
      },
    );
  }
}
