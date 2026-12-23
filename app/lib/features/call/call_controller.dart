import 'dart:async';
import 'dart:io';
import 'dart:ui' show AppLifecycleState;

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import 'package:asuna/core/api/api_client.dart';
import 'package:asuna/core/api/api_exception.dart';
import 'package:asuna/core/api/endpoints.dart';
import 'package:asuna/core/audio/clip_player.dart';
import 'package:asuna/core/auth/auth_controller.dart';
import 'package:asuna/core/notifications/notification_service.dart';
import 'package:asuna/core/voice/voice_recorder.dart';
import 'package:asuna/data/models/turn_outcome.dart';
import 'package:asuna/features/chat/chat_controller.dart';
import 'package:asuna/features/chat/chat_message.dart';

import 'avatar_webview.dart';
import 'call_background_service.dart';
import 'turn_detector.dart';

/// Where one call is in its life.
///
/// `recording` and `uploading` are folded into [listening] and [thinking]:
/// they are phases of one state machine step, not things the screen shows
/// differently (the web keeps them separate because its machine is the only
/// state owner; here the controller is).
enum CallState {
  /// Not started yet.
  idle,

  /// The mic is open (or would be) and the turn detector is listening.
  listening,

  /// An utterance is uploaded and the daemon is working on it, or a prompt
  /// is being shown while the turn is parked.
  thinking,

  /// Asuna's reply is shown and, when it has a clip, playing.
  speaking,

  /// Tier 2 needs full mode: the call waits on the elevation row.
  pausedElevation,

  /// The last operation failed; the screen offers Retry.
  error,

  /// The call is over; the screen closes.
  ended,
}

/// The prompt a call is parked on, if any.
sealed class CallPrompt {
  const CallPrompt();
}

/// The model asked a question and the turn waits for the answer.
final class CallQuestionPrompt extends CallPrompt {
  const CallQuestionPrompt({required this.requestId, required this.questions});

  final String requestId;
  final List<QuestionField> questions;
}

/// A tool call needs permission before the turn can continue.
final class CallPermissionPrompt extends CallPrompt {
  const CallPermissionPrompt({
    required this.requestId,
    required this.permission,
    required this.patterns,
    this.command,
  });

  final String requestId;
  final String permission;
  final List<String> patterns;
  final String? command;
}

/// A destructive action waits for confirm/reject.
final class CallConfirmPrompt extends CallPrompt {
  const CallConfirmPrompt({required this.text, this.action});

  final String text;
  final String? action;
}

/// One call's state machine: recording, turn detection, API calls, prompt
/// state and the avatar page's messages - no widgets.
///
/// It mirrors the web call (ui/asuna-companion.js, `createCallMachine`):
/// the tier is pinned at [start] and never changes, a 403 pauses for
/// elevation instead of switching tier, a 401 ends the call and re-locks the
/// session, speaking blocks listening, and hang-up interrupts only a turn
/// that is actually running. The platform edges are injected
/// ([VoiceRecorder], [CallAvatar], [ClipPlayer], [ApiClient]) so the whole
/// machine is tested without a device.
class CallController extends ChangeNotifier {
  CallController({
    required this._api,
    required this._auth,
    required this._chat,
    required this._recorder,
    required this._avatar,
    required this._fallbackPlayer,
    this._sampleInterval = const Duration(milliseconds: 50),
    CallBackgroundService? backgroundService,
    ReplyNotifier? notifier,
    bool Function()? isVisible,
  }) : _backgroundService =
           backgroundService ?? const UnavailableCallBackgroundService(),
       _notifier = notifier ?? const _SilentReplyNotifier(),
       _isVisible = isVisible ?? _alwaysVisible;

  final ApiClient _api;
  final AuthController _auth;
  final ChatController _chat;
  final VoiceRecorder _recorder;
  final CallAvatar _avatar;
  final ClipPlayer _fallbackPlayer;
  final Duration _sampleInterval;

