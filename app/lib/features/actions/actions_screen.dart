import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:asuna/core/api/api_exception.dart';
import 'package:asuna/core/auth/auth_controller.dart';
import 'package:asuna/data/models/actions.dart';
import 'package:asuna/data/repositories/actions_repository.dart';
import 'package:asuna/ui/theme/sao_theme.dart';
import 'package:asuna/ui/widgets/sao_window.dart';
import 'package:asuna/ui/widgets/section_label.dart';
import 'package:asuna/ui/widgets/selection_bar.dart';

import 'actions_providers.dart';

/// The daemon's fixed quick actions, by the exact names it validates.
const quickActions = [
  'lock',
  'shutdown',
  'restart',
  'suspend',
  'mute',
  'unmute',
  'mute_mic',
  'unmute_mic',
  'play_pause',
  'next_track',
  'prev_track',
  'open_app',
  'open_folder',
  'screenshot',
  'list_reminders',
];

/// Actions drastic enough to confirm before they run.
const _destructiveActions = {'lock', 'shutdown', 'restart', 'suspend'};

/// One-line question asked before each destructive action runs.
const _destructiveMessages = {
  'lock': 'Lock the screen?',
  'shutdown': 'Shut the machine down?',
  'restart': 'Restart the machine?',
  'suspend': 'Suspend the machine?',
};

/// Actions that are meaningless without a target.
const _targetActions = {'open_app', 'open_folder'};

/// Scoped commands that take a systemd unit name, in display order.
const _serviceCommands = ['restart_service', 'status_service'];

/// Display labels of the fixed quick actions.
const _actionLabels = {
  'lock': 'Lock',
  'shutdown': 'Shut down',
  'restart': 'Restart',
  'suspend': 'Suspend',
  'mute': 'Mute',
  'unmute': 'Unmute',
  'mute_mic': 'Mute microphone',
  'unmute_mic': 'Unmute microphone',
  'play_pause': 'Play / pause',
  'next_track': 'Next track',
  'prev_track': 'Previous track',
  'open_app': 'Open app',
  'open_folder': 'Open folder',
  'screenshot': 'Screenshot',
  'list_reminders': 'List reminders',
};

/// The quick actions, scoped commands and session controls destination.
///
/// Every row dispatches the daemon's exact lowercase action name - never the
/// display label - and the daemon's answer (output or error) is shown verbatim
/// in a [SaoWindow]. Destructive actions confirm first; actions that need a
/// target ask for it in a SAO text prompt. The two cross-destination effects
/// (opening reminders, resetting the chat view) are injected callbacks: the
/// shell owns navigation and the chat transcript.
class ActionsScreen extends ConsumerStatefulWidget {
  const ActionsScreen({
    super.key,
    this.onOpenReminders,
    this.onClearChat,
    this.onOpenSettings,
  });

  /// Opens the reminders destination; supplied by the shell.
  final VoidCallback? onOpenReminders;

  /// Resets the chat view; supplied by the shell.
  final VoidCallback? onClearChat;

  /// Opens the settings panel; supplied by the shell. Offered when a session
  /// expires so the message is not a dead end.
  final VoidCallback? onOpenSettings;

  @override
  ConsumerState<ActionsScreen> createState() => _ActionsScreenState();
}

class _ActionsScreenState extends ConsumerState<ActionsScreen> {
  /// True while one dispatch is in flight, so a double tap runs it once.
  bool _busy = false;

  ActionsRepository get _repository => ref.read(actionsRepositoryProvider);

  /// The busy flag is re-entrancy protection AND visible state: every change
  /// goes through setState so the header shows WORKING and the list stops
  /// accepting taps while a dispatch runs.
  void _setBusy(bool busy) {
    if (!mounted) return;
    setState(() => _busy = busy);
  }

  void _onApiError(ApiException error) {
    if (error.isUnauthorized) {
      ref.read(authControllerProvider).handleUnauthorized();
    }
  }

  // --- quick actions --------------------------------------------------------

