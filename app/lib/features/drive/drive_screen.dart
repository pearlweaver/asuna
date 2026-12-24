import 'dart:io';
import 'dart:math' as math;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:asuna/core/api/api_exception.dart';
import 'package:asuna/data/models/drive.dart';
import 'package:asuna/data/repositories/cached.dart';
import 'package:asuna/core/audio/sfx.dart';
import 'package:asuna/ui/theme/sao_theme.dart';
import 'package:asuna/ui/widgets/sao_window.dart';
import 'package:asuna/ui/widgets/section_label.dart';
import 'package:asuna/ui/widgets/selection_bar.dart';

import 'drive_providers.dart';
import 'widgets/drive_actions_window.dart';

/// The drive browser: breadcrumbs over the daemon's filesystem, a toolbar of
/// ring actions, and the open directory's listing.
///
/// [DriveRepository] caches every listing it fetches, so an offline visit
/// still shows the last-known tree: the cached banner labels its age and every
/// mutation or download affordance keeps a null tap until the daemon answers
/// again. Tapping a folder descends into it; tapping or long-pressing a file
/// opens [DriveActionsWindow].
class DriveScreen extends ConsumerStatefulWidget {
  const DriveScreen({super.key});

  /// Below this width rows drop their size and modified columns.
  static const double wideBreakpoint = 700;

  @override
  ConsumerState<DriveScreen> createState() => _DriveScreenState();
}

class _DriveScreenState extends ConsumerState<DriveScreen> {
  /// Entries deleted from this screen, keyed by full path to the exact trash
  /// name the daemon returned for them.
  ///
  /// The daemon exposes no trash listing, so a restore is only offered while
  /// the row is still on screen; the daemon's own trash stays the fallback.
  final Map<String, String> _trashed = {};

  /// The last operation's outcome, shown under the breadcrumbs.
  ({String text, bool error})? _status;

  ({String path, bool hidden}) get _listingKey => (
    path: ref.read(drivePathProvider),
    hidden: ref.read(driveShowHiddenProvider),
  );

  void _refresh() {
    ref.invalidate(driveListingProvider(_listingKey));
  }

  void _setStatus(String text, {required bool error}) {
    if (!mounted) return;
    setState(() => _status = (text: text, error: error));
  }

  void _open(String path) {
    setState(() => _status = null);
    ref.read(drivePathProvider.notifier).open(path);
  }

  String _join(String dir, String name) => dir.isEmpty ? name : '$dir/$name';

  Future<void> _openActions(
    String dir,
    DriveEntry entry, {
    required bool online,
  }) async {
    final path = _join(dir, entry.name);
    final action = await showDriveActions(
      context,
      name: entry.name,
      isDir: entry.isDir,
      online: online,
      trashed: _trashed.containsKey(path),
    );
    if (action == null || !mounted) return;
    switch (action) {
      case DriveAction.view:
        await _view(path, entry.name);
      case DriveAction.download:
        await _download(path, entry.name);
      case DriveAction.addToChat:
        await _addToChat(path);
      case DriveAction.copy:
        await _copyOrMove(path, copy: true);
      case DriveAction.move:
        await _copyOrMove(path, copy: false);
      case DriveAction.delete:
        await _delete(path, entry.name);
      case DriveAction.restore:
        await _restore(path, entry.name);
    }
  }

  static const _imageExtensions = {'.png', '.jpg', '.jpeg', '.gif', '.webp'};