  /// Raises a local notification for replies and prompts that land while the
  /// app is not in front.
  final ReplyNotifier _notifier;

  /// Whether the call UI is actually visible to the user.
  final bool Function() _isVisible;

  /// The Android foreground service, when the platform has one: while it
  /// runs, backgrounding the app does not pause the call's microphone.
  final CallBackgroundService _backgroundService;

  /// Whether the foreground service is actually running for this call.
  bool _serviceActive = false;

  /// Whether the app is in the background (paused/hidden).
  bool _backgrounded = false;

  StreamSubscription<void>? _hangUpSub;

  CallState _state = CallState.idle;
  int _tier = 1;
  CallPrompt? _prompt;
  String? _lastTranscript;
  String? _lastReply;
  String? _lastError;
  String? _lastUserText;
  bool _muted = false;

  /// Why the call ended, kept for the ended card; null while it runs.
  String? _endReason;

  final Uuid _uuid = const Uuid();

  /// The id shared by every turn of this call (sent as the multipart
  /// `call_id` so the daemon groups the call in the vault).
  String? _callId;

  /// The one chat entry that stands for this call, if one was created.
  String? _callEntryId;

  /// The call's turn detector: one per call, calibrated once from the room's
  /// noise at the start (the web keeps one detector per call too).
  final TurnDetector _detector = TurnDetector();

  /// Milliseconds of samples since the call started (the detector clock);
  /// monotonic across listening windows so calibration is never redone.
  int _sampleMs = 0;

  StreamSubscription<double>? _amplitudeSub;
  StreamSubscription<Map<String, dynamic>>? _avatarSub;
  bool _recording = false;

  /// Set while the platform's mic-permission dialog is up: that dialog
  /// backgrounds the activity, which must not read as the user leaving.
  bool _requestingMic = false;

  /// The in-flight turn request, so hang-up can abort it.
  CancelToken? _cancel;

  bool _avatarReady = false;
  bool _avatarFailed = false;

  /// The avatar's own emote vocabulary, from its `ready` message.
  List<String> _emotes = const [];
  ({String id, String clip})? _pendingClip;
  int _clipSeq = 0;

  /// The latest event clip (greeting/farewell) and whether it still plays:
  /// a stale completion must not clear a newer clip's flag.
  int _eventClipSeq = 0;
  bool _eventClipPlaying = false;

  /// Whether the call's farewell clip was already sent: the end can run from
  /// hang-up, a 401 or dispose, and it must be said once, not restarted.
  bool _farewellPlayed = false;

  bool _disposed = false;

  /// The current state.
  CallState get state => _state;

  /// The tier this call was opened on; pinned for the call's whole life.
  int get tier => _tier;

  /// The prompt waiting for the user, if any.
  CallPrompt? get prompt => _prompt;

  /// The last speech transcript the daemon returned.
  String? get lastTranscript => _lastTranscript;

  /// The last spoken reply.
  String? get lastReply => _lastReply;

  /// The last error message, shown on the error card.
  String? get lastError => _lastError;

  /// Why the call ended (e.g. `hung up`, `audio focus lost`), shown on the
  /// ended card; null while the call runs.
  String? get endReason => _endReason;

  /// Whether the microphone is muted.
  bool get muted => _muted;

  /// Whether the avatar page completed its handshake.
  bool get avatarReady => _avatarReady;

  /// Whether the avatar page failed, so reply clips play through the app's
  /// own clip player instead.
  bool get avatarFailed => _avatarFailed;

  /// The emote names the avatar page announced in its `ready` message.
  ///
  /// The page owns its gesture vocabulary (ui/avatar/src/pure.js EMOTES), so
  /// the Emotes menu is built from this - never from a hard-coded copy that
  /// could drift from the bundle.
  List<String> get emotes => _emotes;

  // --- the call's public moves -------------------------------------------

