import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:perla/data/queue/send_queue.dart';
import 'package:perla/features/chat/chat_controller.dart';
import 'package:perla/features/chat/chat_screen.dart';
import 'package:perla/features/chat/widgets/prompt_window.dart';
import 'package:perla/features/settings/settings_screen.dart';
import 'package:perla/ui/theme/sao_theme.dart';
import 'package:perla/ui/widgets/section_label.dart';

import 'desktop_shell.dart';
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
            return Stack(
              fit: StackFit.expand,
              children: [
                desktop ? const DesktopShell() : const MobileShell(),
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
