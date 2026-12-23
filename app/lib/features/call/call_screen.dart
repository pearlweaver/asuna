import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:asuna/core/auth/auth_controller.dart';
import 'package:asuna/core/providers.dart';
import 'package:asuna/core/settings/settings_repository.dart';
import 'package:asuna/features/chat/chat_screen.dart';
import 'package:asuna/features/chat/widgets/prompt_window.dart';
import 'package:asuna/ui/layout/shell_controller.dart';
import 'package:asuna/ui/theme/sao_theme.dart';
import 'package:asuna/ui/widgets/panel.dart';
import 'package:asuna/ui/widgets/section_label.dart';
import 'package:asuna/ui/widgets/tier_badge.dart';

import 'avatar_webview.dart';
import 'call_controller.dart';
import 'call_menus.dart';
import 'call_platform.dart';
import 'reactions.dart';
import 'overlay/call_overlay_channel.dart';
import 'overlay/call_overlay_host.dart';
import 'overlay/call_overlay_permission_card.dart';
import 'overlay/call_overlay_projection.dart';
import 'overlay/call_overlay_window.dart';

/// The full-screen call: the avatar WebView over the SAO canvas, the state
/// line, captions, prompt cards and the call controls.
///
/// Presentation only: [CallController] owns the machine. The screen wires the
/// platform edges (mic, avatar, wake lock, audio session, lifecycle) and, for
/// a real call, starts the controller on the tier the chat is on.
class CallScreen extends ConsumerStatefulWidget {
  const CallScreen({super.key, this.controller, this.avatar});

  /// Injected state machine for tests; the real one is built from providers
  /// and started on [selectedTierProvider].
  final CallController? controller;

  /// Injected avatar host for tests; on Android the WebView host is created
  /// otherwise.
  final CallAvatar? avatar;

  @override
  ConsumerState<CallScreen> createState() => _CallScreenState();
}