  Future<void> _runQuickAction(String action) async {
    if (_busy) return;

    if (action == 'list_reminders') {
      final open = widget.onOpenReminders;
      if (open == null) {
        await _showMessage(
          'Reminders',
          'Open the Reminders destination to see your reminders.',
        );
      } else {
        open();
      }
      return;
    }

    if (_destructiveActions.contains(action)) {
      final confirmed = await _confirm(
        title: _label(action),
        message: _destructiveMessages[action] ?? 'Run "${_label(action)}"?',
      );
      if (confirmed != true || !mounted) return;
    }

    String? target;
    if (_targetActions.contains(action)) {
      target = await _promptText(
        title: _label(action),
        hint: action == 'open_app'
            ? 'App name (e.g. firefox)'
            : 'Folder path (e.g. ~/Documents)',
      );
      if (target == null || !mounted) return;
    }

    _setBusy(true);
    try {
      final result = await _repository.quickAction(action, target: target);
      if (!mounted) return;
      final image = action == 'screenshot' && result.ok ? result.output : null;
      if (image != null && image.isNotEmpty) {
        await _showScreenshot(image);
      } else {
        await _showResult(_label(action), result);
      }
    } on ApiException catch (error) {
      _onApiError(error);
      if (!mounted) return;
      await _showMessage(_label(action), error.message, error: true);
    } finally {
      _setBusy(false);
    }
  }

  // --- scoped commands ------------------------------------------------------

  Future<void> _runCommand(ScopedCommand command) async {
    if (_busy) return;
    String? target;
    if (_serviceCommands.contains(command.name)) {
      target = await _promptText(
        title: _commandLabel(command.name),
        hint: 'Unit name (e.g. asuna-companion.service)',
      );
      if (target == null || !mounted) return;
    }

    _setBusy(true);
    try {
      final result = await _repository.scopedCommand(
        command.name,
        target: target,
      );
      if (!mounted) return;
      await _showResult(_commandLabel(command.name), result);
    } on ApiException catch (error) {
      _onApiError(error);
      if (!mounted) return;
      await _showMessage(
        _commandLabel(command.name),
        error.message,
        error: true,
      );
    } finally {
      _setBusy(false);
    }
  }

  // --- session --------------------------------------------------------------

  Future<void> _checkSession() async {
    if (_busy) return;
    _setBusy(true);
    try {
      final valid = await _repository.checkSession();
      if (!mounted) return;
      if (valid) {
        await _showMessage('Session', 'Session is valid.');
      } else {
        await _showSessionExpired();
      }
    } on ApiException catch (error) {
      _onApiError(error);
      if (!mounted) return;
      await _showMessage('Session', error.message, error: true);
    } finally {
      _setBusy(false);
    }
  }

  /// A 401 left the session dead: offer the way to unlock again instead of
  /// telling the user to find Settings themselves.
  Future<void> _showSessionExpired() => _showSaoDialog<void>(
    context,
    builder: (dialogContext) => SaoWindow(
      title: 'Session',
      confirmTooltip: 'Open settings',
      cancelTooltip: 'Close',
      onConfirm: () {
        Navigator.of(dialogContext).pop();
        widget.onOpenSettings?.call();
      },
      onCancel: () => Navigator.of(dialogContext).pop(),
      child: Text(
        'Session expired. Unlock again from Settings.',
        key: const ValueKey('action-result'),
        style: _messageStyle(dialogContext, color: dialogContext.sao.danger),
      ),
    ),
  );

  Future<void> _restartService() async {
    if (_busy) return;
    _setBusy(true);
    try {
      await _repository.restartService();
      if (!mounted) return;
      await _showMessage(
        'Restart service',
        'Restart requested. The daemon may drop this connection while it restarts.',
      );
    } on ApiException catch (error) {
      _onApiError(error);
      if (!mounted) return;
      await _showMessage('Restart service', error.message, error: true);
    } finally {
      _setBusy(false);
    }
  }

  void _clearChat() => widget.onClearChat?.call();

  // --- windows --------------------------------------------------------------

  Future<bool?> _confirm({required String title, required String message}) =>
      _showSaoDialog<bool>(
        context,
        builder: (dialogContext) => SaoWindow(
          title: title,
          confirmTooltip: 'Run it',
          cancelTooltip: 'Cancel',
          onConfirm: () => Navigator.of(dialogContext).pop(true),
          onCancel: () => Navigator.of(dialogContext).pop(false),
          child: Text(
            message,
            key: const ValueKey('action-confirm-message'),
            style: _messageStyle(dialogContext),
          ),
        ),
      );

