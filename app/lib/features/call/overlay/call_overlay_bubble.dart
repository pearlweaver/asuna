import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'package:asuna/ui/theme/sao_theme.dart';

import 'call_overlay_layout.dart';
import 'call_overlay_protocol.dart';

/// The floating bubble: Asuna's chat head, her reply in a speech bubble, the
/// call status and the mute control.
///
/// Pure presentation over a [CallOverlayState]: it never changes the call
/// itself, every interaction is a callback. The Android window it lives in is
/// moved by the plugin's native drag, so the whole thing is draggable without
/// a single line of Flutter drag code.
///
/// Tapping the chat head toggles a compact mode: the reply, the status pill
/// and the mute control disappear together, the head stays.
class CallOverlayBubble extends StatefulWidget {
  const CallOverlayBubble({
    super.key,
    required this.state,
    required this.replyVisible,
    required this.replyMounted,
    required this.bubbleMaxWidth,
    required this.onMute,
    required this.onOpenApp,
  });

  final CallOverlayState state;

  /// Whether the reply is opaque; when false it fades out.
  final bool replyVisible;

  /// Whether the reply is in the tree at all. The window shrinks to the chat
  /// head after the fade, so the bubble must be gone by then or it would
  /// overflow the smaller window.
  final bool replyMounted;

  /// The speech bubble's width cap (about 70% of the screen).
  final double bubbleMaxWidth;

  final VoidCallback onMute;
  final VoidCallback onOpenApp;

  @override
  State<CallOverlayBubble> createState() => _CallOverlayBubbleState();
}

class _CallOverlayBubbleState extends State<CallOverlayBubble> {
  static const _replyFontSize = 13.0;
  static const _replyLineHeight = 1.35;

  /// The reply's padding plus its 1 px border, top and bottom.
  static const _replyChrome = 8 + 8 + 2;

  /// Compact mode: one tap hides the reply, the status pill and the mic.
  bool _compact = false;

  void _toggleCompact() => setState(() => _compact = !_compact);

  /// How many reply lines fit the window, never more than four.
  ///
  /// The fixed window height assumes the default text scale; at a larger
  /// accessibility scale four lines would overflow the column, so the line
  /// cap follows the height actually given to the bubble.
  int _replyMaxLines(BuildContext context, BoxConstraints constraints) {
    if (!constraints.hasBoundedHeight) return 4;
    final lineHeight =
        (MediaQuery.textScalerOf(context).scale(_replyFontSize) *
                _replyLineHeight)
            .ceilToDouble();
    final available =
        constraints.maxHeight -
        CallOverlayLayout.statusHeight -
        4 -
        _replyChrome;
    return (available / lineHeight).floor().clamp(1, 4);
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final reply = widget.state.reply;
        final maxLines = _replyMaxLines(context, constraints);
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                if (!_compact && widget.replyMounted && reply != null)
                  Flexible(
                    child: AnimatedOpacity(
                      key: const ValueKey('call-overlay-reply-opacity'),
                      opacity: widget.replyVisible ? 1 : 0,
                      duration: const Duration(milliseconds: 220),
                      child: IgnorePointer(
                        ignoring: !widget.replyVisible,
                        child: GestureDetector(
                          key: const ValueKey('call-overlay-reply'),
                          onTap: widget.onOpenApp,
                          child: ConstrainedBox(
                            constraints: BoxConstraints(
                              maxWidth: widget.bubbleMaxWidth,
                            ),
                            child: Container(
                              padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
                              decoration: BoxDecoration(
                                color: context.sao.panel.withValues(alpha: .96),
                                border: Border.all(
                                  color: context.sao.panelEdge,
                                ),
                                boxShadow: [
                                  BoxShadow(
                                    color: context.sao.glow,
                                    blurRadius: 16,
                                  ),
                                ],
                              ),
                              child: Text(
                                reply.text,
                                key: const ValueKey('call-overlay-reply-text'),
                                // Four lines then ellipsis (fewer when the
                                // window is short): a long reply never grows
                                // the bubble over the other app.
                                maxLines: maxLines,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontFamily: 'SAOUI',
                                  fontSize: _replyFontSize,
                                  height: _replyLineHeight,
                                  color: context.sao.text,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                const SizedBox(width: CallOverlayLayout.gap),
                GestureDetector(
                  key: const ValueKey('call-overlay-head-tap'),
                  onTap: _toggleCompact,
                  child: CallOverlayHead(status: widget.state.status),
                ),
              ],
            ),
            if (!_compact) ...[
              const SizedBox(height: 4),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Flexible(
                    child: CallOverlayStatusPill(status: widget.state.status),
                  ),
                  const SizedBox(width: 6),
                  CallOverlayMuteButton(
                    muted: widget.state.muted,
                    onTap: widget.onMute,
                  ),
                ],
              ),
            ],
          ],
        );
      },
    );
  }
}

