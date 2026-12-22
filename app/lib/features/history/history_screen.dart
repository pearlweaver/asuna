import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_svg/flutter_svg.dart';

import 'package:asuna/data/models/history.dart';
import 'package:asuna/data/repositories/cached.dart';
import 'package:asuna/core/audio/sfx.dart';
import 'package:asuna/ui/theme/sao_theme.dart';
import 'package:asuna/ui/widgets/panel.dart';
import 'package:asuna/ui/widgets/section_label.dart';
import 'package:asuna/ui/widgets/selection_bar.dart';

import 'history_providers.dart';

/// The read-only history browser.
///
/// Wide layouts are a master/detail pair (day list beside the open day); narrow
/// layouts push the day over the list. Every block is a SAO widget: rows are
/// [SaoSelectionRow]s, exchanges are [SaoPanel]s and the ring actions paint
/// their glyphs because the app runs with `uses-material-design: false`.
class HistoryScreen extends ConsumerWidget {
  const HistoryScreen({super.key, this.onOpenFile, this.onReplayVoice});

  /// Below this width the detail is pushed instead of shown beside the list.
  static const double wideBreakpoint = 900;

  /// Called when a logged file reference is tapped; the browser itself has no
  /// downloader, the shell supplies one.
  final void Function(FileRef file)? onOpenFile;

  /// Called when the replay ring of a voice exchange is tapped.
  final void Function(String voice)? onReplayVoice;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final sao = context.sao;
    final selected = ref.watch(selectedHistoryDayProvider);

    void open(String day) =>
        ref.read(selectedHistoryDayProvider.notifier).select(day);

    return ColoredBox(
      color: sao.canvas,
      child: SafeArea(
        child: LayoutBuilder(
          builder: (context, constraints) {
            final wide = constraints.maxWidth >= wideBreakpoint;
            if (wide) {
              return Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  SizedBox(
                    width: 260,
                    child: _DayListPane(selected: selected, onOpen: open),
                  ),
                  Container(width: 1, color: sao.hairline),
                  Expanded(
                    child: _DetailPane(
                      day: selected,
                      showBack: false,
                      onOpenFile: onOpenFile,
                      onReplayVoice: onReplayVoice,
                    ),
                  ),
                ],
              );
            }
            return _DayListPane(
              selected: selected,
              onOpen: (day) {
                open(day);
                Navigator.of(context).push(_detailRoute(day));
              },
            );
          },
        ),
      ),
    );
  }

  /// Fades the pushed day in over the list; no Material chrome is involved.
  PageRoute<void> _detailRoute(String day) {
    return PageRouteBuilder<void>(
      pageBuilder: (context, animation, secondaryAnimation) => SafeArea(
        child: _DetailPane(
          day: day,
          showBack: true,
          onOpenFile: onOpenFile,
          onReplayVoice: onReplayVoice,
        ),
      ),
      transitionsBuilder: (context, animation, secondaryAnimation, child) =>
          FadeTransition(opacity: animation, child: child),
    );
  }
}

/// The left pane: the day list, newest first, with a ring to reload it.
class _DayListPane extends ConsumerWidget {
  const _DayListPane({required this.selected, required this.onOpen});

  final String? selected;
  final ValueChanged<String> onOpen;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final days = ref.watch(historyDaysProvider);
    final fetchedAt = days.value?.fetchedAt;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 12, 14, 8),
          child: Row(
            children: [
              const SaoSectionLabel('HISTORY'),
              const Spacer(),
              _GlyphRing(
                key: const ValueKey('history-days-refresh'),
                glyph: _Glyph.refresh,
                onTap: () => ref.invalidate(historyDaysProvider),
              ),
            ],
          ),
        ),
        if (fetchedAt != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 0, 14, 8),
            child: Align(
              alignment: Alignment.centerLeft,
              child: _CachedBanner(
                key: const ValueKey('history-days-cached'),
                text: _asOf(fetchedAt),
              ),
            ),
          ),
        Expanded(
          child: days.when(
            data: (cached) => _dayRows(cached),
            loading: () => const _Loading(),
            error: (error, stack) =>
                _Failure(onRetry: () => ref.invalidate(historyDaysProvider)),
          ),
        ),
      ],
    );
  }

  Widget _dayRows(Cached<List<String>> cached) {
    final days = [...cached.value]..sort((a, b) => b.compareTo(a));
    if (days.isEmpty) return const _Empty('NO HISTORY');
    return ListView(
      children: [
        for (final day in days)
          SaoSelectionRow(
            key: ValueKey('history-day-$day'),
            label: day,
            selected: day == selected,
            showConnector: true,
            onTap: () => onOpen(day),
          ),
      ],
    );
  }
}

/// The right pane: the open day's header and its exchange blocks.
class _DetailPane extends ConsumerWidget {
  const _DetailPane({
    required this.day,
    required this.showBack,
    this.onOpenFile,
    this.onReplayVoice,
  });

