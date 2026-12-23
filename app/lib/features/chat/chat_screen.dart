import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:asuna/core/audio/clip_player.dart';
import 'package:asuna/core/audio/sfx.dart';
import 'package:asuna/core/auth/auth_controller.dart';
import 'package:asuna/core/providers.dart';
import 'package:asuna/core/settings/settings_repository.dart';
import 'package:asuna/core/voice/voice_recorder.dart';
import 'package:asuna/data/models/turn_outcome.dart';
import 'package:asuna/features/chat/chat_controller.dart';
import 'package:asuna/features/chat/chat_message.dart';
import 'package:asuna/features/call/call_screen.dart';
import 'package:asuna/ui/layout/shell_controller.dart';
import 'package:asuna/ui/theme/sao_theme.dart';
import 'package:asuna/ui/widgets/sao_window.dart';
import 'package:asuna/ui/widgets/section_label.dart';

import 'widgets/composer.dart';
import 'widgets/message_panel.dart';

/// The main chat surface: the tier header, the transcript of the active tier
/// and the composer.
///
/// The interactive prompts are not mounted here - the shell shows the
/// `PromptWindow` globally above every destination - but this screen owns the
/// live chat state and every action a turn needs (send, stop, retry, mic and
/// clip playback).
class ChatScreen extends ConsumerStatefulWidget {
  const ChatScreen({super.key});

