import 'dart:convert';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';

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

/// One picked image, before encoding.
typedef PickedImage = ({String mime, List<int> bytes});

/// One picked text file, before encoding.
typedef PickedTextFile = ({String filename, String content});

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

/// The message input: a hairline text field, attach rings, the mic ring and
/// the send (or stop) ring.
///
/// The platform pickers are injected through [pickImages] / [pickFiles] so
/// widget tests never touch a plugin channel.
class Composer extends StatefulWidget {
  const Composer({
    super.key,
    required this.onSend,
    required this.onStop,
    required this.busy,
    required this.micSupported,
    this.recording = false,
    this.onMicTap,
    this.errorText,
    this.onDismissError,
    this.pickImages,
    this.pickFiles,
  });

  final ValueChanged<ComposerPayload> onSend;

  /// Stops the running turn (and any speech).
  final VoidCallback onStop;

  /// A turn is in flight for the active tier: send becomes stop.
  final bool busy;

  /// Whether this platform can record at all.
  final bool micSupported;

  /// A recording session is running: the mic ring shows as active.
  final bool recording;

  final VoidCallback? onMicTap;

  /// Error line under the field, e.g. a denied microphone.
  final String? errorText;

  /// Clears the parent-owned error (the dismiss glyph next to [errorText]).
  final VoidCallback? onDismissError;

  final Future<List<PickedImage>> Function()? pickImages;
  final Future<List<PickedTextFile>> Function()? pickFiles;

  @override
  State<Composer> createState() => _ComposerState();
}

class _ComposerState extends State<Composer> {
  final TextEditingController _text = TextEditingController();
  final List<PickedImage> _images = [];
  final List<TextAttachment> _files = [];
  String? _localError;

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  Future<void> _attachImages() async {
    try {
      final picked = await (widget.pickImages ?? _pickImagesFromDevice)();
      if (!mounted) return;
      setState(() {
        _images.addAll(picked);
        _localError = null;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _localError = 'Image attachment failed');
    }
  }

  Future<void> _attachFiles() async {
    try {
      final picked = await (widget.pickFiles ?? _pickFilesFromDevice)();
      if (!mounted) return;
      setState(() {
        _files.addAll([
          for (final file in picked)
            textAttachment(filename: file.filename, content: file.content),
        ]);
        _localError = null;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _localError = 'File attachment failed');
    }
  }

  void _send() {
    final text = _text.text;
    if (text.trim().isEmpty && _images.isEmpty && _files.isEmpty) return;
    widget.onSend(
      ComposerPayload(
        text: text,
        imageDataUrls: [
          for (final image in _images)
            imageDataUrl(mime: image.mime, bytes: image.bytes),
        ],
        textFiles: List.unmodifiable(_files),
      ),
    );
    setState(() {
      _text.clear();
      _images.clear();
      _files.clear();
      _localError = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    final sao = context.sao;
    final error = widget.errorText ?? _localError;
    final hasAttachments = _images.isNotEmpty || _files.isNotEmpty;

    return Container(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: sao.hairline)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 6,
        children: [
          if (hasAttachments)
            Wrap(
              spacing: 6,
              runSpacing: 4,
              children: [
                for (var i = 0; i < _images.length; i++)
                  _AttachmentChip(
                    key: ValueKey('composer-image-$i'),
                    label: 'IMAGE ${i + 1}',
                    onRemove: () => setState(() => _images.removeAt(i)),
                  ),
                for (var i = 0; i < _files.length; i++)
                  _AttachmentChip(
                    key: ValueKey('composer-file-$i'),
                    label: _files[i].filename,
                    onRemove: () => setState(() => _files.removeAt(i)),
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
                  style: TextStyle(
                    fontFamily: 'SAOUI',
                    fontSize: 13,
                    color: sao.text,
                  ),
                  decoration: const InputDecoration(hintText: 'Message Perla'),
                ),
              ),
              const SizedBox(width: 6),
              _RingAction(
                key: const ValueKey('composer-attach-image'),
                glyph: _Glyph.image,
                tooltip: 'Attach image',
                onTap: _attachImages,
              ),
              const SizedBox(width: 4),
              _RingAction(
                key: const ValueKey('composer-attach-file'),
                glyph: _Glyph.file,
                tooltip: 'Attach file',
                onTap: _attachFiles,
              ),
              if (widget.micSupported) ...[
                const SizedBox(width: 4),
                _RingAction(
                  key: const ValueKey('composer-mic'),
                  glyph: _Glyph.mic,
                  tooltip: widget.recording ? 'Stop recording' : 'Record voice',
                  selected: widget.recording,
                  onTap: widget.onMicTap,
                ),
              ],
              const SizedBox(width: 4),
              if (widget.busy)
                _RingAction(
                  key: const ValueKey('composer-stop'),
                  glyph: _Glyph.stop,
                  tooltip: 'Stop',
                  onTap: widget.onStop,
                )
              else
                _RingAction(
                  key: const ValueKey('composer-send'),
                  glyph: _Glyph.send,
                  tooltip: 'Send',
                  onTap: _send,
                ),
            ],
          ),
        ],
      ),
    );
  }
}

/// Reads every picked image into memory.
Future<List<PickedImage>> _pickImagesFromDevice() async {
  final files = await ImagePicker().pickMultiImage();
  return [
    for (final file in files)
      (mime: file.mimeType ?? 'image/png', bytes: await file.readAsBytes()),
  ];
}

/// Reads every picked text file as UTF-8 (malformed bytes are replaced, the
/// daemon validates the content again on its side).
Future<List<PickedTextFile>> _pickFilesFromDevice() async {
  final result = await FilePicker.platform.pickFiles(
    allowMultiple: true,
    withData: true,
  );
  if (result == null) return const [];
  return [
    for (final file in result.files)
      if (file.bytes != null)
        (
          filename: file.name,
          content: utf8.decode(file.bytes!, allowMalformed: true),
        ),
  ];
}

/// One pending attachment with its remove affordance.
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
            onTap: onRemove,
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
enum _Glyph { send, stop, mic, image, file }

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
      child: GestureDetector(
        onTap: onTap,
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
            size: Size.square(_size * .46),
            painter: _GlyphPainter(glyph: glyph, color: foreground),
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
      case _Glyph.image:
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
      case _Glyph.file:
        final page = Path()
          ..moveTo(center.dx - r * .8, center.dy - r)
          ..lineTo(center.dx + r * .2, center.dy - r)
          ..lineTo(center.dx + r * .8, center.dy - r * .4)
          ..lineTo(center.dx + r * .8, center.dy + r)
          ..lineTo(center.dx - r * .8, center.dy + r)
          ..close();
        canvas.drawPath(page, stroke);
        canvas.drawLine(
          center + Offset(-r * .3, -r * .1),
          center + Offset(r * .3, -r * .1),
          stroke,
        );
        canvas.drawLine(
          center + Offset(-r * .3, r * .4),
          center + Offset(r * .3, r * .4),
          stroke,
        );
    }
  }

  @override
  bool shouldRepaint(_GlyphPainter oldDelegate) =>
      oldDelegate.glyph != glyph || oldDelegate.color != color;
}