  final String? day;
  final bool showBack;
  final void Function(FileRef file)? onOpenFile;
  final void Function(String voice)? onReplayVoice;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final sao = context.sao;
    final day = this.day;
    if (day == null) {
      return ColoredBox(color: sao.canvas, child: const _Empty('SELECT A DAY'));
    }

    final entries = ref.watch(historyDayProvider(day));
    final fetchedAt = entries.value?.fetchedAt;
    final today = _isoDate(ref.watch(clockProvider).now()) == day;
    final tierFilter = ref.watch(historyTierFilterProvider);

    return ColoredBox(
      color: sao.canvas,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
            child: Row(
              children: [
                if (showBack) ...[
                  _GlyphRing(
                    key: const ValueKey('history-back'),
                    glyph: _Glyph.back,
                    onTap: () => Navigator.of(context).maybePop(),
                  ),
                  const SizedBox(width: 10),
                ],
                Text(day, style: Theme.of(context).textTheme.titleMedium),
                if (today) ...[const SizedBox(width: 8), const _TodayTag()],
                const Spacer(),
                _GlyphRing(
                  key: const ValueKey('history-refresh'),
                  glyph: _Glyph.refresh,
                  onTap: () => ref.invalidate(historyDayProvider(day)),
                ),
              ],
            ),
          ),
          if (fetchedAt != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
              child: Align(
                alignment: Alignment.centerLeft,
                child: _CachedBanner(
                  key: const ValueKey('history-cached'),
                  text: _asOf(fetchedAt),
                ),
              ),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
            child: Row(
              spacing: 6,
              children: [
                for (final option in const <int?>[null, 1, 2])
                  _TierFilterChip(
                    key: ValueKey('history-filter-${option ?? 'all'}'),
                    label: option == null ? 'ALL' : 'TIER $option',
                    selected: tierFilter == option,
                    onTap: () => ref
                        .read(historyTierFilterProvider.notifier)
                        .select(option),
                  ),
              ],
            ),
          ),
          Expanded(
            child: entries.when(
              data: (cached) => _entries(cached.value, tierFilter),
              loading: () => const _Loading(),
              error: (error, stack) => _Failure(
                onRetry: () => ref.invalidate(historyDayProvider(day)),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _entries(List<HistoryEntry> entries, int? tierFilter) {
    final visible = tierFilter == null
        ? entries
        : [
            for (final entry in entries)
              if (entry.tier == tierFilter) entry,
          ];
    if (visible.isEmpty) return const _Empty('NO EXCHANGES');
    return ListView.builder(
      padding: const EdgeInsets.all(12),
      itemCount: visible.length,
      itemBuilder: (context, index) => Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: _EntryPanel(
          key: ValueKey('history-entry-$index'),
          entry: visible[index],
          onOpenFile: onOpenFile,
          onReplayVoice: onReplayVoice,
        ),
      ),
    );
  }
}

/// One tier filter chip: hairline when off, amber when on.
class _TierFilterChip extends StatelessWidget {
  const _TierFilterChip({
    super.key,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final sao = context.sao;
    return GestureDetector(
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
        decoration: BoxDecoration(
          color: selected ? sao.selection : Colors.transparent,
          border: Border.all(color: selected ? sao.selection : sao.hairline),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontFamily: 'SAOUI',
            fontSize: 9,
            letterSpacing: 1,
            color: selected ? sao.onSelection : sao.muted,
          ),
        ),
      ),
    );
  }
}

/// One logged exchange: metadata line, input, response and media affordances.
class _EntryPanel extends StatelessWidget {
  const _EntryPanel({
    super.key,
    required this.entry,
    this.onOpenFile,
    this.onReplayVoice,
  });

  final HistoryEntry entry;
  final void Function(FileRef file)? onOpenFile;
  final void Function(String voice)? onReplayVoice;

  @override
  Widget build(BuildContext context) {
    final sao = context.sao;
    final file = entry.file;
    final voice = entry.voice;
    return SaoPanel(
      padding: const EdgeInsets.all(10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 6,
        children: [
          Row(
            children: [
              Text(entry.time, style: _metaStyle(sao.muted)),
              const SizedBox(width: 8),
              _TierBadge(tier: entry.tier),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  entry.source.toUpperCase(),
                  overflow: TextOverflow.ellipsis,
                  style: _metaStyle(sao.muted),
                ),
              ),
            ],
          ),
          if (entry.input.isNotEmpty)
            Text(
              entry.input,
              style: TextStyle(
                fontFamily: 'SAOUI',
                fontSize: 12,
                height: 1.3,
                fontStyle: FontStyle.italic,
                color: sao.muted,
              ),
            ),
          if (entry.response.isNotEmpty)
            Text(
              entry.response,
              style: TextStyle(
                fontFamily: 'SAOUI',
                fontSize: 13,
                height: 1.35,
                color: sao.text,
              ),
            ),
          if (file != null)
            _FileLink(
              file: file,
              onTap: onOpenFile == null ? null : () => onOpenFile!(file),
            ),
          if (voice != null)
            _VoiceRing(
              voice: voice,
              onTap: onReplayVoice == null ? null : () => onReplayVoice!(voice),
            ),
        ],
      ),
    );
  }
}

