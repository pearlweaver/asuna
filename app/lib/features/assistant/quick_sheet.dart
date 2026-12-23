import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';

import 'package:asuna/core/api/api_client.dart';
import 'package:asuna/core/api/api_exception.dart';
import 'package:asuna/core/api/endpoints.dart';
import 'package:asuna/core/voice/voice_recorder.dart';
import 'package:asuna/ui/theme/sao_theme.dart';

import 'assistant_platform.dart';

/// Where the quick sheet is in one exchange.
enum QuickSheetPhase { idle, recording, sending, replied, error }

/// The quick sheet's state machine, independent of widgets.
///
/// Three ways in, one conversation out: type (`/api/text`), speak (the
/// existing recorder -> `/api/voice`, with the tier the shell has selected)
/// and a consented screenshot attached to the next text turn. It never
/// changes the tier and never retries on its own.
class QuickSheetController extends ChangeNotifier {
  QuickSheetController({
    required this._api,
    required this._recorder,
    required this._platform,
    required this._tier,
  });

  final ApiClient _api;
  final VoiceRecorder _recorder;
  final AssistantPlatform _platform;

  /// The tier pinned when the sheet opened; the shell's selection at launch.
  final int _tier;

  QuickSheetPhase _phase = QuickSheetPhase.idle;
  String? _reply;
  String? _error;
  String? _note;
  Uint8List? _screenshot;
  bool _disposed = false;

  QuickSheetPhase get phase => _phase;
  String? get reply => _reply;
  String? get error => _error;

  /// A short line about a prompt the sheet cannot answer (open the chat).
  String? get note => _note;

  /// The attached screenshot, if one was captured.
  Uint8List? get screenshot => _screenshot;

  int get tier => _tier;
  bool get busy => _phase == QuickSheetPhase.sending;
  bool get recording => _phase == QuickSheetPhase.recording;

  /// Toggles the microphone: start recording, or stop and send the clip.
  Future<void> toggleMic() async {
    if (_phase == QuickSheetPhase.sending) return;
    if (_phase == QuickSheetPhase.recording) {
      final String? path;
      try {
        path = await _recorder.stop();
      } catch (error) {
        _fail('$error');
        return;
      }
      if (path == null) {
        _fail('Nothing was recorded');
        return;
      }
      await _sendVoice(path);
      return;
    }
    try {
      await _recorder.start();
      _phase = QuickSheetPhase.recording;
      _error = null;
      _publish();
    } on MicrophonePermissionDenied catch (error) {
      _fail('$error');
    } catch (error) {
      _fail('Microphone unavailable: $error');
    }
  }

  /// Captures one consented screenshot to attach to the next text turn.
  Future<void> captureScreenshot() async {
    if (_phase == QuickSheetPhase.sending) return;
    final bytes = await _platform.captureScreenshot();
    if (bytes == null) {
      _fail('Screenshot cancelled');
      return;
    }
    _screenshot = bytes;
    _error = null;
    _publish();
  }

  /// Drops the attached screenshot.
  void clearScreenshot() {
    _screenshot = null;
    _publish();
  }

  /// Sends typed text (plus the attached screenshot, if any).
  Future<void> sendText(String text) async {
    if (_phase == QuickSheetPhase.sending) return;
    final message = text.trim();
    final screenshot = _screenshot;
    if (message.isEmpty && screenshot == null) return;
    await _run(() async {
      final response = await _api.postJson(
        Api.text,
        body: {
          'message': message.isEmpty ? 'Analyze this screenshot.' : message,
          'tier': _tier,
          if (screenshot != null)
            'images': [
              'data:image/png;base64,${base64Encode(screenshot)}',
            ],
        },
        receiveTimeout: ApiClient.turnTimeout,
      );
      _screenshot = null;
      _applyResponse(response);
    });
  }

  Future<void> _sendVoice(String path) => _run(() async {
    final form = FormData.fromMap({
      'audio': await MultipartFile.fromFile(path, filename: path.split('/').last),
      'tier': '$_tier',
    });
    final response = await _api.postMultipart(
      Api.voice,
      form,
      receiveTimeout: ApiClient.turnTimeout,
    );
    _applyResponse(response);
  });

  /// Returns the reply to the app that launched the selection action.
  Future<void> useReply() async {
    final reply = _reply;
    if (reply == null || reply.isEmpty) return;
    await _platform.finishWithText(reply);
  }