  /// Begins the call on [tier], pinning it.
  ///
  /// Tier 2 without full mode parks on the elevation row first; the mic is
  /// only armed once elevation succeeds.
  Future<void> start({required int tier}) async {
    if (_state != CallState.idle || _disposed) return;
    _tier = tier;
    _callId = _uuid.v4();
    _callEntryId = _chat.startCallEntry(tier: tier, callId: _callId!);
    _avatarSub ??= _avatar.messages.listen(handleAvatarMessage);
    _playEventClip('greeting');
    _hangUpSub ??= _backgroundService.hangUpRequests.listen((_) {
      if (_state != CallState.ended) unawaited(hangUp());
    });
    // A running foreground service is what lets the mic (and the turn loop)
    // continue after the app is switched away; a refused start just means
    // the call falls back to pausing while backgrounded.
    try {
      _serviceActive = await _backgroundService.start();
    } catch (error) {
      debugPrint('[call] background service unavailable: $error');
      _serviceActive = false;
    }
    if (_disposed || _state == CallState.ended) {
      _stopService();
      return;
    }
    if (tier == 2 && !_auth.state.elevated) {
      _transition(CallState.pausedElevation);
      return;
    }
    await _arm();
  }

  /// Tries the elevation token and resumes the call on success.
  ///
  /// Returns whether the daemon accepted it; a rejected token leaves the call
  /// paused so the user can retry or cancel.
  Future<bool> elevate(String token) async {
    final ok = await _auth.elevate(token);
    if (_disposed) return ok;
    if (!ok) {
      _lastError = 'Elevation failed';
      _publish();
      return false;
    }
    _lastError = null;
    if (_state == CallState.pausedElevation) await _arm();
    return true;
  }

  /// Leaves the elevation row by ending the call.
  Future<void> cancelElevation() => hangUp();

  /// Re-arms listening after an error.
  Future<void> retry() async {
    if (_state != CallState.error) return;
    _lastError = null;
    await _arm();
  }

  /// Mutes or unmutes the mic; muting stops capture immediately.
  Future<void> toggleMute() async {
    _muted = !_muted;
    if (_muted) {
      if (_recording) {
        _recording = false;
        await _recorder.cancel();
      }
    } else if (_state == CallState.listening &&
        !_recording &&
        !_micBlocked) {
      await _startRecording();
    }
    _publish();
  }

  /// Answers a question prompt with one list of labels per field.
  Future<void> answerQuestion(List<List<String>> answers) async {
    final prompt = _prompt;
    if (prompt is! CallQuestionPrompt) return;
    await _postJson(Api.question, {
      'tier': _tier,
      'request_id': prompt.requestId,
      'answers': answers,
    });
  }

  /// Answers a permission prompt (`once`, `always` or `reject`).
  ///
  /// Tap-only by construction: nothing in the call turns voice into a
  /// permission answer.
  Future<void> answerPermission(String reply) async {
    final prompt = _prompt;
    if (prompt is! CallPermissionPrompt) return;
    await _postJson(Api.permission, {
      'tier': _tier,
      'request_id': prompt.requestId,
      'reply': reply,
    });
  }

  /// Confirms (re-runs the action) or rejects a confirm prompt.
  Future<void> confirm(bool yes) async {
    final prompt = _prompt;
    if (prompt is! CallConfirmPrompt) return;
    if (!yes) {
      _prompt = null;
      await _arm();
      return;
    }
    await _postJson(Api.text, {
      'message': prompt.action ?? _lastUserText,
      'tier': _tier,
      'confirm': true,
    });
  }

  /// Tapping the avatar stops the reply and listens again.
  Future<void> tap() async {
    if (_state != CallState.speaking) return;
    _avatar.stop();
    await _fallbackPlayer.stop();
    _pendingClip = null;
    await _arm();
  }

  /// Ends the call: stops the mic and playback, aborts the in-flight
  /// request, and interrupts the daemon only when a turn is running.
  ///
  /// [reason] is kept for the ended card and logged; the first reason wins,
  /// so a hang-up racing a 401 still says what happened first.
  /// The shape a reaction tag must have before it reaches a URL: the same
  /// lowercase-letters rule as the daemon's `GET /api/clip/tag/<tag>`.
  static final RegExp reactionTagPattern = RegExp(r'^[a-z]{3,24}$');

