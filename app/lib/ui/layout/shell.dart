import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:perla/core/api/api_exception.dart';
import 'package:perla/core/auth/auth_controller.dart';
import 'package:perla/core/providers.dart';
import 'package:perla/data/models/history.dart';
import 'package:perla/data/queue/send_queue.dart';
import 'package:perla/features/actions/actions_screen.dart';
import 'package:perla/features/chat/chat_controller.dart';
import 'package:perla/features/chat/chat_screen.dart';
import 'package:perla/features/chat/widgets/prompt_window.dart';
import 'package:perla/features/drive/drive_screen.dart';
import 'package:perla/features/history/history_screen.dart';
import 'package:perla/features/reminders/reminders_screen.dart';
import 'package:perla/features/settings/settings_screen.dart';
import 'package:perla/ui/theme/sao_theme.dart';
import 'package:perla/ui/widgets/sao_window.dart';
import 'package:perla/ui/widgets/section_label.dart';

import 'desktop_shell.dart';
import 'destinations.dart';
import 'mobile_shell.dart';
import 'shell_controller.dart';

/// The responsive SAO shell.
///
/// Wide layouts (≥ [wideBreakpoint]) get the desktop shell with the vertical
/// ring rail; narrow ones get the mobile shell with the bottom ring bar. Above
/// whichever shell is showing, the global [PromptWindow] appears for any
/// daemon prompt (a prompt is never chat-only), and the settings overlay
/// covers everything when the shell controller says it is open.
class Shell extends ConsumerWidget {
  const Shell({super.key});

  /// The width at which the shell switches from mobile to desktop.
  static const double wideBreakpoint = 900;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final chat = ref.watch(chatControllerProvider);
    final settingsOpen = ref.watch(shellControllerProvider).settingsOpen;

    return LayoutBuilder(
      builder: (context, constraints) {
        final desktop = constraints.maxWidth >= wideBreakpoint;
        // The prompt lives on the chat controller, which is a plain
        // ChangeNotifier (not a Riverpod notifier), so the shell listens to it
        // directly and rebuilds the overlays on every queue event.
        return ListenableBuilder(
          listenable: chat,
          builder: (context, _) {
            final prompt = chat.state.prompt;
            const body = _DestinationHost();
            return Stack(
              fit: StackFit.expand,
              children: [
                desktop
                    ? const DesktopShell(body: body)
                    : const MobileShell(body: body),
                if (settingsOpen) const _SettingsOverlay(),
                if (prompt != null) _PromptOverlay(prompt: prompt, chat: chat),
              ],
            );
          },
        );
      },
    );
  }
}

/// The one visible destination panel, hosted by both shells.
///
/// An [IndexedStack] keeps every screen's state alive while only the selected
/// one is onstage. The two cross-destination effects the actions screen needs
/// are wired here, where navigation and the chat view live: opening reminders
/// is a destination switch, and clearing the chat view remounts the chat
/// screen under a fresh key (the transcript itself belongs to the chat
/// controller, not to this shell).
class _DestinationHost extends ConsumerStatefulWidget {
  const _DestinationHost();

  @override
  ConsumerState<_DestinationHost> createState() => _DestinationHostState();
}

class _DestinationHostState extends ConsumerState<_DestinationHost> {
  /// Bumped to reset the chat screen's local view.
  int _chatEpoch = 0;

  /// Extensions the history file viewer renders as an image instead of text.
  static const _imageExtensions = {
    '.png',
    '.jpg',
    '.jpeg',
    '.gif',
    '.webp',
    '.bmp',
  };