class _CallScreenState extends ConsumerState<CallScreen>
    with WidgetsBindingObserver {
  late final CallController _call;

  /// Whether this screen built the controller (and must dispose it).
  late final bool _ownsCall;

  WebViewAvatar? _webAvatar;
  CallPlatform? _platform;
  StreamSubscription<void>? _interruptions;
  bool _platformStarted = false;

  /// The Android floating bubble, when this platform has one. It is shown
  /// for the whole call (also while the app is in front) so that switching
  /// away never has to start it from the background.
  CallOverlayWindow? _overlayWindow;
  bool _overlayPermission = false;
  bool _overlayShown = false;

  /// The call-to-bubble bridge, alive while the bubble is shown.
  CallOverlayHost? _overlayHost;

  final TextEditingController _elevationToken = TextEditingController();

  /// The reply the user already dismissed (tapped away or superseded by the
  /// next turn): the popup never shows it again.
  String? _dismissedReply;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);

    final injected = widget.controller;
    _ownsCall = injected == null;
    if (injected != null) {
      _call = injected;
    } else {
      final avatar = widget.avatar ?? _createAvatar();
      _call = CallController(
        api: ref.read(apiClientProvider),
        auth: ref.read(authControllerProvider),
        chat: ref.read(chatControllerProvider),
        recorder: ref.read(voiceRecorderProvider),
        avatar: avatar,
        fallbackPlayer: ref.read(clipPlayerProvider),
        backgroundService: ref.read(callBackgroundServiceProvider),
        notifier: ref.read(replyNotifierProvider),
        // The root tracks the app's lifecycle even while this route is open;
        // the foreground service keeps the call running in the background.
        isVisible: () => ref.read(appResumedProvider),
      );
      final platform = ref.read(callPlatformProvider);
      _platform = platform;
      _overlayWindow = ref.read(callOverlayWindowProvider);
      unawaited(platform.acquireWakeLock());
      _platformStarted = true;
      _interruptions = platform.interruptions.listen(
        (_) => _call.onAudioInterruption(),
      );
      unawaited(_beginCall(ref.read(selectedTierProvider)));
      unawaited(_prepareOverlay());
    }
    _call.addListener(_onCallChanged);
  }

  /// Starts the call once its audio session is configured and active: the
  /// greeting clip and the microphone must join the call's session instead of
  /// racing it for focus.
  Future<void> _beginCall(int tier) async {
    final platform = _platform;
    await platform?.beginAudioSession();
    if (!mounted) {
      // The route closed while the session was coming up: release it.
      await platform?.endAudioSession();
      return;
    }
    await _call.start(tier: tier);
    await _showOverlay();
  }

  // --- the floating bubble --------------------------------------------------

  /// Checks the overlay permission and, when it is already granted, shows the
  /// bubble. Called at call start and again whenever the app resumes: the
  /// user may have granted it in Android's settings meanwhile.
  Future<void> _prepareOverlay() async {
    final window = _overlayWindow;
    if (window == null || !window.isSupported) return;
    final granted = await window.hasPermission();
    if (!mounted) return;
    setState(() => _overlayPermission = granted);
    if (granted) await _showOverlay();
  }

  /// Shows the bubble, but only during an active call.
  Future<void> _showOverlay() async {
    if (_overlayShown) return;
    final window = _overlayWindow;
    if (window == null || !window.isSupported) return;
    if (!_overlayPermission) return;
    final state = _call.state;
    if (state == CallState.idle || state == CallState.ended) return;
    _overlayShown = true;
    await window.show();
    _startOverlayHost();
  }

  /// Connects the bubble to the call: one isolate-port channel, the call as
  /// the single source of truth, commands applied through the controller.
  void _startOverlayHost() {
    if (_overlayHost != null) return;
    _overlayHost = CallOverlayHost(
      channel: IsolateOverlayChannel.openHost(),
      call: _call,
      snapshot: () => CallOverlaySnapshot(
        phase: callOverlayPhaseFor(_call.state),
        muted: _call.muted,
        reply: _call.lastReply,
        error: _call.lastError,
      ),
      onToggleMute: _call.toggleMute,
      onOpenApp: () =>
          _overlayWindow?.bringAppToFront() ?? Future<void>.value(),
      session: '${DateTime.now().microsecondsSinceEpoch}',
    )..start();
  }

  /// The ENABLE button: explains nothing itself (the card does) and goes
  /// straight to Android's "display over other apps" page.
  Future<void> _enableOverlay() async {
    final window = _overlayWindow;
    if (window == null) return;
    final granted = await window.requestPermission();
    if (!mounted) return;
    setState(() => _overlayPermission = granted);
    if (granted) await _showOverlay();
  }

  /// Removes the bubble; used on hang-up, call end and route dispose.
  Future<void> _closeOverlay() async {
    if (!_overlayShown) return;
    _overlayShown = false;
    final host = _overlayHost;
    _overlayHost = null;
    host?.stop();
    await _overlayWindow?.close();
  }

  /// The live avatar host: a WebView on Android, a no-op elsewhere.
  CallAvatar _createAvatar() {
    if (WebViewAvatar.isSupported) {
      final avatar = WebViewAvatar();
      _webAvatar = avatar;
      return avatar;
    }
    return const UnsupportedCallAvatar();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _call.removeListener(_onCallChanged);
    unawaited(_closeOverlay());
    if (_ownsCall) {
      _call.dispose();
      _releasePlatform();
      unawaited(_interruptions?.cancel());
      _webAvatar?.dispose();
    }
    _elevationToken.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // The controller owns the rule: switching away never ends a call. With
    // the Android foreground service running it keeps listening; without it
    // the mic pauses and resumes on return. `inactive` is what Android
    // reports for the mic permission dialog, the notification shade or a
    // WebView taking focus - transient events, not the user leaving.
    _call.onLifecycleState(state);
    // Back from Android's overlay settings: the permission may have changed.
    if (state == AppLifecycleState.resumed && !_overlayPermission) {
      unawaited(_prepareOverlay());
    }
  }

  void _onCallChanged() {
    final reply = _call.lastReply;
    // A new turn starts: its reply replaces the popup, so the old one goes.
    if (_call.state == CallState.thinking && reply != null) {
      _dismissedReply = reply;
    }
    if (_call.state == CallState.ended) {
      unawaited(_closeOverlay());
      _releasePlatform();
    }
  }

  void _releasePlatform() {
    if (!_platformStarted) return;
    _platformStarted = false;
    final platform = _platform;
    if (platform == null) return;
    unawaited(platform.releaseWakeLock());
    unawaited(platform.endAudioSession());
  }

  // --- build ----------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    return Material(
      type: MaterialType.transparency,
      child: ColoredBox(
        color: context.sao.canvas,
        child: SafeArea(
          child: ListenableBuilder(
            listenable: _call,
            builder: (context, _) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _header(),
                  Expanded(child: _stage()),
                  _promptArea(),
                  _overlayBanner(),
                  _controls(),
                ],
              );
            },
          ),
        ),
      ),
    );
  }

  Widget _header() {
    final sao = context.sao;
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: sao.hairline)),
      ),
      child: Row(
        children: [
          const SaoSectionLabel('Call'),
          const SizedBox(width: 8),
          TierBadge(tier: _call.tier),
          const SizedBox(width: 6),
          Text(
            _call.tier == 2 ? 'Tier 2 - Full Mode' : 'Tier 1',
            key: const ValueKey('call-tier'),
            style: TextStyle(
              fontFamily: 'SAOUI',
              fontSize: 9,
              letterSpacing: 1,
              color: sao.muted,
            ),
          ),
          const Spacer(),
          if (_call.muted)
            Text(
              'MUTED',
              style: TextStyle(
                fontFamily: 'SAOUI',
                fontSize: 9,
                letterSpacing: 1,
                color: sao.danger,
              ),
            ),
        ],
      ),
    );
  }

  Widget _stage() {
    final sao = context.sao;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 12, 12, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: Container(
              decoration: BoxDecoration(
                color: sao.panel,
                border: Border.all(color: sao.hairline),
              ),
              clipBehavior: Clip.antiAlias,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  _avatarView(),
                  // The WebView consumes its own taps, so the "tap her to
                  // stop" target is an explicit overlay while she speaks.
                  if (_call.state == CallState.speaking)
                    GestureDetector(
                      key: const ValueKey('call-stage'),
                      behavior: HitTestBehavior.opaque,
                      onTap: () => unawaited(_call.tap()),
                      child: Align(
                        alignment: Alignment.bottomCenter,
                        child: Padding(
                          padding: const EdgeInsets.all(10),
                          child: Text(
                            'TAP TO STOP',
                            style: TextStyle(
                              fontFamily: 'SAOUI',
                              fontSize: 9,
                              letterSpacing: 2,
                              color: sao.muted,
                            ),
                          ),
                        ),
                      ),
                    ),
                  // Above the stop target: tapping the popup dismisses it and,
                  // while she speaks, stops the clip in the same tap.
                  if (_replyToShow != null) _replyPopup(_replyToShow!),
                ],
              ),
            ),
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Container(
                width: 7,
                height: 7,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: _stateColor(_call.state, sao),
                ),
              ),
              const SizedBox(width: 8),
              Text(
                _stateLabel(_call.state),
                key: const ValueKey('call-state'),
                style: TextStyle(
                  fontFamily: 'SAOUI',
                  fontSize: 11,
                  letterSpacing: 2,
                  color: sao.text,
                ),
              ),
            ],
          ),
          if (_call.lastTranscript != null) ...[
            const SizedBox(height: 6),
            Text(
              'YOU  ${_call.lastTranscript}',
              key: const ValueKey('call-caption'),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontFamily: 'SAOUI',
                fontSize: 11,
                height: 1.3,
                color: sao.muted,
              ),
            ),
          ],
        ],
      ),
    );
  }

  /// The reply the popup should show: the latest one, until it is dismissed
  /// or the next turn takes it away.
  String? get _replyToShow {
    final reply = _call.lastReply;
    if (reply == null || reply.isEmpty) return null;
    if (reply == _dismissedReply) return null;
    if (_call.state == CallState.thinking) return null;
    return reply;
  }

  /// The reply bubble over the avatar stage.
  ///
  /// Anchored to the bottom centre of the stage (her head and torso stay
  /// clear), fitted to the text and capped at 30% of the screen height with
  /// its own scroll, so even a long reply stays a readable bubble.
  Widget _replyPopup(String reply) {
    final sao = context.sao;
    return LayoutBuilder(
      builder: (context, constraints) {
        final maxWidth = math.min(560.0, constraints.maxWidth * 0.86);
        final maxHeight = MediaQuery.sizeOf(context).height * 0.30;
        return Align(
          alignment: Alignment.bottomCenter,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(10, 0, 10, 12),
            child: GestureDetector(
              key: const ValueKey('call-reply-popup'),
              behavior: HitTestBehavior.opaque,
              onTap: () {
                setState(() => _dismissedReply = reply);
                if (_call.state == CallState.speaking) {
                  unawaited(_call.tap());
                }
              },
              child: ConstrainedBox(
                key: const ValueKey('call-reply-popup-box'),
                constraints: BoxConstraints(
                  maxWidth: maxWidth,
                  maxHeight: maxHeight,
                ),
                child: SaoPanel(
                  padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
                  child: SingleChildScrollView(
                    key: const ValueKey('call-reply-scroll'),
                    child: Text(
                      reply,
                      style: TextStyle(
                        fontFamily: 'SAOUI',
                        fontSize: 13,
                        height: 1.4,
                        color: sao.text,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _avatarView() {
    if (_call.avatarFailed) return const _AvatarFallback();
    final webAvatar = _webAvatar;
    if (webAvatar == null) {
      return Center(
        child: Text(
          'ASUNA',
          style: TextStyle(
            fontFamily: 'SAOUIWelcome',
            fontSize: 28,
            letterSpacing: 8,
            color: context.sao.muted,
          ),
        ),
      );
    }
    return AvatarWebView(
      avatar: webAvatar,
      serverUrl: ref.read(settingsRepositoryProvider).current.serverUrl,
    );
  }

  Widget _promptArea() {
    if (_call.state == CallState.ended) return _endedCard();
    final prompt = _call.prompt;
    if (prompt != null) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
        child: SaoPanel(
          key: const ValueKey('call-prompt'),
          child: switch (prompt) {
            CallQuestionPrompt(:final questions) => QuestionPromptBody(
              questions: questions,
              onAnswer: (answers) => unawaited(_call.answerQuestion(answers)),
            ),
            CallPermissionPrompt(:final permission, :final patterns, :final command) =>
              PermissionPromptBody(
                permission: permission,
                patterns: patterns,
                command: command,
                onAnswer: (reply) => unawaited(_call.answerPermission(reply)),
              ),
            CallConfirmPrompt(:final text, :final action) => Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 12,
              children: [
                ConfirmPromptBody(text: text, action: action),
                Row(
                  children: [
                    Expanded(
                      child: _CallAction(
                        actionKey: const ValueKey('call-confirm-yes'),
                        label: 'CONFIRM',
                        color: context.sao.selectionText,
                        onTap: () => unawaited(_call.confirm(true)),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: _CallAction(
                        actionKey: const ValueKey('call-confirm-no'),
                        label: 'REJECT',
                        color: context.sao.danger,
                        onTap: () => unawaited(_call.confirm(false)),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          },
        ),
      );
    }
    if (_call.state == CallState.pausedElevation) return _elevationRow();
    if (_call.state == CallState.error) return _errorCard();
    return const SizedBox.shrink();
  }

  Widget _elevationRow() {
    final sao = context.sao;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
      child: SaoPanel(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 8,
          children: [
            const SaoSectionLabel('Full Mode required'),
            TextField(
              key: const ValueKey('call-elevate-input'),
              controller: _elevationToken,
              obscureText: true,
              style: TextStyle(fontFamily: 'SAOUI', color: sao.text),
              decoration: const InputDecoration(
                hintText: 'Elevation token to unlock Full Mode',
              ),
            ),
            if (_call.lastError != null)
              Text(
                _call.lastError!,
                style: TextStyle(
                  fontFamily: 'SAOUI',
                  fontSize: 11,
                  color: sao.danger,
                ),
              ),
            Row(
              children: [
                Expanded(
                  child: _CallAction(
                    actionKey: const ValueKey('call-elevate-submit'),
                    label: 'ACTIVATE',
                    color: sao.selectionText,
                    onTap: () {
                      final token = _elevationToken.text.trim();
                      if (token.isEmpty) return;
                      unawaited(_call.elevate(token));
                    },
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: _CallAction(
                    actionKey: const ValueKey('call-elevate-cancel'),
                    label: 'CANCEL',
                    color: sao.muted,
                    onTap: () => unawaited(_call.cancelElevation()),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _errorCard() {
    final sao = context.sao;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
      child: SaoPanel(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 10,
          children: [
            const SaoSectionLabel('Call error'),
            Text(
              _call.lastError ?? 'Something went wrong.',
              key: const ValueKey('call-error'),
              style: TextStyle(
                fontFamily: 'SAOUI',
                fontSize: 12,
                color: sao.text,
              ),
            ),
            Row(
              children: [
                Expanded(
                  child: _CallAction(
                    actionKey: const ValueKey('call-retry'),
                    label: 'RETRY',
                    color: sao.selectionText,
                    onTap: () => unawaited(_call.retry()),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: _CallAction(
                    actionKey: const ValueKey('call-error-hangup'),
                    label: 'HANG UP',
                    color: sao.danger,
                    onTap: () => unawaited(_call.hangUp()),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  /// The ended state stays on screen with the reason, instead of popping
  /// silently: "why did the call close" is exactly what was invisible before.
  Widget _endedCard() {
    final sao = context.sao;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
      child: SaoPanel(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 8,
          children: [
            const SaoSectionLabel('Call ended'),
            Text(
              _call.endReason ?? 'The call ended.',
              key: const ValueKey('call-end-reason'),
              style: TextStyle(
                fontFamily: 'SAOUI',
                fontSize: 12,
                color: sao.text,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _overlayBanner() {
    final window = _overlayWindow;
    if (window == null || !window.isSupported) return const SizedBox.shrink();
    if (_overlayPermission || _call.state == CallState.ended) {
      return const SizedBox.shrink();
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
      child: CallOverlayPermissionCard(onEnable: _enableOverlay),
    );
  }

  Widget _controls() {
    final sao = context.sao;
    if (_call.state == CallState.ended) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
        child: _CallAction(
          actionKey: const ValueKey('call-close'),
          label: 'CLOSE',
          color: sao.muted,
          onTap: () => Navigator.of(context).maybePop(),
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        spacing: 8,
        children: [
          Row(
            children: [
              Expanded(
                child: _CallAction(
                  actionKey: const ValueKey('call-emotes'),
                  label: 'EMOTES',
                  color: sao.muted,
                  onTap: () => unawaited(_openEmotes()),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: _CallAction(
                  actionKey: const ValueKey('call-reactions'),
                  label: 'REACTIONS',
                  color: sao.muted,
                  onTap: () => unawaited(_openReactions()),
                ),
              ),
            ],
          ),
          Row(
            children: [
              Expanded(
                child: _CallAction(
                  actionKey: const ValueKey('call-mute'),
                  label: 'MUTE',
                  color: _call.muted ? sao.danger : sao.muted,
                  onTap: () => unawaited(_call.toggleMute()),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: _CallAction(
                  actionKey: const ValueKey('call-hangup'),
                  label: 'HANG UP',
                  color: sao.danger,
                  onTap: () => unawaited(_call.hangUp()),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  /// The floating Emotes menu: the avatar page's own gesture list.
  Future<void> _openEmotes() async {
    final emotes = _call.emotes;
    await showCallMenu(
      context,
      title: 'Emotes',
      items: emotes,
      emptyLabel: 'No emotes - the avatar is not ready',
      onSelected: _call.playEmote,
    );
  }

  /// The floating Reactions menu: the daemon's tag vocabulary, fetched live.
  Future<void> _openReactions() async {
    List<String> tags;
    try {
      tags = await ref.read(reactionTagsProvider.future);
    } catch (_) {
      tags = const [];
    }
    if (!mounted) return;
    await showCallMenu(
      context,
      title: 'Reactions',
      items: tags,
      emptyLabel: 'Reactions unavailable - is the daemon reachable?',
      onSelected: _call.playReaction,
    );
  }

  /// The state line's copy, the web's labels in the SAO's caps.
  static String _stateLabel(CallState state) => switch (state) {
    CallState.idle => 'READY',
    CallState.listening => 'LISTENING',
    CallState.thinking => 'THINKING',
    CallState.speaking => 'SPEAKING',
    CallState.pausedElevation => 'PAUSED',
    CallState.error => 'ERROR',
    CallState.ended => 'ENDED',
  };

  static Color _stateColor(CallState state, SaoColors sao) => switch (state) {
    CallState.listening => sao.link,
    CallState.thinking || CallState.speaking => sao.selection,
    CallState.error || CallState.ended => sao.danger,
    CallState.idle || CallState.pausedElevation => sao.muted,
  };
}

/// The profile-image stand-in when the avatar page cannot render.
///
/// The call stays usable: the controller routes reply clips through the app's
/// own clip player once the page reports a failure.
class _AvatarFallback extends StatelessWidget {
  const _AvatarFallback();

  @override
  Widget build(BuildContext context) {
    final sao = context.sao;
    return ColoredBox(
      key: const ValueKey('call-avatar-fallback'),
      color: sao.panel,
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          spacing: 10,
          children: [
            Image.asset(
              'assets/icons/asuna_avatar.png',
              width: 120,
              height: 120,
              fit: BoxFit.contain,
            ),
            Text(
              'AVATAR UNAVAILABLE',
              style: TextStyle(
                fontFamily: 'SAOUI',
                fontSize: 9,
                letterSpacing: 2,
                color: sao.muted,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// A rectangular hairline action, the gate/prompt button look.
class _CallAction extends StatelessWidget {
  const _CallAction({
    required this.actionKey,
    required this.label,
    required this.color,
    required this.onTap,
  });

  final Key actionKey;
  final String label;
  final Color color;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      key: actionKey,
      onTap: onTap,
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