  /// Plays one emote on the avatar (the Emotes menu).
  ///
  /// The list came from the page itself ([emotes]); the page ignores an
  /// unknown name, so this can never break the call.
  void playEmote(String name) {
    if (_disposed || name.isEmpty) return;
    _avatar.emote(name);
  }

  /// Plays the reaction clip for [tag] now, through the clip player.
  ///
  /// This is the user's own choice (the Reactions menu), so the
  /// clip-reactions setting - which gates model-chosen reactions - does not
  /// apply. A tag is validated before it reaches the URL, and a failed clip
  /// is silence: a reaction never breaks the call.
  void playReaction(String tag) {
    if (_disposed || !reactionTagPattern.hasMatch(tag)) return;
    unawaited(
      _fallbackPlayer
          .playClip('/api/clip/tag/$tag')
          .catchError((Object _) {}),
    );
  }

  Future<void> hangUp({String reason = 'hung up'}) async {
    if (_state == CallState.ended || _disposed) return;
    _end(reason);
    final running = _state == CallState.thinking;
    _cancel?.cancel();
    _cancel = null;
    if (_recording) {
      _recording = false;
      await _recorder.cancel();
    }
    _avatar.stop();
    await _fallbackPlayer.stop();
    _pendingClip = null;
    _finalizeCallEntry();
    _stopService();
    _transition(CallState.ended);
    // Not awaited: the call is already over for the user, and an
    // unreachable daemon must not keep the screen open.
    if (running) unawaited(_interrupt());
  }

