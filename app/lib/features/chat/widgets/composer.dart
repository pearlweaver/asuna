import 'dart:async';
import 'dart:convert';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import 'package:perla/core/audio/sfx.dart';
import 'package:perla/data/queue/send_item.dart';
import 'package:perla/ui/theme/sao_theme.dart';

/// Everything one composer submission carries: the typed text plus the
/// encoded attachments.
class ComposerPayload {
  const ComposerPayload({
    required this.text,
    this.imageDataUrls = const [],
    this.textFiles = const [],
  });

  final String text;

  /// Picked images as `data:image/png;base64,...` URLs.
  final List<String> imageDataUrls;

  /// Picked text/code files, already encoded for the daemon.
  final List<TextAttachment> textFiles;
}

/// One picked attachment, before encoding.
typedef PickedAttachment = ({
  String filename,
  String mime,
  List<int> bytes,
  bool isImage,
});

/// Encodes [bytes] as the daemon's image upload shape.
String imageDataUrl({required String mime, required List<int> bytes}) =>
    'data:$mime;base64,${base64Encode(bytes)}';

/// Encodes [content] as the base64 data URL the daemon decodes for
/// `text_files` (its regex accepts a bare mime then `;base64,`).
TextAttachment textAttachment({
  required String filename,
  required String content,
}) => TextAttachment(
  filename: filename,
  dataUrl: 'data:text/plain;base64,${base64Encode(utf8.encode(content))}',
);

/// The message input: a hairline text field, one attach ring, and the
/// action ring that swaps between mic (empty), send (has content) and stop
/// (a turn is running). While recording, a dedicated recorder bar replaces
/// the field.
///
/// The platform picker is injected through [pickAttachments] so widget tests
/// never touch a plugin channel.
class Composer extends StatefulWidget {
  const Composer({
    super.key,
    required this.onSend,
    required this.onStop,
    required this.busy,
    required this.micSupported,
    this.recording = false,
    this.onMicTap,
    this.onRecordingSend,
    this.onRecordingCancel,
    this.errorText,
    this.onDismissError,
    this.pickAttachments,
  });

  final ValueChanged<ComposerPayload> onSend;

  /// Stops the running turn (and any speech).
  final VoidCallback onStop;

  /// A turn is in flight for the active tier: send becomes stop.
  final bool busy;

  /// Whether this platform can record at all.
  final bool micSupported;

  /// A recording session is running: the recorder bar replaces the field.
  final bool recording;

  /// Starts recording.
  final VoidCallback? onMicTap;

  /// Stops the recording and sends it.
  final VoidCallback? onRecordingSend;

  /// Stops the recording and throws it away.
  final VoidCallback? onRecordingCancel;

  /// Error line under the field, e.g. a denied microphone.
  final String? errorText;

  /// Clears the parent-owned error (the dismiss glyph next to [errorText]).
  final VoidCallback? onDismissError;

  final Future<List<PickedAttachment>> Function()? pickAttachments;

  @override
  State<Composer> createState() => _ComposerState();
}

class _ComposerState extends State<Composer> {
  final TextEditingController _text = TextEditingController();
  final List<PickedAttachment> _attachments = [];
  String? _localError;

  @override
  void initState() {
    super.initState();
    // The action ring depends on the text (mic vs send), so typing rebuilds.
    _text.addListener(_onTextChanged);
  }

  @override
  void dispose() {
    _text.removeListener(_onTextChanged);
    _text.dispose();
    super.dispose();
  }

  void _onTextChanged() {
    if (mounted) setState(() {});
  }