  @override
  ConsumerState<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends ConsumerState<ChatScreen> {
  /// Ids already handled by the clip hook, so a rebuilt state never replays.
  final Set<String> _seen = {};

  /// The controller the listener was attached to (removed on dispose).
  ChatController? _listening;

  bool _speaking = false;
  bool _recording = false;
  String? _composerError;

  @override
  void initState() {
    super.initState();
    final controller = ref.read(chatControllerProvider);
    controller.addListener(_onControllerChanged);
    _listening = controller;
    _seen.addAll(
      controller.state
          .messagesFor(ref.read(selectedTierProvider))
          .map((message) => message.id),
    );
  }

  @override
  void dispose() {
    _listening?.removeListener(_onControllerChanged);
    super.dispose();
  }

  // --- turns ----------------------------------------------------------------

  void _send(ComposerPayload payload) {
    unawaited(
      ref
          .read(chatControllerProvider)
          .sendText(
            payload.text,
            tier: ref.read(selectedTierProvider),
            imageDataUrls: payload.imageDataUrls,
            textFiles: payload.textFiles,
          ),
    );
  }

  void _stop() {
    unawaited(ref.read(clipPlayerProvider).stop());
    if (_speaking) setState(() => _speaking = false);
    unawaited(
      ref
          .read(chatControllerProvider)
          .interrupt(ref.read(selectedTierProvider)),
    );
  }

  /// Marks [tier]'s transcript as already handled, so switching to it never
  /// plays its old reply clips.
  void _markSeen(int tier) {
    _seen.addAll(
      ref
          .read(chatControllerProvider)
          .state
          .messagesFor(tier)
          .map((message) => message.id),
    );
  }

  void _dismiss(String id) =>
      unawaited(ref.read(chatControllerProvider).dismiss(id));

  // --- media viewers --------------------------------------------------------

  /// Fetches an authenticated media URL and shows it in a window.
  Future<void> _openImage(String url) async {
    try {
      final bytes = await ref.read(apiClientProvider).getBytes(url);
      if (!mounted) return;
      await showSaoWindow<void>(
        context,
        title: 'Image',
        onCancel: () => Navigator.of(context).pop(),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 360),
          child: Image.memory(
            Uint8List.fromList(bytes),
            key: const ValueKey('message-image-view'),
            fit: BoxFit.contain,
            gaplessPlayback: true,
          ),
        ),
      );
    } catch (error) {
      if (!mounted) return;
      setState(() => _composerError = error.toString());
    }
  }

  /// Fetches a sent file and shows it as text (images render as an image).
  Future<void> _openFile(SentFile file) async {
    try {
      final bytes = await ref.read(apiClientProvider).getBytes(file.url);
      if (!mounted) return;
      final lower = file.filename.toLowerCase();
      final isImage =
          lower.endsWith('.png') ||
          lower.endsWith('.jpg') ||
          lower.endsWith('.jpeg') ||
          lower.endsWith('.gif') ||
          lower.endsWith('.webp');
      await showSaoWindow<void>(
        context,
        title: file.filename,
        onCancel: () => Navigator.of(context).pop(),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 360),
          child: isImage
              ? Image.memory(
                  Uint8List.fromList(bytes),
                  fit: BoxFit.contain,
                  gaplessPlayback: true,
                )
              : SingleChildScrollView(
                  child: SelectableText(
                    utf8.decode(bytes, allowMalformed: true),
                    key: const ValueKey('message-file-view'),
                    style: TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 12,
                      color: context.sao.text,
                    ),
                  ),
                ),
        ),
      );
    } catch (error) {
      if (!mounted) return;
      setState(() => _composerError = error.toString());
    }
  }

  void _playAudio(String url) =>
      unawaited(ref.read(clipPlayerProvider).playClip(url));

  /// Opens the hands-free call. Android only: the Linux build has no WebView
  /// and keeps its behaviour unchanged.
  void _openCall() {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        fullscreenDialog: true,
        builder: (_) => const CallScreen(),
      ),
    );
  }

  // --- microphone -----------------------------------------------------------

  Future<void> _startRecording() async {
    if (_recording) return;
    final recorder = ref.read(voiceRecorderProvider);
    try {
      await recorder.start();
      if (!mounted) return;
      setState(() {
        _recording = true;
        _composerError = null;
      });
    } catch (error) {
      if (!mounted) return;
      final text = error.toString();
      setState(
        () => _composerError = text.toLowerCase().contains('permission')
            ? 'Microphone permission denied'
            : text,
      );
    }
  }

  Future<void> _sendRecording() async {
    try {
      final path = await ref.read(voiceRecorderProvider).stop();
      if (!mounted) return;
      setState(() => _recording = false);
      if (path != null) {
        unawaited(
          ref
              .read(chatControllerProvider)
              .sendVoice(path, tier: ref.read(selectedTierProvider)),
        );
      }
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _recording = false;
        _composerError = error.toString();
      });
    }
  }

  Future<void> _cancelRecording() async {
    await ref.read(voiceRecorderProvider).cancel();
    if (mounted) setState(() => _recording = false);
  }

  // --- voice playback -------------------------------------------------------

  void _onControllerChanged() {
    final messages = ref
        .read(chatControllerProvider)
        .state
        .messagesFor(ref.read(selectedTierProvider));
    for (final message in messages) {
      if (_seen.add(message.id)) _playClipIfAny(message);
    }
  }

  /// Plays a reply's authentic clip once, when autoplay is on.
  ///
  /// A clip is a short voice line, not TTS: it is played once on arrival and
  /// a failure is silent (the reply text is already on screen).
  void _playClipIfAny(ChatMessage message) {
    if (message.role != MessageRole.assistant) return;
    final clip = message.clipUrl;
    if (clip == null) return;
    if (!ref.read(settingsRepositoryProvider).current.ttsAutoplay) return;
    final player = ref.read(clipPlayerProvider);
    setState(() => _speaking = true);
    unawaited(
      player
          .playClip(clip)
          .catchError((Object _) {})
          .whenComplete(() {
            if (mounted) setState(() => _speaking = false);
          }),
    );
  }

  void _stopClip() {
    unawaited(ref.read(clipPlayerProvider).stop());
    setState(() => _speaking = false);
  }

  // --- build ----------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final controller = ref.watch(chatControllerProvider);
    final auth = ref.watch(authStateProvider);
    final tier = ref.watch(selectedTierProvider);
    // Any selector (the chat tabs or the shell chrome) can switch the tier;
    // whatever was already in the new transcript is old and must not play.
    ref.listen(selectedTierProvider, (previous, next) {
      if (previous != next) _markSeen(next);
    });

    return Material(
      type: MaterialType.transparency,
      child: ColoredBox(
        color: context.sao.canvas,
        child: SafeArea(
          child: ListenableBuilder(
            listenable: controller,
            builder: (context, _) {
              final messages = controller.state.messagesFor(tier);
              // Only a turn that is actually running (or parked on a prompt)
              // swaps send for stop: a merely queued message must not block
              // the composer or turn STOP into a lie.
              final busy = messages.any(
                (message) =>
                    message.status == MessageStatus.sending ||
                    message.status == MessageStatus.awaitingPrompt,
              );
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _header(auth),
                  Expanded(child: _transcript(messages)),
                  Composer(
                    onSend: _send,
                    onStop: _stop,
                    busy: busy,
                    micSupported: ref.watch(voiceRecorderProvider).isSupported,
                    recording: _recording,
                    onMicTap: _startRecording,
                    onRecordingSend: _sendRecording,
                    onRecordingCancel: _cancelRecording,
                    errorText: _composerError,
                    onDismissError: () => setState(() => _composerError = null),
                  ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }

  Widget _header(AuthState auth) {
    final sao = context.sao;
    final elevated = auth.elevated;
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: sao.hairline)),
      ),
      child: Row(
        children: [
          const SaoSectionLabel('Chat'),
          const Spacer(),
          if (_speaking) ...[
            _ClipStop(onTap: _stopClip),
            const SizedBox(width: 10),
          ],
          if (auth.isAuthed &&
              defaultTargetPlatform == TargetPlatform.android) ...[
            _CallButton(onTap: _openCall),
            const SizedBox(width: 10),
          ],
          Text(
            elevated ? 'FULL MODE' : 'STANDARD',
            key: const ValueKey('auth-mode'),
            style: TextStyle(
              fontFamily: 'SAOUI',
              fontSize: 9,
              letterSpacing: 1,
              color: elevated ? sao.selectionText : sao.muted,
            ),
          ),
        ],
      ),
    );
  }

  Widget _transcript(List<ChatMessage> messages) {
    final sao = context.sao;
    if (messages.isEmpty) {
      return Center(
        child: Text(
          'START A CONVERSATION',
          style: TextStyle(
            fontFamily: 'SAOUI',
            fontSize: 11,
            letterSpacing: 2,
            color: sao.muted,
          ),
        ),
      );
    }
    return ListView.builder(
      reverse: true,
      padding: const EdgeInsets.all(12),
      itemCount: messages.length,
      itemBuilder: (context, index) {
        // The list is reversed, so index 0 is the newest message.
        final message = messages[messages.length - 1 - index];
        return Padding(
          padding: const EdgeInsets.only(top: 8),
          child: MessagePanel(
            key: ValueKey('message-${message.id}'),
            message,
            onRetry: (id) =>
                unawaited(ref.read(chatControllerProvider).retry(id)),
            onDismiss: _dismiss,
            onOpenImage: _openImage,
            onOpenFile: _openFile,
            onPlayAudio: _playAudio,
          ),
        );
      },
    );
  }
}