  Future<void> _view(String path, String name) async {
    try {
      final repository = ref.read(driveRepositoryProvider);
      final lower = name.toLowerCase();
      final Widget body;
      if (_imageExtensions.any(lower.endsWith)) {
        // Images are not text: fetch the bytes and show them.
        final bytes = await repository.download(path);
        if (!mounted) return;
        body = ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 360),
          child: Image.memory(
            Uint8List.fromList(bytes),
            key: const ValueKey('drive-view-image'),
            fit: BoxFit.contain,
            gaplessPlayback: true,
          ),
        );
      } else {
        final content = await repository.view(path);
        if (!mounted) return;
        body = SingleChildScrollView(
          child: Text(
            content,
            key: const ValueKey('drive-view-content'),
            style: TextStyle(
              fontFamily: 'SAOUI',
              fontSize: 12,
              height: 1.35,
              color: context.sao.text,
            ),
          ),
        );
      }
      await showSaoWindow<void>(
        context,
        title: name,
        onCancel: () => Navigator.of(context).pop(),
        child: body,
      );
    } on ApiException catch (e) {
      _setStatus(e.message, error: true);
    }
  }

  Future<void> _download(String path, String name) async {
    try {
      final bytes = await ref.read(driveRepositoryProvider).download(path);
      if (!mounted) return;
      final data = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
      final target = await FilePicker.platform.saveFile(
        fileName: name,
        bytes: data,
      );
      if (target == null) return;
      // Android/iOS write bytes inside saveFile and return a document URI path
      // that File cannot open; on Linux, file_picker skips writing empty files.
      if (!Platform.isAndroid && !Platform.isIOS && data.isEmpty) {
        await File(target).writeAsBytes(data);
      }
      _setStatus('Saved $name', error: false);
    } on ApiException catch (e) {
      _setStatus(e.message, error: true);
    } on FileSystemException {
      _setStatus('Could not save $name', error: true);
    } on PlatformException catch (e) {
      _setStatus(e.message ?? 'Could not save $name', error: true);
    } on Exception catch (e) {
      _setStatus('Could not save $name: $e', error: true);
    }
  }

  Future<void> _upload(String dir) async {
    try {
      final result = await FilePicker.platform.pickFiles(withData: true);
      final file = result == null || result.files.isEmpty
          ? null
          : result.files.first;
      if (file == null) return;
      final bytes = file.bytes;
      if (bytes == null) {
        _setStatus('Could not read ${file.name}', error: true);
        return;
      }
      await ref.read(driveRepositoryProvider).upload(dir, file.name, bytes);
      _refresh();
      _setStatus('Uploaded ${file.name}', error: false);
    } on ApiException catch (e) {
      _setStatus(e.message, error: true);
    }
  }

  Future<void> _newFolder(String dir) async {
    final name = await _promptText(
      title: 'New folder',
      hint: 'Folder name',
      confirmTooltip: 'Create',
    );
    final trimmed = name?.trim() ?? '';
    if (trimmed.isEmpty || !mounted) return;
    try {
      await ref.read(driveRepositoryProvider).mkdir(_join(dir, trimmed));
      _refresh();
      _setStatus('Created $trimmed', error: false);
    } on ApiException catch (e) {
      _setStatus(e.message, error: true);
    }
  }

  Future<void> _copyOrMove(String path, {required bool copy}) async {
    final dest = await _promptText(
      title: copy ? 'Copy to' : 'Move to',
      hint: 'Destination folder',
      initial: ref.read(drivePathProvider),
      confirmTooltip: copy ? 'Copy' : 'Move',
    );
    if (dest == null || !mounted) return;
    try {
      final repository = ref.read(driveRepositoryProvider);
      if (copy) {
        await repository.copy(path, dest.trim());
      } else {
        await repository.move(path, dest.trim());
      }
      _refresh();
      _setStatus(copy ? 'Copied' : 'Moved', error: false);
    } on ApiException catch (e) {
      _setStatus(e.message, error: true);
    }
  }

  Future<void> _addToChat(String path) async {
    try {
      final text = await ref.read(driveRepositoryProvider).addToChat(path);
      if (!mounted) return;
      await showSaoWindow<void>(
        context,
        title: 'Add to chat',
        child: Text(
          text.isEmpty ? 'Attached.' : text,
          style: TextStyle(
            fontFamily: 'SAOUI',
            fontSize: 12,
            height: 1.35,
            color: context.sao.text,
          ),
        ),
      );
    } on ApiException catch (e) {
      _setStatus(e.message, error: true);
    }
  }

  Future<void> _delete(String path, String name) async {
    final confirmed = await _showSaoDialog<bool>(
      context,
      builder: (dialogContext) => SaoWindow(
        title: 'Delete',
        confirmTooltip: 'Move to trash',
        cancelTooltip: 'Keep it',
        onConfirm: () => Navigator.of(dialogContext).pop(true),
        onCancel: () => Navigator.of(dialogContext).pop(false),
        child: Text(
          "Move '$name' to the trash?",
          style: TextStyle(
            fontFamily: 'SAOUI',
            fontSize: 13,
            height: 1.35,
            color: dialogContext.sao.text,
          ),
        ),
      ),
    );
    if (confirmed != true || !mounted) return;
    try {
      final trashName = await ref.read(driveRepositoryProvider).delete(path);
      if (!mounted) return;
      // The row is kept (no reload) so its menu can still offer a restore of
      // exactly the trash entry the daemon named; without a name there is
      // nothing safe to restore.
      if (trashName != null) {
        setState(() => _trashed[path] = trashName);
        _setStatus('Moved $name to trash', error: false);
      } else {
        // With no trash name there is nothing safe to restore, so the row
        // must not linger as if the delete had not happened.
        _refresh();
        _setStatus('Deleted $name', error: false);
      }
    } on ApiException catch (e) {
      _setStatus(e.message, error: true);
    }
  }

  Future<void> _restore(String path, String name) async {
    final trashName = _trashed[path];
    if (trashName == null) return;
    try {
      await ref.read(driveRepositoryProvider).restore(trashName);
      if (!mounted) return;
      setState(() => _trashed.remove(path));
      _refresh();
      _setStatus('Restored $name', error: false);
    } on ApiException catch (e) {
      _setStatus(e.message, error: true);
    }
  }

  Future<String?> _promptText({
    required String title,
    required String hint,
    String initial = '',
    String confirmTooltip = 'Confirm',
  }) => _showSaoDialog<String>(
    context,
    builder: (_) => _TextPromptWindow(
      title: title,
      hint: hint,
      initial: initial,
      confirmTooltip: confirmTooltip,
    ),
  );

  @override
  Widget build(BuildContext context) {
    final sao = context.sao;
    final path = ref.watch(drivePathProvider);
    final hidden = ref.watch(driveShowHiddenProvider);
    final online = ref.watch(driveOnlineProvider).isOnline;
    final listing = ref.watch(
      driveListingProvider((path: path, hidden: hidden)),
    );
    final fetchedAt = listing.value?.fetchedAt;
    final status = _status;

    return ColoredBox(
      color: sao.canvas,
      child: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 10, 12, 6),
              child: Row(
                spacing: 8,
                children: [
                  const SaoSectionLabel('Drive'),
                  const Spacer(),
                  _GlyphRing(
                    key: const ValueKey('drive-refresh'),
                    glyph: _Glyph.refresh,
                    onTap: () => ref.invalidate(
                      driveListingProvider((path: path, hidden: hidden)),
                    ),
                  ),
                  _GlyphRing(
                    key: const ValueKey('drive-upload'),
                    glyph: _Glyph.upload,
                    onTap: online ? () => _upload(path) : null,
                  ),
                  _GlyphRing(
                    key: const ValueKey('drive-new-folder'),
                    glyph: _Glyph.folderPlus,
                    onTap: online ? () => _newFolder(path) : null,
                  ),
                  _GlyphRing(
                    key: const ValueKey('drive-hidden'),
                    glyph: _Glyph.eye,
                    selected: hidden,
                    onTap: () =>
                        ref.read(driveShowHiddenProvider.notifier).toggle(),
                  ),
                ],
              ),
            ),
            _Breadcrumbs(path: path, onOpen: _open),
            if (fetchedAt != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 0, 12, 6),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: _CachedBanner(
                    key: const ValueKey('drive-cached'),
                    text: _asOf(fetchedAt),
                  ),
                ),
              ),
            if (status != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 0, 12, 6),
                child: Text(
                  status.text,
                  key: const ValueKey('drive-status'),
                  style: TextStyle(
                    fontFamily: 'SAOUI',
                    fontSize: 11,
                    color: status.error ? sao.danger : sao.muted,
                  ),
                ),
              ),
            Expanded(
              child: listing.when(
                data: (cached) => _rows(cached, path: path, online: online),
                loading: () => const _Loading(),
                error: (error, stack) => _Failure(
                  onRetry: () => ref.invalidate(
                    driveListingProvider((path: path, hidden: hidden)),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _rows(
    Cached<DriveListing> cached, {
    required String path,
    required bool online,
  }) {
    final entries = cached.value.entries;
    if (entries.isEmpty) return const _Empty('EMPTY FOLDER');
    return LayoutBuilder(
      builder: (context, constraints) {
        final wide = constraints.maxWidth >= DriveScreen.wideBreakpoint;
        return ListView(
          children: [
            for (final entry in entries)
              _EntryRow(
                key: ValueKey('drive-entry-${entry.name}'),
                entry: entry,
                trashed: _trashed.containsKey(_join(path, entry.name)),
                wide: wide,
                onTap: () => entry.isDir
                    ? _open(_join(path, entry.name))
                    : _openActions(path, entry, online: online),
                onLongPress: () => _openActions(path, entry, online: online),
              ),
          ],
        );
      },
    );
  }
}

/// The path trail: `Home` for the root (the drive is rooted at `$HOME`), then
/// one tappable segment per directory.
class _Breadcrumbs extends StatelessWidget {
  const _Breadcrumbs({required this.path, required this.onOpen});

  final String path;
  final ValueChanged<String> onOpen;

  @override
  Widget build(BuildContext context) {
    final sao = context.sao;
    final segments = path.isEmpty ? const <String>[] : path.split('/');

    Widget crumb(String label, {Key? key, VoidCallback? onTap}) {
      final current = onTap == null;
      return GestureDetector(
        key: key,
        onTap: onTap,
        behavior: HitTestBehavior.opaque,
        child: Text(
          label,
          style: TextStyle(
            fontFamily: 'SAOUI',
            fontSize: 12,
            color: current ? sao.text : sao.link,
          ),
        ),
      );
    }

    Widget separator() => Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4),
      child: Text(
        '/',
        style: TextStyle(fontFamily: 'SAOUI', fontSize: 12, color: sao.muted),
      ),
    );

    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
      child: Row(
        children: [
          crumb(
            'Home',
            key: const ValueKey('drive-crumb-root'),
            onTap: path.isEmpty ? null : () => onOpen(''),
          ),
          for (var i = 0; i < segments.length; i++) ...[
            separator(),
            crumb(
              segments[i],
              key: ValueKey('drive-crumb-$i'),
              onTap: i == segments.length - 1
                  ? null
                  : () => onOpen(segments.take(i + 1).join('/')),
            ),
          ],
        ],
      ),
    );
  }
}