  Future<String?> _promptText({required String title, required String hint}) =>
      _showSaoDialog<String>(
        context,
        builder: (_) => _TextPromptWindow(title: title, hint: hint),
      );

  Future<void> _showResult(String title, ActionResult result) {
    final output = result.output?.trim() ?? '';
    final error = result.error?.trim() ?? '';
    if (result.ok) {
      return _showMessage(title, output.isEmpty ? 'Done.' : output);
    }
    return _showMessage(
      title,
      error.isEmpty ? 'The action failed.' : error,
      error: true,
    );
  }

  Future<void> _showScreenshot(String path) async {
    try {
      final bytes = await ref.read(actionsBytesProvider)(path);
      if (!mounted) return;
      await _showSaoDialog<void>(
        context,
        builder: (dialogContext) => SaoWindow(
          title: 'Screenshot',
          confirmTooltip: 'Close',
          onConfirm: () => Navigator.of(dialogContext).pop(),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 320),
            child: Image.memory(
              Uint8List.fromList(bytes),
              key: const ValueKey('action-screenshot-image'),
              fit: BoxFit.contain,
              gaplessPlayback: true,
            ),
          ),
        ),
      );
    } on ApiException catch (error) {
      _onApiError(error);
      if (!mounted) return;
      await _showMessage('Screenshot', error.message, error: true);
    }
  }

  Future<void> _showMessage(
    String title,
    String message, {
    bool error = false,
  }) => _showSaoDialog<void>(
    context,
    builder: (dialogContext) => SaoWindow(
      title: title,
      confirmTooltip: 'Close',
      onConfirm: () => Navigator.of(dialogContext).pop(),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxHeight: 320),
        child: SingleChildScrollView(
          child: Text(
            message,
            key: const ValueKey('action-result'),
            style: _messageStyle(
              dialogContext,
              color: error ? dialogContext.sao.danger : null,
            ),
          ),
        ),
      ),
    ),
  );

  // --- build ----------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final sao = context.sao;
    final commands = ref.watch(scopedCommandsProvider);
    final elevated = ref.watch(authStateProvider).elevated;

    return ColoredBox(
      color: sao.canvas,
      child: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 10, 12, 6),
              child: Row(
                children: [
                  const SaoSectionLabel('Actions'),
                  const Spacer(),
                  if (_busy)
                    Padding(
                      padding: const EdgeInsets.only(right: 10),
                      child: Text(
                        'WORKING',
                        key: const ValueKey('actions-busy'),
                        style: TextStyle(
                          fontFamily: 'SAOUI',
                          fontSize: 9,
                          letterSpacing: 1,
                          color: sao.muted,
                        ),
                      ),
                    ),
                  Text(
                    elevated ? 'FULL MODE' : 'STANDARD',
                    key: const ValueKey('actions-auth-mode'),
                    style: TextStyle(
                      fontFamily: 'SAOUI',
                      fontSize: 9,
                      letterSpacing: 1,
                      color: elevated ? sao.selection : sao.muted,
                    ),
                  ),
                ],
              ),
            ),
            Expanded(
              child: AbsorbPointer(
                absorbing: _busy,
                child: ListView(
                  children: [
                    _section('Quick actions', [
                      _ActionGrid(onRun: _runQuickAction),
                    ]),
                    _section('Commands', [
                      commands.when(
                        data: _commandRows,
                        loading: () => const _Note('LOADING'),
                        error: (error, stack) => SaoSelectionRow(
                          key: const ValueKey('commands-retry'),
                          label: 'Commands unavailable - retry',
                          onTap: () => ref.invalidate(scopedCommandsProvider),
                        ),
                      ),
                    ]),
                    _section('Session', [
                      SaoSelectionRow(
                        key: const ValueKey('session-check'),
                        label: 'Check session',
                        onTap: _checkSession,
                      ),
                      SaoSelectionRow(
                        key: const ValueKey('session-restart'),
                        label: 'Restart companion service',
                        onTap: _restartService,
                      ),
                      SaoSelectionRow(
                        key: const ValueKey('session-clear-chat'),
                        label: 'Clear chat view',
                        onTap: widget.onClearChat == null ? null : _clearChat,
                      ),
                    ]),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _section(String title, List<Widget> children) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(12, 12, 12, 4),
        child: SaoSectionLabel(title),
      ),
      ...children,
    ],
  );

  /// The daemon's command list, plus the unit-name commands the daemon's list
  /// route does not include (deduplicated by name).
  Widget _commandRows(List<ScopedCommand> commands) {
    final listed = {for (final command in commands) command.name};
    final rows = [
      for (final command in commands)
        SaoSelectionRow(
          key: ValueKey('command-${command.name}'),
          label: command.label.isEmpty ? command.name : command.label,
          onTap: () => _runCommand(command),
        ),
      for (final name in _serviceCommands)
        if (!listed.contains(name))
          SaoSelectionRow(
            key: ValueKey('command-$name'),
            label: _commandLabel(name),
            onTap: () => _runCommand(ScopedCommand(name: name, label: '')),
          ),
    ];
    return rows.isEmpty
        ? const _Note('NO COMMANDS')
        : Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: rows,
          );
  }
}