  /// One attach button for everything; the picker decides what each file is.
  Future<void> _attach() async {
    try {
      final picked =
          await (widget.pickAttachments ?? _pickAttachmentsFromDevice)();
      if (!mounted) return;
      setState(() {
        _attachments.addAll(picked);
        _localError = null;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _localError = 'Attachment failed');
    }
  }

  Future<List<PickedAttachment>> _pickAttachmentsFromDevice() async {
    final result = await FilePicker.platform.pickFiles(
      allowMultiple: true,
      withData: true,
    );
    return [
      for (final file in result?.files ?? const <PlatformFile>[])
        if (file.bytes case final bytes?)
          (
            filename: file.name,
            mime: _mimeFor(file.name),
            bytes: bytes,
            isImage: _isImage(file.name),
          ),
    ];
  }

  static const _imageExtensions = {'.png', '.jpg', '.jpeg', '.gif', '.webp'};

  static String _extension(String name) {
    final dot = name.lastIndexOf('.');
    return dot < 0 ? '' : name.substring(dot).toLowerCase();
  }

  static bool _isImage(String name) =>
      _imageExtensions.contains(_extension(name));

  static String _mimeFor(String name) => switch (_extension(name)) {
    '.png' => 'image/png',
    '.jpg' || '.jpeg' => 'image/jpeg',
    '.gif' => 'image/gif',
    '.webp' => 'image/webp',
    _ => 'text/plain',
  };

  bool get _canSend => _text.text.trim().isNotEmpty || _attachments.isNotEmpty;

  void _send() {
    if (!_canSend) return;
    widget.onSend(
      ComposerPayload(
        text: _text.text,
        imageDataUrls: [
          for (final attachment in _attachments)
            if (attachment.isImage)
              imageDataUrl(mime: attachment.mime, bytes: attachment.bytes),
        ],
        textFiles: [
          for (final attachment in _attachments)
            if (!attachment.isImage)
              textAttachment(
                filename: attachment.filename,
                content: utf8.decode(attachment.bytes, allowMalformed: true),
              ),
        ],
      ),
    );
    setState(() {
      _text.clear();
      _attachments.clear();
      _localError = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    final sao = context.sao;
    final error = widget.errorText ?? _localError;

    return Container(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: sao.hairline)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 6,
        children: [
          if (_attachments.isNotEmpty)
            Wrap(
              spacing: 6,
              runSpacing: 4,
              children: [
                for (var i = 0; i < _attachments.length; i++)
                  _AttachmentChip(
                    key: ValueKey('composer-attachment-$i'),
                    label: _attachments[i].isImage
                        ? 'IMAGE'
                        : _attachments[i].filename,
                    onRemove: () => setState(() => _attachments.removeAt(i)),
                  ),
              ],
            ),
          if (error != null)
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Expanded(
                  child: Text(
                    error,
                    key: const ValueKey('composer-error'),
                    style: TextStyle(
                      fontFamily: 'SAOUI',
                      fontSize: 11,
                      color: sao.danger,
                    ),
                  ),
                ),
                GestureDetector(
                  key: const ValueKey('composer-error-dismiss'),
                  onTap: () {
                    widget.onDismissError?.call();
                    setState(() => _localError = null);
                  },
                  behavior: HitTestBehavior.opaque,
                  child: Padding(
                    padding: const EdgeInsets.all(8),
                    child: Text(
                      'x',
                      style: TextStyle(
                        fontFamily: 'SAOUI',
                        fontSize: 12,
                        color: sao.danger,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          if (widget.recording)
            _RecordingBar(
              onCancel: widget.onRecordingCancel ?? () {},
              onSend: widget.onRecordingSend ?? () {},
            )
          else
            Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Expanded(
                  child: TextField(
                    key: const ValueKey('composer-input'),
                    controller: _text,
                    minLines: 1,
                    maxLines: 5,
                    keyboardType: TextInputType.multiline,
                    // Keeps the field visible above the soft keyboard when
                    // autoscroll runs.
                    scrollPadding: const EdgeInsets.all(96),
                    style: TextStyle(
                      fontFamily: 'SAOUI',
                      fontSize: 13,
                      color: sao.text,
                    ),
                    decoration: const InputDecoration(
                      hintText: 'Message Perla',
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                _RingAction(
                  key: const ValueKey('composer-attach'),
                  glyph: _Glyph.attach,
                  tooltip: 'Attach',
                  onTap: _attach,
                ),
                const SizedBox(width: 4),
                if (widget.busy)
                  _RingAction(
                    key: const ValueKey('composer-stop'),
                    glyph: _Glyph.stop,
                    tooltip: 'Stop',
                    onTap: widget.onStop,
                  )
                else if (_canSend || !widget.micSupported)
                  _RingAction(
                    key: const ValueKey('composer-send'),
                    glyph: _Glyph.send,
                    tooltip: 'Send',
                    onTap: _send,
                  )
                else
                  _RingAction(
                    key: const ValueKey('composer-mic'),
                    glyph: _Glyph.mic,
                    tooltip: 'Record voice',
                    onTap: widget.onMicTap,
                  ),
              ],
            ),
        ],
      ),
    );
  }
}

/// The dedicated recorder surface: a live timer with cancel and send.
class _RecordingBar extends StatefulWidget {
  const _RecordingBar({required this.onCancel, required this.onSend});

  final VoidCallback onCancel;
  final VoidCallback onSend;

  @override
  State<_RecordingBar> createState() => _RecordingBarState();
}

class _RecordingBarState extends State<_RecordingBar> {
  Duration _elapsed = Duration.zero;
  Timer? _ticker;

  @override
  void initState() {
    super.initState();
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() => _elapsed += const Duration(seconds: 1));
    });
  }

  @override
  void dispose() {
    _ticker?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final sao = context.sao;
    final seconds = _elapsed.inSeconds;
    final label =
        'REC ${(seconds ~/ 60).toString().padLeft(2, '0')}:${(seconds % 60).toString().padLeft(2, '0')}';
    return Container(
      key: const ValueKey('composer-recording'),
      height: 44,
      padding: const EdgeInsets.symmetric(horizontal: 10),
      decoration: BoxDecoration(border: Border.all(color: sao.hairlineStrong)),
      child: Row(
        children: [
          Container(
            width: 8,
            height: 8,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: sao.danger,
            ),
          ),
          const SizedBox(width: 8),
          Text(
            label,
            style: TextStyle(
              fontFamily: 'SAOUI',
              fontSize: 12,
              letterSpacing: 1,
              color: sao.danger,
            ),
          ),
          const Spacer(),
          _RingAction(
            key: const ValueKey('recording-cancel'),
            glyph: _Glyph.stop,
            tooltip: 'Cancel recording',
            onTap: widget.onCancel,
          ),
          const SizedBox(width: 4),
          _RingAction(
            key: const ValueKey('recording-send'),
            glyph: _Glyph.send,
            tooltip: 'Send voice message',
            selected: true,
            onTap: widget.onSend,
          ),
        ],
      ),
    );
  }
}

/// A hairline chip labelling one attachment with a remove glyph.
class _AttachmentChip extends StatelessWidget {
  const _AttachmentChip({
    super.key,
    required this.label,
    required this.onRemove,
  });

  final String label;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final sao = context.sao;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(border: Border.all(color: sao.hairline)),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 6,
        children: [
          Flexible(
            child: Text(
              label,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontFamily: 'SAOUI',
                fontSize: 10,
                color: sao.muted,
              ),
            ),
          ),
          GestureDetector(
            onTap: withClick(onRemove),
            behavior: HitTestBehavior.opaque,
            child: Padding(
              // The glyph is 11 px; the padding makes the tap target usable.
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
              child: Text(
                'x',
                style: TextStyle(
                  fontFamily: 'SAOUI',
                  fontSize: 11,
                  color: sao.danger,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// The glyphs a ring action can draw, painted instead of Material icons
/// because the app runs with `uses-material-design: false`.
enum _Glyph { send, stop, mic, attach }

/// A circular hairline action around a painted glyph.
class _RingAction extends StatelessWidget {
  const _RingAction({
    super.key,
    required this.glyph,
    required this.tooltip,
    this.onTap,
    this.selected = false,
  });

  final _Glyph glyph;
  final String tooltip;
  final VoidCallback? onTap;
  final bool selected;

  static const double _size = 36;

  @override
  Widget build(BuildContext context) {
    final sao = context.sao;
    final foreground = onTap == null
        ? sao.muted
        : selected
        ? sao.onSelection
        : sao.text;

    return Tooltip(
      message: tooltip,
      child: Semantics(
        button: true,
        label: tooltip,
        child: GestureDetector(
          onTap: withClick(onTap),
          behavior: HitTestBehavior.opaque,
          child: Container(
            width: _size,
            height: _size,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: selected ? sao.selection : Colors.transparent,
              border: Border.all(
                color: selected
                    ? sao.selection
                    : onTap == null
                    ? sao.hairline
                    : sao.hairlineStrong,
              ),
            ),
            child: CustomPaint(
              size: Size.square(_size * .72),
              painter: _GlyphPainter(glyph: glyph, color: foreground),
            ),
          ),
        ),
      ),
    );
  }
}

class _GlyphPainter extends CustomPainter {
  const _GlyphPainter({required this.glyph, required this.color});

  final _Glyph glyph;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final center = size.center(Offset.zero);
    final r = size.shortestSide * .22;
    final stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.4
      ..strokeCap = StrokeCap.round;
    final fill = Paint()..color = color;

    switch (glyph) {
      case _Glyph.send:
        final tip = center + Offset(r * 1.4, 0);
        canvas.drawLine(center + Offset(-r * 1.2, -r), tip, stroke);
        canvas.drawLine(center + Offset(-r * 1.2, r), tip, stroke);
        canvas.drawLine(center + Offset(-r * .4, 0), tip, stroke);
      case _Glyph.stop:
        canvas.drawRect(
          Rect.fromCenter(center: center, width: r * 1.4, height: r * 1.4),
          fill,
        );
      case _Glyph.mic:
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromCenter(
              center: center - Offset(0, r * .5),
              width: r,
              height: r * 1.6,
            ),
            Radius.circular(r / 2),
          ),
          fill,
        );
        final cradle = Path()
          ..moveTo(center.dx - r * .9, center.dy)
          ..lineTo(center.dx - r * .9, center.dy + r * .4)
          ..arcToPoint(
            Offset(center.dx + r * .9, center.dy + r * .4),
            radius: Radius.circular(r),
          )
          ..lineTo(center.dx + r * .9, center.dy);
        canvas.drawPath(cradle, stroke);
        canvas.drawLine(
          center + Offset(0, r * 1.4),
          center + Offset(0, r * 2),
          stroke,
        );
      case _Glyph.attach:
        final frame = Rect.fromCenter(
          center: center,
          width: r * 2,
          height: r * 1.6,
        );
        canvas.drawRect(frame, stroke);
        canvas.drawCircle(
          frame.topLeft + Offset(r * .6, r * .5),
          r * .25,
          fill,
        );
        canvas.drawLine(
          frame.bottomLeft + Offset(r * .3, -r * .4),
          frame.center + Offset(-r * .1, r * .2),
          stroke,
        );
        canvas.drawLine(
          frame.center + Offset(-r * .1, r * .2),
          frame.bottomRight + Offset(-r * .3, -r * .2),
          stroke,
        );
    }
  }

  @override
  bool shouldRepaint(_GlyphPainter oldDelegate) =>
      oldDelegate.glyph != glyph || oldDelegate.color != color;
}