  /// One app lifecycle event, forwarded by the call screen.
  ///
  /// Switching away never ends a call. With the foreground service running
  /// nothing changes; without it the microphone pauses (Android blocks it in
  /// the background) and resumes when the app returns. `detached` is the
  /// task being removed: the call keeps its state and the service keeps it
  /// running, so it is a backgrounding, not a hang-up. `inactive` is
  /// transient (the mic permission dialog, the notification shade, a WebView
  /// taking focus) and ignored; loss of audio focus has its own path
  /// ([onAudioInterruption]).
  void onLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached) {
      onAppBackgrounded();
    } else if (state == AppLifecycleState.resumed) {
      onAppForegrounded();
    }
  }

  /// The app went to the background.
  ///
  /// The call, its chat entry and any playing audio stay; only the
  /// microphone is released, and only when no foreground service keeps it
  /// alive. A turn already in flight is untouched and finishes normally.
  void onAppBackgrounded() {
    if (_backgrounded) return;
    _backgrounded = true;
    if (_micBlocked && !_requestingMic && _recording) {
      _recording = false;
      _detector.resetUtterance();
      unawaited(_recorder.cancel());
    }
    _publish();
  }

  /// The app came back: listening resumes where it had paused.
  void onAppForegrounded() {
    if (!_backgrounded) return;
    _backgrounded = false;
    // An in-flight mic start (the permission dialog) finishes on its own.
    if (_requestingMic) return;
    if (_state == CallState.listening && !_recording && !_muted) {
      unawaited(_startRecording());
    }
    _publish();
  }

  /// Whether the microphone must stay closed: the app is backgrounded and no
  /// foreground service is keeping the call alive there.
  bool get _micBlocked => _backgrounded && !_serviceActive;

  /// Stops the foreground service, if this call started one.
  void _stopService() {
    if (!_serviceActive) return;
    _serviceActive = false;
    unawaited(_backgroundService.stop());
  }

  /// Audio focus was lost or an interruption arrived (a phone call, another
  /// app taking the audio session).
  ///
  /// The event says focus changed, not who changed it: the call's own clip
  /// playback and mic capture touch focus too. While one of the call's clips
  /// is playing the event is treated as our own audio and ignored - a
  /// greeting starting must never end the call it greets.
  void onAudioInterruption() {
    if (_ownAudioPlaying) {
      debugPrint('[call] interruption ignored: our own clip is playing');
      return;
    }
    unawaited(hangUp(reason: 'audio focus lost or interrupted'));
  }

  /// Whether the call itself is producing audio right now: one of its voice
  /// lines through the clip player, or a reply clip through the avatar.
  bool get _ownAudioPlaying => _eventClipPlaying || _pendingClip != null;

  /// Handles one decoded message from the avatar page.
  void handleAvatarMessage(Map<String, dynamic> message) {
    if (_disposed) return;
    switch (message['type']) {
      case 'ready':
        _avatarReady = true;
        final emotes = message['emotes'];
        if (emotes is List) {
          _emotes = [
            for (final name in emotes)
              if (name is String && name.isNotEmpty) name,
          ];
        }
        _avatar.setToken(_auth.state.token ?? '');
        _avatar.setState(_avatarStateFor(_state));
      case 'model-error':
      case 'page-error':
        // The page could not render; the call keeps working and the reply
        // clip plays through the app's own clip player instead.
        debugPrint(
          '[call/avatar] ${message['type']}: ${message['error'] ?? 'unknown'}',
        );
        _avatarFailed = true;
        _publish();
        final pending = _pendingClip;
        if (pending != null && _state == CallState.speaking) {
          _playFallback(pending.id);
        }
      case 'playback-ended':
        final pending = _pendingClip;
        if (pending == null || message['id'] != pending.id) return;
        _pendingClip = null;
        unawaited(_beginListening());
      case 'playback-error':
        final pending = _pendingClip;
        if (pending == null || message['id'] != pending.id) return;
        debugPrint('[call/avatar] playback failed: ${message['error']}');
        _playFallback(pending.id);
      case 'model-loaded':
        debugPrint('[call/avatar] model loaded');
        break;
    }
  }

  // --- listening ---------------------------------------------------------

  /// A listening window: mic on (unless muted).
  ///
  /// The detector is not rebuilt here: it is calibrated once per call from
  /// the room's noise, exactly like the web call. Replacing it per turn would
  /// spend the first 800 ms of every window deaf to speech - or, worse,
  /// calibrate the threshold on the user's voice if they speak immediately.
  Future<void> _arm() async {
    if (_disposed || _state == CallState.ended) return;
    _prompt = null;
    _transition(CallState.listening);
    if (_muted || _micBlocked) return;
    await _startRecording();
  }

  Future<void> _beginListening() async {
    if (_state == CallState.ended || _disposed) return;
    await _arm();
  }

  Future<void> _startRecording() async {
    if (_recording || _disposed || _micBlocked) return;
    _requestingMic = true;
    try {
      // The call's audio session owns focus; the recorder requesting it
      // again would interrupt that session from inside our own app.
      await _recorder.start(requestAudioFocus: false);
    } catch (error) {
      _requestingMic = false;
      _fail(error.toString());
      return;
    }
    _requestingMic = false;
    if (_disposed || _state == CallState.ended) {
      // The call ended while the platform was still opening the mic (the
      // permission dialog): capture may already have started, so release it
      // here instead of leaking a hot microphone.
      await _recorder.cancel();
      return;
    }
    if (_micBlocked) {
      // The app went to the background while the mic was opening and no
      // foreground service keeps it alive: release it instead of recording
      // where Android would block it anyway.
      await _recorder.cancel();
      return;
    }
    _recording = true;
    _amplitudeSub ??= _recorder
        .amplitudes(interval: _sampleInterval)
        .listen(_onAmplitude);
  }

  /// The detector clock: one fixed step per sample, exactly like the web's
  /// 50 ms poll. Deterministic beats wall-clock drift across start/stop.
  void _onAmplitude(double rms) {
    if (_disposed || !_recording || _state != CallState.listening) return;
    _sampleMs += _sampleInterval.inMilliseconds;
    final event = _detector.push(tMs: _sampleMs, rms: rms);
    switch (event) {
      case null:
        break;
      case TurnCalibrated():
        // The threshold is internal; nothing to do.
        break;
      case TurnSpeechStart():
        // Recording already started at arm time.
        break;
      case TurnSpeechEnd():
        unawaited(_finishUtterance());
      case TurnDiscarded():
        unawaited(_discardUtterance());
    }
  }

  Future<void> _finishUtterance() async {
    _recording = false;
    final path = await _recorder.stop();
    if (_disposed || _state != CallState.listening) return;
    if (path == null) {
      _fail('Nothing was recorded.');
      return;
    }
    await _upload(path);
  }

  Future<void> _discardUtterance() async {
    _recording = false;
    await _recorder.cancel();
    if (_disposed) return;
    await _arm();
  }

  // --- talking to the daemon ----------------------------------------------

  Future<void> _upload(String path) async {
    _transition(CallState.thinking);
    final cancel = CancelToken();
    _cancel = cancel;
    try {
      final form = FormData.fromMap({
        'audio': await MultipartFile.fromFile(path, filename: p.basename(path)),
        'tier': '$_tier',
        'call_id': ?_callId,
      });
      final body = await _api.postMultipart(
        Api.voice,
        form,
        receiveTimeout: ApiClient.turnTimeout,
        cancelToken: cancel,
      );
      if (!identical(_cancel, cancel)) return; // hung up meanwhile
      _cancel = null;
      _handlePayload(body, fromVoice: true);
    } on ApiException catch (error) {
      if (!identical(_cancel, cancel)) return; // hung up meanwhile
      _cancel = null;
      _onTurnError(error);
    } on FileSystemException {
      // MultipartFile.fromFile reads the recording from disk: if it vanished
      // or is unreadable that is not an ApiException, and left uncaught it
      // would strand the call in thinking forever.
      if (!identical(_cancel, cancel)) return; // hung up meanwhile
      _cancel = null;
      _fail('Could not read the recording.');
    }
  }

  /// Sends a prompt answer or a confirm and routes the daemon's answer.
  Future<void> _postJson(String path, Map<String, dynamic> body) async {
    final cancel = CancelToken();
    _cancel = cancel;
    try {
      final response = await _api.postJson(
        path,
        body: body,
        receiveTimeout: ApiClient.turnTimeout,
        cancelToken: cancel,
      );
      if (!identical(_cancel, cancel)) return; // hung up meanwhile
      _cancel = null;
      _handlePayload(response, fromVoice: false);
    } on ApiException catch (error) {
      if (!identical(_cancel, cancel)) return; // hung up meanwhile
      _cancel = null;
      _onTurnError(error);
    }
  }

  /// The one place a daemon payload is routed, whether it came from a voice
  /// upload or from a prompt answer.
  void _handlePayload(Map<String, dynamic> body, {required bool fromVoice}) {
    if (_disposed || _state == CallState.ended) return;

    if (body['blank'] == true) {
      // Nothing was heard: not a turn. Nothing lands in the chat, nothing is
      // spoken - the mic just opens again.
      _prompt = null;
      unawaited(_arm());
      return;
    }

    final transcript = body['transcript'];
    if (transcript is String) _lastTranscript = transcript;

    if (fromVoice) {
      // The user's side lands in the call entry exactly once, as soon as the
      // upload succeeded.
      final text = transcript is String && transcript.isNotEmpty
          ? transcript
          : 'Voice message';
      _lastUserText = text;
      _appendCallLine(MessageRole.user, text);
    }

    switch (parseTurnOutcome(body)) {
      case TurnQuestion(:final requestId, :final questions):
        final prompt = CallQuestionPrompt(
          requestId: requestId,
          questions: questions,
        );
        _prompt = prompt;
        _transition(CallState.thinking);
        unawaited(_notifyPrompt(prompt));
      case TurnPermission(
        :final requestId,
        :final permission,
        :final patterns,
        :final command,
      ):
        final prompt = CallPermissionPrompt(
          requestId: requestId,
          permission: permission,
          patterns: patterns,
          command: command,
        );
        _prompt = prompt;
        _transition(CallState.thinking);
        unawaited(_notifyPrompt(prompt));
      case TurnConfirm(:final text, :final action):
        final prompt = CallConfirmPrompt(text: text, action: action);
        _prompt = prompt;
        _transition(CallState.thinking);
        unawaited(_notifyPrompt(prompt));
      case TurnReply(:final text, :final clip):
        _finishReply(text, clip);
      case TurnInterrupted(:final text):
        _finishReply(text, null, interrupted: true);
      case TurnBlank():
        // Already handled before parsing (the `blank` check above); this
        // keeps the switch exhaustive and re-arms if it ever slips through.
        _prompt = null;
        unawaited(_arm());
    }
  }

  void _finishReply(String text, String? clip, {bool interrupted = false}) {
    _prompt = null;
    _lastReply = text;
    if (text.isNotEmpty || interrupted) {
      _appendCallLine(MessageRole.assistant, text, interrupted: interrupted);
    }
    // The screen shows the reply while it is visible; in the background (the
    // foreground service keeps the call running) the notification is the only
    // way to see it.
    if (text.trim().isNotEmpty && !_isVisible()) {
      unawaited(_notifier.notifyReply(text, tier: _tier));
    }
    _speakClip(clip);
  }

  /// Notifies about a prompt the call is parked on, with an action hint.
  Future<void> _notifyPrompt(CallPrompt prompt) {
    if (_isVisible()) return Future.value();
    final (text, hint) = switch (prompt) {
      CallQuestionPrompt(:final questions) => (
        questions.isEmpty ? 'Asuna has a question' : questions.first.question,
        'Open Asuna to answer',
      ),
      CallPermissionPrompt(:final permission, :final command) => (
        command == null || command.isEmpty
            ? 'Asuna needs permission: $permission'
            : 'Asuna needs permission: $permission · $command',
        'Open Asuna to allow or reject',
      ),
      CallConfirmPrompt(:final text) => (
        text.isEmpty ? 'Asuna needs confirmation' : text,
        'Open Asuna to confirm or cancel',
      ),
    };
    return _notifier.notifyPrompt(text, hint: hint);
  }

  /// Adds one line to this call's chat entry, when the call has one.
  void _appendCallLine(
    MessageRole role,
    String text, {
    bool interrupted = false,
  }) {
    final entryId = _callEntryId;
    if (entryId == null) return;
    _chat.appendCallLine(
      entryId,
      role: role,
      text: text,
      interrupted: interrupted,
    );
  }

  /// Settles the call's chat entry: stamped with its end, or dropped when the
  /// call produced no line at all.
  void _finalizeCallEntry() {
    final entryId = _callEntryId;
    if (entryId == null) return;
    _callEntryId = null;
    _chat.finishCallEntry(entryId);
  }

  void _onTurnError(ApiException error) {
    if (_disposed) return;
    if (error.statusCode == 401) {
      // The session is gone: end the call (no interrupt - the turn already
      // failed) and let auth surface the gate again.
      _end('session expired');
      _finalizeCallEntry();
      _stopService();
      _transition(CallState.ended);
      _auth.handleUnauthorized();
      return;
    }
    if (error.statusCode == 403 && _tier == 2) {
      // Elevation expired: pause, never fall back to Tier 1.
      _prompt = null;
      _transition(CallState.pausedElevation);
      return;
    }
    _fail(error.message);
  }

  Future<void> _interrupt() async {
    try {
      await _api.postJson(Api.interrupt, body: {'tier': _tier});
    } on ApiException {
      // The call is already over; a failed interrupt changes nothing.
    }
  }

  // --- speaking -----------------------------------------------------------

  /// Plays one of the call's own voice lines - the greeting when it opens,
  /// the farewell when it closes. Fire and forget: the call loop never waits
  /// on audio, and a failed clip is silence, not a call failure.
  void _playEventClip(String tag) {
    final seq = ++_eventClipSeq;
    _eventClipPlaying = true;
    unawaited(
      _fallbackPlayer
          .playClip('/api/clip/tag/$tag')
          .catchError((Object _) {})
          .whenComplete(() {
            if (seq == _eventClipSeq) _eventClipPlaying = false;
          }),
    );
  }

  /// The farewell is the call's last sound, said once whichever path ends
  /// the call (hang-up, 401, dispose).
  void _playFarewell() {
    if (_farewellPlayed) return;
    _farewellPlayed = true;
    _playEventClip('bye');
  }

  /// Shows the reply (the screen reads [lastReply]) and plays its clip.
  ///
  /// No synthesized speech exists any more: a reply with a clip stays in
  /// [CallState.speaking] until the clip ends (or the user taps it); a reply
  /// without one re-arms the mic immediately.
  void _speakClip(String? clip) {
    _transition(CallState.speaking);
    if (clip == null || clip.isEmpty) {
      unawaited(_beginListening());
      return;
    }
    final id = 'call-${++_clipSeq}';
    _pendingClip = (id: id, clip: clip);
    if (_avatarReady && !_avatarFailed) {
      _avatar.play(clip, id);
    } else {
      _playFallback(id);
    }
  }

  /// Plays the reply clip with the app's own player when the avatar cannot.
  void _playFallback(String id) {
    final pending = _pendingClip;
    if (pending == null || pending.id != id) return;
    unawaited(
      _fallbackPlayer
          .playClip(pending.clip)
          .catchError((Object _) {})
          .whenComplete(() {
            if (_disposed || _state == CallState.ended) return;
            if (_pendingClip?.id != id) return;
            _pendingClip = null;
            unawaited(_beginListening());
          }),
    );
  }

  // --- state plumbing -----------------------------------------------------

  /// The page's expression state for one call state.
  static String _avatarStateFor(CallState state) => switch (state) {
    CallState.listening => 'listening',
    CallState.thinking => 'thinking',
    CallState.speaking => 'speaking',
    CallState.idle ||
    CallState.pausedElevation ||
    CallState.error ||
    CallState.ended => 'idle',
  };

  void _transition(CallState next) {
    if (next == CallState.ended) _playFarewell();
    _state = next;
    if (_avatarReady && !_avatarFailed) {
      _avatar.setState(_avatarStateFor(next));
    }
    _publish();
  }

  void _fail(String message) {
    _lastError = message;
    _transition(CallState.error);
  }

  /// Records and logs why the call ended; the first reason wins so a hang-up
  /// racing a 401 still reports what actually happened first.
  void _end(String reason) {
    if (_endReason != null) return;
    _endReason = reason;
    debugPrint('[call] ended: $reason');
  }

  void _publish() {
    if (!_disposed) notifyListeners();
  }

  static bool _alwaysVisible() => true;

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    // Behave like a hang-up: a disposed controller must not leave the mic
    // recording, the speaker playing, the chat entry open or the daemon
    // working on a turn.
    _finalizeCallEntry();
    final running = _state == CallState.thinking;
    _state = CallState.ended;
    _stopService();
    unawaited(_hangUpSub?.cancel());
    _cancel?.cancel();
    _cancel = null;
    if (_recording) {
      _recording = false;
      unawaited(_recorder.cancel());
    }
    if (!_farewellPlayed) {
      // Stop whatever was playing, then leave the farewell as the last sound.
      unawaited(_fallbackPlayer.stop());
      _playFarewell();
    }
    unawaited(_amplitudeSub?.cancel());
    unawaited(_avatarSub?.cancel());
    if (running) unawaited(_interrupt());
    super.dispose();
  }
}

/// The default notifier for a call built without one (tests, previews).
class _SilentReplyNotifier implements ReplyNotifier {
  const _SilentReplyNotifier();

  @override
  Future<void> notifyReply(String text, {int tier = 1}) async {}

  @override
  Future<void> notifyPrompt(String text, {required String hint}) async {}
}