  Future<void> _run(Future<void> Function() send) async {
    _phase = QuickSheetPhase.sending;
    _error = null;
    _note = null;
    _publish();
    try {
      await send();
      _phase = QuickSheetPhase.replied;
    } on ApiException catch (error) {
      _error = error.message;
      _phase = QuickSheetPhase.error;
    } catch (error) {
      _error = 'unexpected error: $error';
      _phase = QuickSheetPhase.error;
    }
    _publish();
  }

  /// Reads the daemon's turn payload: a reply, or a prompt it cannot answer.
  void _applyResponse(Map<String, dynamic> response) {
    final text = (response['text'] as String?)?.trim();
    _reply = text?.isEmpty ?? true ? null : text;
    if (response['question_required'] == true) {
      _note = 'Asuna asked a question - answer it in the chat';
    } else if (response['permission_required'] == true) {
      _note = 'Asuna needs permission - answer it in the chat';
    } else if (response['confirm_required'] == true) {
      _note = 'Asuna needs confirmation - do it in the chat';
    }
  }

  void _fail(String message) {
    _error = message;
    _phase = QuickSheetPhase.error;
    _publish();
  }

  void _publish() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(_recorder.cancel());
    super.dispose();
  }
}

/// The assistant sheet: mic, type-instead, screenshot and the reply.
class QuickSheet extends StatefulWidget {
  const QuickSheet({
    super.key,
    required this.controller,
    this.initialText,
    this.droppedImage = false,
    this.canReturnText = false,
  });

  final QuickSheetController controller;
  final String? initialText;
  final bool droppedImage;

  /// Whether the reply can be handed back to the app that launched the
  /// selection action (ACTION_PROCESS_TEXT).
  final bool canReturnText;

  @override
  State<QuickSheet> createState() => _QuickSheetState();
}