/// The compact CALL action in the chat header: a hairline amber box, the
/// same visual language as the tier controls.
class _CallButton extends StatelessWidget {
  const _CallButton({required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final sao = context.sao;
    return GestureDetector(
      key: const ValueKey('call-button'),
      onTap: withClick(onTap),
      behavior: HitTestBehavior.opaque,
      child: Container(
        height: 24,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        alignment: Alignment.center,
        decoration: BoxDecoration(border: Border.all(color: sao.selection)),
        child: Text(
          'CALL',
          style: TextStyle(
            fontFamily: 'SAOUI',
            fontSize: 9,
            letterSpacing: 2,
            color: sao.selectionText,
          ),
        ),
      ),
    );
  }
}

/// The ring that stops clip playback, shown while a reply clip is playing.
class _ClipStop extends StatelessWidget {
  const _ClipStop({required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final sao = context.sao;
    return GestureDetector(
      key: const ValueKey('clip-stop'),
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: Container(
        width: 24,
        height: 24,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          border: Border.all(color: sao.selection),
        ),
        child: Container(width: 10, height: 10, color: sao.selection),
      ),
    );
  }
}

/// The chat surface's controller; wired at startup and overridden in tests.
final chatControllerProvider = Provider<ChatController>(
  (ref) =>
      throw UnimplementedError('chatControllerProvider must be overridden'),
);

/// Mic capture for the composer; platforms without a recorder get a no-op.
final voiceRecorderProvider = Provider<VoiceRecorder>(
  (ref) => createVoiceRecorder(
    isAndroid: defaultTargetPlatform == TargetPlatform.android,
  ),
);

/// Plays daemon clips (reply voice, stored recordings); wired at startup and
/// overridden in tests.
final clipPlayerProvider = Provider<ClipPlayer>(
  (ref) => throw UnimplementedError('clipPlayerProvider must be overridden'),
);