/// One listing row: is_dir glyph, name, and the wide-layout metadata.
class _EntryRow extends StatelessWidget {
  const _EntryRow({
    super.key,
    required this.entry,
    required this.trashed,
    required this.wide,
    this.onTap,
    this.onLongPress,
  });

  final DriveEntry entry;
  final bool trashed;
  final bool wide;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;

  @override
  Widget build(BuildContext context) {
    final sao = context.sao;
    return GestureDetector(
      onLongPress: onLongPress,
      behavior: HitTestBehavior.opaque,
      child: SaoSelectionRow(
        leading: _EntryGlyph(isDir: entry.isDir),
        label: entry.name,
        onTap: onTap,
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          spacing: 10,
          children: [
            if (trashed) Text('TRASHED', style: _metaStyle(sao.selection)),
            if (wide) ...[
              if (!entry.isDir)
                Text(_sizeLabel(entry.size), style: _metaStyle(sao.muted)),
              Text(
                _modifiedLabel(entry.modified),
                style: _metaStyle(sao.muted),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Folder or document outline, painted (the app ships no icon font).
class _EntryGlyph extends StatelessWidget {
  const _EntryGlyph({required this.isDir});

  final bool isDir;

  @override
  Widget build(BuildContext context) => SizedBox(
    width: 14,
    height: 14,
    child: CustomPaint(
      painter: _EntryGlyphPainter(isDir: isDir, color: context.sao.text),
    ),
  );
}

class _EntryGlyphPainter extends CustomPainter {
  const _EntryGlyphPainter({required this.isDir, required this.color});

  final bool isDir;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    final stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.1
      ..strokeJoin = StrokeJoin.round
      ..strokeCap = StrokeCap.round;

    if (isDir) {
      canvas.drawPath(
        Path()
          ..moveTo(w * .1, h * .28)
          ..lineTo(w * .4, h * .28)
          ..lineTo(w * .48, h * .38)
          ..lineTo(w * .9, h * .38)
          ..lineTo(w * .9, h * .8)
          ..lineTo(w * .1, h * .8)
          ..close(),
        stroke,
      );
      return;
    }

    canvas.drawRect(Rect.fromLTWH(w * .2, h * .12, w * .6, h * .76), stroke);
    // Folded corner.
    canvas.drawPath(
      Path()
        ..moveTo(w * .62, h * .12)
        ..lineTo(w * .8, h * .3)
        ..lineTo(w * .62, h * .3)
        ..close(),
      stroke,
    );
    // Two text lines.
    canvas.drawLine(Offset(w * .32, h * .48), Offset(w * .68, h * .48), stroke);
    canvas.drawLine(Offset(w * .32, h * .64), Offset(w * .6, h * .64), stroke);
  }

  @override
  bool shouldRepaint(_EntryGlyphPainter oldDelegate) =>
      oldDelegate.isDir != isDir || oldDelegate.color != color;
}

/// The prompt window behind "new folder" and "copy/move to".
class _TextPromptWindow extends StatefulWidget {
  const _TextPromptWindow({
    required this.title,
    required this.hint,
    required this.initial,
    required this.confirmTooltip,
  });

  final String title;
  final String hint;
  final String initial;
  final String confirmTooltip;

  @override
  State<_TextPromptWindow> createState() => _TextPromptWindowState();
}

class _TextPromptWindowState extends State<_TextPromptWindow> {
  late final TextEditingController _text = TextEditingController(
    text: widget.initial,
  );

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  void _confirm() => Navigator.of(context).pop(_text.text);

  @override
  Widget build(BuildContext context) {
    final sao = context.sao;
    return SaoWindow(
      title: widget.title,
      confirmTooltip: widget.confirmTooltip,
      cancelTooltip: 'Cancel',
      onConfirm: _confirm,
      onCancel: () => Navigator.of(context).pop(),
      child: TextField(
        key: const ValueKey('drive-prompt-field'),
        controller: _text,
        autofocus: true,
        onSubmitted: (_) => _confirm(),
        style: TextStyle(fontFamily: 'SAOUI', fontSize: 13, color: sao.text),
        decoration: InputDecoration(hintText: widget.hint),
      ),
    );
  }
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

/// `as of HH:MM`: the age of cached data, never shown for live results.
String _asOf(DateTime fetchedAt) {
  final at = fetchedAt.toLocal();
  final h = at.hour.toString().padLeft(2, '0');
  final m = at.minute.toString().padLeft(2, '0');
  return 'as of $h:$m';
}

/// `MM-DD HH:MM` of a daemon timestamp, or the raw string when unparseable.
String _modifiedLabel(String raw) {
  final at = DateTime.tryParse(raw);
  if (at == null) return raw;
  String two(int n) => n.toString().padLeft(2, '0');
  return '${two(at.month)}-${two(at.day)} ${two(at.hour)}:${two(at.minute)}';
}

/// A daemon byte count in the shortest readable unit.
String _sizeLabel(int bytes) {
  if (bytes < 1024) return '${bytes}B';
  if (bytes < 1024 * 1024) {
    final kb = bytes / 1024;
    return kb < 10 ? '${kb.toStringAsFixed(1)}K' : '${kb.round()}K';
  }
  if (bytes < 1024 * 1024 * 1024) {
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)}M';
  }
  return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(1)}G';
}

TextStyle _metaStyle(Color color) =>
    TextStyle(fontFamily: 'SAOUI', fontSize: 9, letterSpacing: 1, color: color);

/// A hairline ring around a small painted glyph.
class _GlyphRing extends StatelessWidget {
  const _GlyphRing({
    super.key,
    required this.glyph,
    this.onTap,
    this.selected = false,
  });

  static const _size = 28.0;

  final _Glyph glyph;
  final VoidCallback? onTap;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    final sao = context.sao;
    final color = onTap == null
        ? sao.muted
        : selected
        ? sao.onSelection
        : sao.text;
    return GestureDetector(
      onTap: withClick(onTap),
      behavior: HitTestBehavior.opaque,
      child: Container(
        width: _size,
        height: _size,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: selected ? sao.selection : Colors.transparent,
          border: Border.all(color: selected ? sao.selection : sao.hairline),
        ),
        child: CustomPaint(
          painter: _GlyphPainter(glyph: glyph, color: color),
        ),
      ),
    );
  }
}

enum _Glyph { refresh, upload, folderPlus, eye }

class _GlyphPainter extends CustomPainter {
  const _GlyphPainter({required this.glyph, required this.color});

  final _Glyph glyph;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final center = size.center(Offset.zero);
    final stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.3
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    switch (glyph) {
      case _Glyph.refresh:
        final radius = size.shortestSide * 0.28;
        final rect = Rect.fromCircle(center: center, radius: radius);
        const start = -math.pi / 2;
        const sweep = math.pi * 1.5;
        canvas.drawArc(rect, start, sweep, false, stroke);
        final tip = center + Offset(math.cos(start), math.sin(start)) * radius;
        final head = radius * 0.55;
        canvas.drawPath(
          Path()
            ..moveTo(tip.dx + head, tip.dy)
            ..lineTo(tip.dx - head * 0.2, tip.dy - head)
            ..lineTo(tip.dx - head * 0.2, tip.dy + head)
            ..close(),
          Paint()..color = color,
        );
      case _Glyph.upload:
        final r = size.shortestSide * 0.26;
        final tip = center - Offset(0, r);
        canvas.drawLine(center + Offset(0, r), tip, stroke);
        canvas.drawLine(tip, tip + Offset(-r * 0.55, r * 0.55), stroke);
        canvas.drawLine(tip, tip + Offset(r * 0.55, r * 0.55), stroke);
        canvas.drawLine(
          center + Offset(-r, r * 1.3),
          center + Offset(r, r * 1.3),
          stroke,
        );
      case _Glyph.folderPlus:
        final w = size.width;
        final h = size.height;
        canvas.drawPath(
          Path()
            ..moveTo(w * .16, h * .34)
            ..lineTo(w * .42, h * .34)
            ..lineTo(w * .5, h * .44)
            ..lineTo(w * .84, h * .44)
            ..lineTo(w * .84, h * .76)
            ..lineTo(w * .16, h * .76)
            ..close(),
          stroke,
        );
        final plus = size.shortestSide * 0.16;
        final at = Offset(w * .5, h * .6);
        canvas.drawLine(at - Offset(plus, 0), at + Offset(plus, 0), stroke);
        canvas.drawLine(at - Offset(0, plus), at + Offset(0, plus), stroke);
      case _Glyph.eye:
        final w = size.shortestSide * 0.36;
        final h = size.shortestSide * 0.22;
        canvas.drawPath(
          Path()
            ..moveTo(center.dx - w, center.dy)
            ..quadraticBezierTo(
              center.dx,
              center.dy - h * 1.8,
              center.dx + w,
              center.dy,
            )
            ..quadraticBezierTo(
              center.dx,
              center.dy + h * 1.8,
              center.dx - w,
              center.dy,
            ),
          stroke,
        );
        canvas.drawCircle(center, h * 0.55, Paint()..color = color);
    }
  }

  @override
  bool shouldRepaint(_GlyphPainter oldDelegate) =>
      oldDelegate.glyph != glyph || oldDelegate.color != color;
}

/// Bordered `as of HH:MM` label of cached data.
class _CachedBanner extends StatelessWidget {
  const _CachedBanner({super.key, required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    final sao = context.sao;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(border: Border.all(color: sao.hairline)),
      child: Text(text, style: _metaStyle(sao.muted)),
    );
  }
}

class _Loading extends StatelessWidget {
  const _Loading();

  @override
  Widget build(BuildContext context) => Center(
    child: Text(
      'LOADING',
      style: TextStyle(
        fontFamily: 'SAOUI',
        fontSize: 11,
        letterSpacing: 2,
        color: context.sao.muted,
      ),
    ),
  );
}

class _Empty extends StatelessWidget {
  const _Empty(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Center(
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

class _Failure extends StatelessWidget {
  const _Failure({required this.onRetry});

  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final sao = context.sao;
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        spacing: 10,
        children: [
          Text(
            'DRIVE UNAVAILABLE',
            style: TextStyle(
              fontFamily: 'SAOUI',
              fontSize: 11,
              letterSpacing: 2,
              color: sao.danger,
            ),
          ),
          _GlyphRing(glyph: _Glyph.refresh, onTap: onRetry),
        ],
      ),
    );
  }
}