/// The colour one status wears: blue for the live mic, amber for the daemon
/// working, red for something wrong, grey when parked.
Color callOverlayColor(CallOverlayStatus status, SaoColors sao) =>
    switch (status) {
      CallOverlayStatus.listening => sao.link,
      CallOverlayStatus.thinking => sao.selection,
      CallOverlayStatus.speaking => sao.selection,
      CallOverlayStatus.muted || CallOverlayStatus.error => sao.danger,
      CallOverlayStatus.idle ||
      CallOverlayStatus.paused ||
      CallOverlayStatus.ended => sao.muted,
    };

/// Asuna's circular chat head: her profile picture in a ring that carries the
/// call status. Listening pulses the blue ring; everything else is a steady
/// colour.
class CallOverlayHead extends StatefulWidget {
  const CallOverlayHead({super.key, required this.status});

  final CallOverlayStatus status;

  @override
  State<CallOverlayHead> createState() => _CallOverlayHeadState();
}

class _CallOverlayHeadState extends State<CallOverlayHead>
    with SingleTickerProviderStateMixin {
  late final AnimationController _pulse = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1100),
  );

  @override
  void initState() {
    super.initState();
    _syncPulse();
  }

  @override
  void didUpdateWidget(CallOverlayHead oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.status != widget.status) _syncPulse();
  }

  void _syncPulse() {
    if (widget.status == CallOverlayStatus.listening) {
      _pulse.repeat(reverse: true);
    } else {
      _pulse.stop();
      _pulse.value = 0;
    }
  }

  @override
  void dispose() {
    _pulse.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final sao = context.sao;
    final color = callOverlayColor(widget.status, sao);
    return AnimatedBuilder(
      animation: _pulse,
      builder: (context, _) {
        final pulse = _pulse.value;
        final listening = widget.status == CallOverlayStatus.listening;
        return Container(
          key: const ValueKey('call-overlay-head'),
          width: CallOverlayLayout.headSize,
          height: CallOverlayLayout.headSize,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            border: Border.all(
              color: listening
                  ? color.withValues(alpha: .45 + .55 * pulse)
                  : color,
              width: 2,
            ),
            boxShadow: [
              BoxShadow(
                color: color.withValues(
                  alpha: listening ? .20 + .30 * pulse : .30,
                ),
                blurRadius: listening ? 8 + 10 * pulse : 12,
              ),
            ],
          ),
          clipBehavior: Clip.antiAlias,
          child: ClipOval(
            child: SizedBox.expand(
              child: Image.asset(
                'assets/icons/asuna_avatar.png',
                fit: BoxFit.cover,
              ),
            ),
          ),
        );
      },
    );
  }
}

/// The status at a glance: glyph plus a one-word label in the SAO's caps.
class CallOverlayStatusPill extends StatelessWidget {
  const CallOverlayStatusPill({super.key, required this.status});

  final CallOverlayStatus status;