/// The quick actions as a responsive grid of rows: two columns when the
/// window is wide enough for both, one otherwise.
class _ActionGrid extends StatelessWidget {
  const _ActionGrid({required this.onRun});

  final ValueChanged<String> onRun;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12),
      child: LayoutBuilder(
        builder: (context, constraints) {
          const gap = 8.0;
          final columns = constraints.maxWidth >= 520 ? 2 : 1;
          final width = (constraints.maxWidth - gap * (columns - 1)) / columns;
          return Wrap(
            spacing: gap,
            runSpacing: gap,
            children: [
              for (final action in quickActions)
                SizedBox(
                  width: width,
                  child: SaoSelectionRow(
                    key: ValueKey('action-$action'),
                    label: _label(action),
                    onTap: () => onRun(action),
                  ),
                ),
            ],
          );
        },
      ),
    );
  }
}

/// The prompt behind a target action or a unit-name command.
///
/// Confirming empty text shows an inline danger message and keeps the window
/// open, so a row can never dispatch without its target.
class _TextPromptWindow extends StatefulWidget {
  const _TextPromptWindow({required this.title, required this.hint});

  final String title;
  final String hint;

  @override
  State<_TextPromptWindow> createState() => _TextPromptWindowState();
}

class _TextPromptWindowState extends State<_TextPromptWindow> {
  final _text = TextEditingController();
  bool _empty = false;

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  void _confirm() {
    final target = _text.text.trim();
    if (target.isEmpty) {
      setState(() => _empty = true);
      return;
    }
    Navigator.of(context).pop(target);
  }

  @override
  Widget build(BuildContext context) {
    final sao = context.sao;
    return SaoWindow(
      title: widget.title,
      confirmTooltip: 'Run',
      cancelTooltip: 'Cancel',
      onConfirm: _confirm,
      onCancel: () => Navigator.of(context).pop(),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 8,
        children: [
          TextField(
            key: const ValueKey('action-target-field'),
            controller: _text,
            autofocus: true,
            onSubmitted: (_) => _confirm(),
            style: TextStyle(
              fontFamily: 'SAOUI',
              fontSize: 13,
              color: sao.text,
            ),
            decoration: InputDecoration(hintText: widget.hint),
          ),
          if (_empty)
            Text(
              'Enter a target first.',
              key: const ValueKey('action-target-error'),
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

/// Muted one-line placeholder (loading, no commands).
class _Note extends StatelessWidget {
  const _Note(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(12, 4, 12, 8),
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

/// The display label of a quick action, falling back to a humanized name.
String _label(String action) {
  final known = _actionLabels[action];
  if (known != null) return known;
  final words = action.replaceAll('_', ' ');
  return words.isEmpty ? action : words[0].toUpperCase() + words.substring(1);
}

/// The display label of a unit-name scoped command.
String _commandLabel(String name) => switch (name) {
  'restart_service' => 'Restart service',
  'status_service' => 'Service status',
  _ => _label(name),
};

/// The shared body style of window text; [color] defaults to the theme's text.
TextStyle _messageStyle(BuildContext context, {Color? color}) => TextStyle(
  fontFamily: 'SAOUI',
  fontSize: 12,
  height: 1.35,
  color: color ?? context.sao.text,
);
