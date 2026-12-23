import 'dart:async';

import 'package:flutter/material.dart';

import 'package:asuna/ui/theme/sao_theme.dart';

import 'call_overlay_bubble.dart';
import 'call_overlay_channel.dart';
import 'call_overlay_layout.dart';
import 'call_overlay_protocol.dart';
import 'call_overlay_view.dart';
import 'call_overlay_viewport.dart';

/// Boots the floating call bubble.
///
/// Runs in the second Flutter engine `flutter_overlay_window` creates, not in
/// the app's main isolate: it has no providers, no API client and no call
/// state of its own. Everything it shows arrives over the isolate-port
/// channel; everything the user presses goes back the same way. `main.dart`
/// exposes this as the `overlayMain` entry point the plugin starts.
void runCallOverlayApp() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const CallOverlayApp());
}

/// The bubble's root: SAO theming over a transparent surface (the Android
/// window behind it is translucent).
class CallOverlayApp extends StatelessWidget {
  const CallOverlayApp({
    super.key,
    this.channel,
    this.viewport,
    this.replyTtl = const Duration(seconds: 10),
  });

  /// Injected by tests; the real channel opens the view's isolate port.
  final CallOverlayChannel? channel;

  /// Injected by tests; the real viewport resizes the Android window.
  final OverlayViewport? viewport;

  /// How long a reply stays before it fades.
  final Duration replyTtl;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: Sao.dark,
      home: CallOverlayHome(
        channel: channel,
        viewport: viewport,
        replyTtl: replyTtl,
      ),
    );
  }
}

/// Listens to the call's pushes, renders the bubble and keeps the Android
/// window exactly as large as the visible content.
class CallOverlayHome extends StatefulWidget {
  const CallOverlayHome({
    super.key,
    this.channel,
    this.viewport,
    this.replyTtl = const Duration(seconds: 10),
  });

  final CallOverlayChannel? channel;
  final OverlayViewport? viewport;
  final Duration replyTtl;

  @override
  State<CallOverlayHome> createState() => _CallOverlayHomeState();
}

class _CallOverlayHomeState extends State<CallOverlayHome> {
  /// Matches the bubble's fade; the window shrinks only after it.
  static const _fade = Duration(milliseconds: 220);

  late final CallOverlayChannel _channel;
  late final OverlayViewport _viewport;
  late final CallOverlayViewController _view;
  late final bool _ownsChannel;

  OverlayScreenSize _screen = PluginOverlayViewport.fallback;

  /// Whether the reply widget is in the tree (it outlives its fade by [_fade]).
  bool _replyMounted = false;
  bool _lastReplyVisible = false;

  /// Bumped on every visibility change so a stale delayed resize is dropped.
  int _resizeEpoch = 0;

  @override
  void initState() {
    super.initState();
    _ownsChannel = widget.channel == null;
    _channel = widget.channel ?? IsolateOverlayChannel.openView();
    _viewport = widget.viewport ?? const PluginOverlayViewport();
    _view = CallOverlayViewController(
      channel: _channel,
      replyTtl: widget.replyTtl,
    );
    _view.addListener(_onViewChanged);
    _view.start();
    unawaited(_loadScreenSize());
  }

  Future<void> _loadScreenSize() async {
    final size = await _viewport.screenSize();
    if (!mounted) return;
    setState(() => _screen = size);
  }

  void _onViewChanged() {
    final visible = _view.replyVisible;
    if (visible != _lastReplyVisible) {
      _lastReplyVisible = visible;
      final epoch = ++_resizeEpoch;
      if (visible) {
        setState(() => _replyMounted = true);
        unawaited(_resize(toBubble: true));
      } else {
        // Let the bubble fade first: shrinking now would clip the fade.
        Future<void>.delayed(_fade, () {
          if (!mounted || _view.replyVisible || epoch != _resizeEpoch) return;
          setState(() => _replyMounted = false);
          unawaited(_resize(toBubble: false));
        });
      }
    }
    setState(() {});
  }

  Future<void> _resize({required bool toBubble}) async {
    await _viewport.resize(
      width: toBubble
          ? CallOverlayLayout.bubbleWindowWidth(_screen.width)
          : CallOverlayLayout.headOnlyWidth,
      height: toBubble
          ? CallOverlayLayout.bubbleWindowHeight(_screen.height)
          : CallOverlayLayout.headOnlyHeight,
    );
  }

  @override
  void dispose() {
    _view.removeListener(_onViewChanged);
    _view.dispose();
    if (_ownsChannel) _channel.close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final state = _view.state;
    if (state == null ||
        !state.active ||
        state.status == CallOverlayStatus.ended) {
      // No call (or it just ended): the window is transparent and empty.
      return const SizedBox.shrink();
    }
    // The overlay runs without a Scaffold: a Material ancestor gives every
    // Text the app's theme instead of the red, underlined fallback style.
    return Material(
      type: MaterialType.transparency,
      textStyle: Theme.of(context).textTheme.bodyMedium,
      child: ColoredBox(
        color: const Color(0x00000000),
        child: Padding(
          padding: const EdgeInsets.all(CallOverlayLayout.padding),
          child: Align(
            alignment: Alignment.bottomRight,
            child: CallOverlayBubble(
              state: state,
              replyVisible: _view.replyVisible,
              replyMounted: _replyMounted,
              bubbleMaxWidth: CallOverlayLayout.bubbleMaxWidth(_screen.width),
              onMute: _view.toggleMute,
              onOpenApp: _view.openApp,
            ),
          ),
        ),
      ),
    );
  }
}