class _QuickSheetState extends State<QuickSheet> {
  late final TextEditingController _text = TextEditingController(
    text: widget.initialText ?? '',
  );

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_onChanged);
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onChanged);
    _text.dispose();
    super.dispose();
  }

  void _onChanged() {
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final sao = context.sao;
    final controller = widget.controller;
    final hasReply = controller.reply != null;
    return Container(
      key: const ValueKey('quick-sheet'),
      decoration: BoxDecoration(
        color: sao.canvas,
        border: Border(top: BorderSide(color: sao.hairlineStrong)),
      ),
      padding: EdgeInsets.fromLTRB(
        16,
        12,
        16,
        12 + MediaQuery.of(context).viewInsets.bottom,
      ),
      child: SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 10,
          children: [
            Row(
              children: [
                Text(
                  'ASUNA',
                  style: TextStyle(
                    fontFamily: 'SAOUI',
                    fontSize: 13,
                    letterSpacing: 3,
                    color: sao.text,
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  'TIER ${controller.tier}',
                  key: const ValueKey('quick-sheet-tier'),
                  style: TextStyle(
                    fontFamily: 'SAOUI',
                    fontSize: 10,
                    letterSpacing: 1,
                    color: sao.muted,
                  ),
                ),
                const Spacer(),
                TextButton(
                  key: const ValueKey('quick-sheet-close'),
                  onPressed: () => Navigator.of(context).maybePop(),
                  child: Text(
                    'CLOSE',
                    style: TextStyle(
                      fontFamily: 'SAOUI',
                      fontSize: 10,
                      color: sao.muted,
                    ),
                  ),
                ),
              ],
            ),
            if (controller.screenshot != null)
              Row(
                children: [
                  Text(
                    'SCREENSHOT ATTACHED',
                    key: const ValueKey('quick-sheet-screenshot-chip'),
                    style: TextStyle(
                      fontFamily: 'SAOUI',
                      fontSize: 10,
                      letterSpacing: 1,
                      color: sao.link,
                    ),
                  ),
                  const Spacer(),
                  GestureDetector(
                    key: const ValueKey('quick-sheet-screenshot-remove'),
                    onTap: controller.clearScreenshot,
                    child: Text(
                      'x',
                      style: TextStyle(
                        fontFamily: 'SAOUI',
                        fontSize: 12,
                        color: sao.danger,
                      ),
                    ),
                  ),
                ],
              ),
            if (widget.droppedImage)
              Text(
                'Shared images are not supported here - take a screenshot instead.',
                style: TextStyle(
                  fontFamily: 'SAOUI',
                  fontSize: 10,
                  color: sao.muted,
                ),
              ),
            if (controller.note != null)
              Text(
                controller.note!,
                key: const ValueKey('quick-sheet-note'),
                style: TextStyle(
                  fontFamily: 'SAOUI',
                  fontSize: 11,
                  color: sao.muted,
                ),
              ),
            if (controller.error != null)
              Text(
                controller.error!,
                key: const ValueKey('quick-sheet-error'),
                style: TextStyle(
                  fontFamily: 'SAOUI',
                  fontSize: 11,
                  color: sao.danger,
                ),
              ),
            if (hasReply)
              Container(
                key: const ValueKey('quick-sheet-reply'),
                constraints: const BoxConstraints(maxHeight: 180),
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  border: Border.all(color: sao.hairline),
                ),
                child: SingleChildScrollView(
                  child: Text(
                    controller.reply!,
                    style: TextStyle(
                      fontFamily: 'SAOUI',
                      fontSize: 12,
                      color: sao.text,
                    ),
                  ),
                ),
              ),
            Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              spacing: 6,
              children: [
                Expanded(
                  child: TextField(
                    key: const ValueKey('quick-sheet-input'),
                    controller: _text,
                    minLines: 1,
                    maxLines: 4,
                    autofocus: widget.initialText != null &&
                        widget.initialText!.isNotEmpty,
                    style: TextStyle(
                      fontFamily: 'SAOUI',
                      fontSize: 13,
                      color: sao.text,
                    ),
                    onSubmitted: controller.sendText,
                    decoration: const InputDecoration(
                      hintText: 'Ask Asuna, or type instead',
                    ),
                  ),
                ),
                _SheetAction(
                  key: const ValueKey('quick-sheet-shot'),
                  label: 'SHOT',
                  tooltip: 'Screenshot',
                  onTap: controller.captureScreenshot,
                ),
                _SheetAction(
                  key: const ValueKey('quick-sheet-mic'),
                  label: controller.recording ? 'STOP' : 'MIC',
                  tooltip: controller.recording
                      ? 'Stop and send'
                      : 'Record voice',
                  selected: controller.recording,
                  onTap: controller.toggleMic,
                ),
                _SheetAction(
                  key: const ValueKey('quick-sheet-send'),
                  label: 'SEND',
                  tooltip: 'Send',
                  selected: true,
                  onTap: controller.busy
                      ? null
                      : () => controller.sendText(_text.text),
                ),
              ],
            ),
            if (controller.busy)
              LinearProgressIndicator(
                key: const ValueKey('quick-sheet-busy'),
                minHeight: 1,
                color: sao.link,
                backgroundColor: sao.hairline,
              ),
            if (hasReply && widget.canReturnText)
              Align(
                alignment: Alignment.centerRight,
                child: TextButton(
                  key: const ValueKey('quick-sheet-use-reply'),
                  onPressed: controller.useReply,
                  child: Text(
                    'USE REPLY',
                    style: TextStyle(
                      fontFamily: 'SAOUI',
                      fontSize: 10,
                      letterSpacing: 1,
                      color: sao.link,
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// A hairline pill action with a short SAOUI label.
class _SheetAction extends StatelessWidget {
  const _SheetAction({
    super.key,
    required this.label,
    required this.tooltip,
    this.onTap,
    this.selected = false,
  });

  final String label;
  final String tooltip;
  final VoidCallback? onTap;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    final sao = context.sao;
    return Tooltip(
      message: tooltip,
      child: GestureDetector(
        onTap: onTap,
        behavior: HitTestBehavior.opaque,
        child: Container(
          height: 36,
          padding: const EdgeInsets.symmetric(horizontal: 8),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: selected ? sao.selection : Colors.transparent,
            border: Border.all(
              color: selected
                  ? sao.selection
                  : onTap == null
                  ? sao.hairline
                  : sao.hairlineStrong,
            ),
          ),
          child: Text(
            label,
            style: TextStyle(
              fontFamily: 'SAOUI',
              fontSize: 9,
              letterSpacing: 1,
              color: selected
                  ? sao.onSelection
                  : onTap == null
                  ? sao.muted
                  : sao.text,
            ),
          ),
        ),
      ),
    );
  }
}