  /// Fetches a file the daemon sent during a turn and shows it.
  ///
  /// Sent files are served from `/api/files/<id>/<filename>`; the drive
  /// browser only knows drive paths, so this goes through the shared API
  /// client's byte GET. A failure surfaces in a window, and a 401 also asks
  /// auth for the gate.
  Future<void> _openHistoryFile(FileRef file) async {
    final path =
        '/api/files/${file.id}/${Uri.encodeComponent(file.filename)}';
    try {
      final bytes = await ref.read(apiClientProvider).getBytes(path);
      if (!mounted) return;
      final isImage = _imageExtensions.any(
        (extension) => file.filename.toLowerCase().endsWith(extension),
      );
      await showSaoWindow<void>(
        context,
        title: file.filename,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 320),
          child: isImage
              ? Image.memory(
                  Uint8List.fromList(bytes),
                  fit: BoxFit.contain,
                  gaplessPlayback: true,
                )
              : SingleChildScrollView(
                  child: SelectableText(
                    utf8.decode(bytes, allowMalformed: true),
                    style: TextStyle(
                      fontFamily: 'SAOUI',
                      fontSize: 12,
                      height: 1.35,
                      color: context.sao.text,
                    ),
                  ),
                ),
        ),
      );
    } on ApiException catch (error) {
      if (error.isUnauthorized) {
        ref.read(authControllerProvider).handleUnauthorized();
      }
      if (!mounted) return;
      await showSaoWindow<void>(
        context,
        title: file.filename,
        child: Text(
          error.message,
          style: TextStyle(
            fontFamily: 'SAOUI',
            fontSize: 12,
            color: context.sao.danger,
          ),
        ),
      );
    }
  }

  /// Replays a voice clip the daemon stored for a history exchange.
  ///
  /// A replay is not TTS: it always plays the stored `/api/voice/<file>` URL
  /// through the player's clip path, never the daemon-speaker `speak` path.
  void _replayHistoryVoice(String voice) {
    unawaited(ref.read(ttsPlayerProvider).playClip('/api/voice/$voice'));
  }

  @override
  Widget build(BuildContext context) {
    final destination = ref.watch(shellControllerProvider).destination;

    return IndexedStack(
      index: destination.index,
      sizing: StackFit.expand,
      children: [
        KeyedSubtree(
          key: ValueKey('chat-view-$_chatEpoch'),
          child: const ChatScreen(),
        ),
        const DriveScreen(),
        HistoryScreen(
          onOpenFile: _openHistoryFile,
          onReplayVoice: _replayHistoryVoice,
        ),
        const RemindersScreen(),
        ActionsScreen(
          onOpenReminders: () => ref
              .read(shellControllerProvider.notifier)
              .select(Destination.reminders),
          onClearChat: () => setState(() => _chatEpoch++),
        ),
      ],
    );
  }
}

/// The blocking prompt window, mounted above every destination.
class _PromptOverlay extends StatelessWidget {
  const _PromptOverlay({required this.prompt, required this.chat});

  final PromptState prompt;
  final ChatController chat;

  @override
  Widget build(BuildContext context) {
    final sao = context.sao;
    // The prompt is blocking: an opaque gesture layer keeps taps from
    // reaching the shell underneath, and tapping outside never dismisses it.
    return GestureDetector(
      onTap: () {},
      behavior: HitTestBehavior.opaque,
      child: ColoredBox(
        color: sao.canvas.withValues(alpha: .7),
        child: SafeArea(
          child: Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 480),
                child: Material(
                  type: MaterialType.transparency,
                  child: SingleChildScrollView(
                    child: PromptWindow(
                      prompt: prompt,
                      onAnswerQuestion: (answers) =>
                          unawaited(chat.answerQuestion(answers)),
                      onAnswerPermission: (reply) =>
                          unawaited(chat.answerPermission(reply)),
                      onConfirm: (yes) => unawaited(chat.confirm(yes)),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// The settings destination as a full panel over the shell.
class _SettingsOverlay extends ConsumerWidget {
  const _SettingsOverlay();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final sao = context.sao;
    return ColoredBox(
      color: sao.canvas,
      child: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
              child: Row(
                children: [
                  const SaoSectionLabel('Settings'),
                  const Spacer(),
                  _CloseRing(
                    onTap: () => ref
                        .read(shellControllerProvider.notifier)
                        .closeSettings(),
                  ),
                ],
              ),
            ),
            const SaoDivider(),
            const Expanded(child: SettingsScreen()),
          ],
        ),
      ),
    );
  }
}

/// A hairline ring with a painted X, the settings overlay's dismiss action.
class _CloseRing extends StatelessWidget {
  const _CloseRing({required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final sao = context.sao;
    return GestureDetector(
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: Container(
        key: const ValueKey('settings-close'),
        width: 28,
        height: 28,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          border: Border.all(color: sao.danger),
        ),
        child: CustomPaint(painter: _CrossPainter(color: sao.danger)),
      ),
    );
  }
}

class _CrossPainter extends CustomPainter {
  const _CrossPainter({required this.color});

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final center = size.center(Offset.zero);
    final radius = size.shortestSide * .18;
    final stroke = Paint()
      ..color = color
      ..strokeWidth = 1.4
      ..strokeCap = StrokeCap.round;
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

  @override
  bool shouldRepaint(_CrossPainter oldDelegate) => oldDelegate.color != color;
}