/// The `T1` / `T2` marker, matching the chat transcript's badge.
class _TierBadge extends StatelessWidget {
  const _TierBadge({required this.tier});

  final int tier;

  @override
  Widget build(BuildContext context) {
    final sao = context.sao;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
      decoration: BoxDecoration(border: Border.all(color: sao.selection)),
      child: Text(
        'T$tier',
        style: TextStyle(
          fontFamily: 'SAOUI',
          fontSize: 8,
          letterSpacing: 1,
          color: sao.selection,
        ),
      ),
    );
  }
}

/// A logged file reference, styled as a link row.
class _FileLink extends StatelessWidget {
  const _FileLink({required this.file, this.onTap});

  final FileRef file;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final sao = context.sao;
    return GestureDetector(
      key: ValueKey('history-file-${file.id}'),
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: Row(
        children: [
          SvgPicture.asset('assets/icons/drive.svg', width: 13, height: 13),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              file.filename,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontFamily: 'SAOUI',
                fontSize: 11,
                color: sao.link,
                decoration: TextDecoration.underline,
                decorationColor: sao.link,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// The replay affordance of an exchange that stored a voice clip.
class _VoiceRing extends StatelessWidget {
  const _VoiceRing({required this.voice, this.onTap});

  final String voice;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      spacing: 6,
      children: [
        _GlyphRing(
          key: ValueKey('history-voice-$voice'),
          glyph: _Glyph.play,
          size: 24,
          onTap: onTap,
        ),
        Text('VOICE', style: _metaStyle(context.sao.muted)),
      ],
    );
  }
}

/// `as of HH:MM`: the age of cached data, never shown for live results.
String _asOf(DateTime fetchedAt) {
  final at = fetchedAt.toLocal();
  final h = at.hour.toString().padLeft(2, '0');
  final m = at.minute.toString().padLeft(2, '0');
  return 'as of $h:$m';
}

String _isoDate(DateTime at) {
  final y = at.year.toString().padLeft(4, '0');
  final m = at.month.toString().padLeft(2, '0');
  final d = at.day.toString().padLeft(2, '0');
  return '$y-$m-$d';
}

TextStyle _metaStyle(Color color) =>
    TextStyle(fontFamily: 'SAOUI', fontSize: 9, letterSpacing: 1, color: color);

/// Marks the open day as the current one, per the injected [Clock].
class _TodayTag extends StatelessWidget {
  const _TodayTag();

  @override
  Widget build(BuildContext context) {
    final sao = context.sao;
    return Container(
      key: const ValueKey('history-today'),
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
      decoration: BoxDecoration(border: Border.all(color: sao.hairlineStrong)),
      child: Text(
        'TODAY',
        style: TextStyle(
          fontFamily: 'SAOUI',
          fontSize: 8,
          letterSpacing: 1,
          // hairlineStrong is a border tone (~2:1 as text); muted is readable.
          color: sao.muted,
        ),
      ),
    );
  }
}

/// A hairline ring around a small painted glyph.
///
/// The glyphs are painted, like the confirm/cancel actions of the SAO window
/// chrome, because no matching SVG exists and the app ships without the
/// Material icon font.
class _GlyphRing extends StatelessWidget {
  const _GlyphRing({
    super.key,
    required this.glyph,
    this.onTap,
    this.size = 28,
  });

  final _Glyph glyph;
  final VoidCallback? onTap;
  final double size;

  @override
  Widget build(BuildContext context) {
    final sao = context.sao;
    return GestureDetector(
      onTap: withClick(onTap),
      behavior: HitTestBehavior.opaque,
      child: Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          border: Border.all(color: sao.hairline),
        ),
        child: Transform.scale(
          scale: 1.6,
          child: CustomPaint(
            painter: _GlyphPainter(
              glyph: glyph,
              color: onTap == null ? sao.muted : sao.text,
            ),
          ),
        ),
      ),
    );
  }
}

enum _Glyph { back, play, refresh }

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
      ..strokeCap = StrokeCap.round;

    switch (glyph) {
      case _Glyph.back:
        final w = size.shortestSide * 0.12;
        canvas.drawPath(
          Path()
            ..moveTo(center.dx + w, center.dy - w)
            ..lineTo(center.dx - w, center.dy)
            ..lineTo(center.dx + w, center.dy + w),
          stroke,
        );
      case _Glyph.play:
        final r = size.shortestSide * 0.16;
        canvas.drawPath(
          Path()
            ..moveTo(center.dx - r * 0.5, center.dy - r)
            ..lineTo(center.dx - r * 0.5, center.dy + r)
            ..lineTo(center.dx + r, center.dy)
            ..close(),
          Paint()..color = color,
        );
      case _Glyph.refresh:
        final radius = size.shortestSide * 0.2;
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
            'HISTORY UNAVAILABLE',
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