  static String labelFor(CallOverlayStatus status) => switch (status) {
    CallOverlayStatus.idle => 'READY',
    CallOverlayStatus.listening => 'LISTENING',
    CallOverlayStatus.thinking => 'THINKING',
    CallOverlayStatus.speaking => 'SPEAKING',
    CallOverlayStatus.muted => 'MUTED',
    CallOverlayStatus.paused => 'PAUSED',
    CallOverlayStatus.error => 'ERROR',
    CallOverlayStatus.ended => 'ENDED',
  };

  @override
  Widget build(BuildContext context) {
    final sao = context.sao;
    final color = callOverlayColor(status, sao);
    return Container(
      key: ValueKey('call-overlay-status-${status.name}'),
      height: CallOverlayLayout.statusHeight,
      padding: const EdgeInsets.symmetric(horizontal: 6),
      decoration: BoxDecoration(
        color: sao.panel.withValues(alpha: .92),
        border: Border.all(color: color.withValues(alpha: .7)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          CallOverlayStatusGlyph(status: status, color: color),
          const SizedBox(width: 4),
          Flexible(
            child: Text(
              labelFor(status),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontFamily: 'SAOUI',
                fontSize: 8,
                letterSpacing: 1,
                color: color,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// The status glyph: a mic for the live states, animated dots while thinking,
/// a waveform while speaking, a warning for errors.
class CallOverlayStatusGlyph extends StatefulWidget {
  const CallOverlayStatusGlyph({
    super.key,
    required this.status,
    required this.color,
  });

  final CallOverlayStatus status;
  final Color color;

  @override
  State<CallOverlayStatusGlyph> createState() => _CallOverlayStatusGlyphState();
}

class _CallOverlayStatusGlyphState extends State<CallOverlayStatusGlyph>
    with SingleTickerProviderStateMixin {
  late final AnimationController _animation = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 900),
  );

  @override
  void initState() {
    super.initState();
    _sync();
  }

  @override
  void didUpdateWidget(CallOverlayStatusGlyph oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.status != widget.status) _sync();
  }

  bool get _animated =>
      widget.status == CallOverlayStatus.thinking ||
      widget.status == CallOverlayStatus.speaking;

  void _sync() {
    if (_animated) {
      _animation.repeat();
    } else {
      _animation.stop();
      _animation.value = 0;
    }
  }

  @override
  void dispose() {
    _animation.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _animation,
      builder: (context, _) => SizedBox(
        width: 14,
        height: 14,
        child: switch (widget.status) {
          CallOverlayStatus.thinking => _Dots(
            color: widget.color,
            t: _animation.value,
          ),
          CallOverlayStatus.speaking => _Waveform(
            color: widget.color,
            t: _animation.value,
          ),
          CallOverlayStatus.muted => _MicGlyph(color: widget.color, off: true),
          CallOverlayStatus.error => _ErrorGlyph(color: widget.color),
          CallOverlayStatus.paused => _PauseGlyph(color: widget.color),
          CallOverlayStatus.idle ||
          CallOverlayStatus.ended => _Dot(color: widget.color),
          CallOverlayStatus.listening => _MicGlyph(
            color: widget.color,
            off: false,
          ),
        },
      ),
    );
  }
}

class _MicGlyph extends StatelessWidget {
  const _MicGlyph({required this.color, required this.off});

  final Color color;
  final bool off;

  @override
  Widget build(BuildContext context) => CustomPaint(
    painter: _MicPainter(color: color, off: off),
  );
}

class _MicPainter extends CustomPainter {
  const _MicPainter({required this.color, required this.off});

  final Color color;
  final bool off;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    final stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.4
      ..strokeCap = StrokeCap.round;

    final capsule = RRect.fromRectAndRadius(
      Rect.fromLTWH(w * .36, h * .08, w * .28, h * .46),
      Radius.circular(w * .14),
    );
    canvas.drawRRect(capsule, stroke);
    canvas.drawArc(
      Rect.fromLTWH(w * .24, h * .30, w * .52, h * .40),
      0,
      math.pi,
      false,
      stroke,
    );
    canvas.drawLine(Offset(w * .5, h * .70), Offset(w * .5, h * .88), stroke);
    canvas.drawLine(Offset(w * .34, h * .88), Offset(w * .66, h * .88), stroke);

    if (off) {
      final slash = Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.8
        ..strokeCap = StrokeCap.round;
      canvas.drawLine(
        Offset(w * .16, h * .12),
        Offset(w * .84, h * .88),
        slash,
      );
    }
  }

  @override
  bool shouldRepaint(_MicPainter oldDelegate) =>
      oldDelegate.color != color || oldDelegate.off != off;
}

class _Dots extends StatelessWidget {
  const _Dots({required this.color, required this.t});

  final Color color;
  final double t;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        for (var i = 0; i < 3; i++)
          Container(
            width: 3,
            height: 3,
            margin: const EdgeInsets.symmetric(horizontal: .5),
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: color.withValues(
                alpha:
                    .25 +
                    .75 * (0.5 + 0.5 * math.sin(2 * math.pi * (t + i * .18))),
              ),
            ),
          ),
      ],
    );
  }
}

class _Waveform extends StatelessWidget {
  const _Waveform({required this.color, required this.t});

  final Color color;
  final double t;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        for (var i = 0; i < 4; i++)
          Container(
            width: 2,
            height:
                4 +
                8 * (0.5 + 0.5 * math.sin(2 * math.pi * (t * 1.6 + i * .22))),
            margin: const EdgeInsets.symmetric(horizontal: .6),
            color: color,
          ),
      ],
    );
  }
}

class _ErrorGlyph extends StatelessWidget {
  const _ErrorGlyph({required this.color});

  final Color color;

  @override
  Widget build(BuildContext context) {
    return CustomPaint(painter: _TrianglePainter(color: color));
  }
}

class _TrianglePainter extends CustomPainter {
  const _TrianglePainter({required this.color});

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    final path = Path()
      ..moveTo(w * .5, h * .08)
      ..lineTo(w * .94, h * .88)
      ..lineTo(w * .06, h * .88)
      ..close();
    final stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.4
      ..strokeJoin = StrokeJoin.round;
    canvas.drawPath(path, stroke);
    canvas.drawLine(Offset(w * .5, h * .38), Offset(w * .5, h * .62), stroke);
    canvas.drawCircle(Offset(w * .5, h * .74), 1.1, Paint()..color = color);
  }

  @override
  bool shouldRepaint(_TrianglePainter oldDelegate) =>
      oldDelegate.color != color;
}

class _PauseGlyph extends StatelessWidget {
  const _PauseGlyph({required this.color});

  final Color color;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        for (var i = 0; i < 2; i++)
          Container(
            width: 3,
            height: 10,
            margin: const EdgeInsets.symmetric(horizontal: 1.5),
            color: color,
          ),
      ],
    );
  }
}

class _Dot extends StatelessWidget {
  const _Dot({required this.color});

  final Color color;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Container(
        width: 5,
        height: 5,
        decoration: BoxDecoration(shape: BoxShape.circle, color: color),
      ),
    );
  }
}

/// The overlay's mute/unmute control.
///
/// It shows the controller's state (crossed mic and danger border when
/// muted) and only sends the command on tap; the next snapshot from the call
/// flips the display, never this widget.
class CallOverlayMuteButton extends StatelessWidget {
  const CallOverlayMuteButton({
    super.key,
    required this.muted,
    required this.onTap,
  });

  final bool muted;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final sao = context.sao;
    final color = muted ? sao.danger : sao.muted;
    return GestureDetector(
      key: const ValueKey('call-overlay-mute'),
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: Container(
        width: CallOverlayLayout.muteSize,
        height: CallOverlayLayout.statusHeight,
        decoration: BoxDecoration(
          color: sao.panel.withValues(alpha: .92),
          border: Border.all(color: color),
        ),
        child: Center(
          child: SizedBox(
            width: 14,
            height: 14,
            child: CustomPaint(
              painter: _MicPainter(color: color, off: muted),
            ),
          ),
        ),
      ),
    );
  }
}
