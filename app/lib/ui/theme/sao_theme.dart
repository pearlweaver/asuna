// SAO design tokens — light (Aincrad) and dark (Aincrad night) variants.
// Derived from the SAO_All-in-one v4.000 vector pack; contrast figures measured,
// not eyeballed. Radius is always 0, elevation is never used: depth comes from
// a 1px hairline plus an outer glow.

import 'package:flutter/material.dart';

@immutable
class SaoColors extends ThemeExtension<SaoColors> {
  const SaoColors({
    required this.canvas,
    required this.panel,
    required this.panelEdge,
    required this.hairline,
    required this.hairlineStrong,
    required this.text,
    required this.muted,
    required this.selection,
    required this.onSelection,
    required this.link,
    required this.danger,
    required this.gaugeFull,
    required this.gaugeEmpty,
    required this.glow,
    required this.isDark,
  });

  final Color canvas;
  final Color panel;
  final Color panelEdge;
  final Color hairline;
  final Color hairlineStrong;
  final Color text;
  final Color muted;
  final Color selection;
  final Color onSelection;
  final Color link;
  final Color danger;
  final Color gaugeFull;
  final Color gaugeEmpty;
  final Color glow;
  final bool isDark;

  static const light = SaoColors(
    canvas: Color(0xFFFBFBFB),
    panel: Color(0xFFFFFFFF),
    panelEdge: Color(0xFFC9C9C9),
    hairline: Color(0xFFC9C9C9),
    hairlineStrong: Color(0xFFB0B0B0),
    text: Color(0xFF4D4D4D),
    muted: Color(0xFF6E7276),
    selection: Color(0xFFEBA601),
    onSelection: Color(0xFF2A2A2A),
    link: Color(0xFF3278BE),
    danger: Color(0xFFC82864),
    gaugeFull: Color(0xFFC5C525),
    gaugeEmpty: Color(0xFFAE0750),
    glow: Color(0x14EBA601),
    isDark: false,
  );

  static const dark = SaoColors(
    canvas: Color(0xFF0E1626),
    panel: Color(0xFF16223A),
    panelEdge: Color(0xFF3A5A82),
    hairline: Color(0xFF2E4A6E),
    hairlineStrong: Color(0xFF7FB2D9),
    text: Color(0xFFE8F0F8),
    muted: Color(0xFF8CA3BC),
    selection: Color(0xFFEBA601),
    onSelection: Color(0xFF12182A),
    link: Color(0xFF4FA8E0),
    danger: Color(0xFFF26B95),
    gaugeFull: Color(0xFFD6DC3A),
    gaugeEmpty: Color(0xFFD6165E),
    glow: Color(0x1F7FB2D9),
    isDark: true,
  );

  @override
  SaoColors copyWith({
    Color? canvas,
    Color? panel,
    Color? panelEdge,
    Color? hairline,
    Color? hairlineStrong,
    Color? text,
    Color? muted,
    Color? selection,
    Color? onSelection,
    Color? link,
    Color? danger,
    Color? gaugeFull,
    Color? gaugeEmpty,
    Color? glow,
    bool? isDark,
  }) {
    return SaoColors(
      canvas: canvas ?? this.canvas,
      panel: panel ?? this.panel,
      panelEdge: panelEdge ?? this.panelEdge,
      hairline: hairline ?? this.hairline,
      hairlineStrong: hairlineStrong ?? this.hairlineStrong,
      text: text ?? this.text,
      muted: muted ?? this.muted,
      selection: selection ?? this.selection,
      onSelection: onSelection ?? this.onSelection,
      link: link ?? this.link,
      danger: danger ?? this.danger,
      gaugeFull: gaugeFull ?? this.gaugeFull,
      gaugeEmpty: gaugeEmpty ?? this.gaugeEmpty,
      glow: glow ?? this.glow,
      isDark: isDark ?? this.isDark,
    );
  }

  @override
  SaoColors lerp(covariant SaoColors? other, double t) {
    if (other == null) return this;
    return SaoColors(
      canvas: Color.lerp(canvas, other.canvas, t)!,
      panel: Color.lerp(panel, other.panel, t)!,
      panelEdge: Color.lerp(panelEdge, other.panelEdge, t)!,
      hairline: Color.lerp(hairline, other.hairline, t)!,
      hairlineStrong: Color.lerp(hairlineStrong, other.hairlineStrong, t)!,
      text: Color.lerp(text, other.text, t)!,
      muted: Color.lerp(muted, other.muted, t)!,
      selection: Color.lerp(selection, other.selection, t)!,
      onSelection: Color.lerp(onSelection, other.onSelection, t)!,
      link: Color.lerp(link, other.link, t)!,
      danger: Color.lerp(danger, other.danger, t)!,
      gaugeFull: Color.lerp(gaugeFull, other.gaugeFull, t)!,
      gaugeEmpty: Color.lerp(gaugeEmpty, other.gaugeEmpty, t)!,
      glow: Color.lerp(glow, other.glow, t)!,
      isDark: t < 0.5 ? isDark : other.isDark,
    );
  }
}

class Sao {
  static const font = 'SAOUI';

  static ThemeData get light => _build(SaoColors.light);
  static ThemeData get dark => _build(SaoColors.dark);

  static ThemeData _build(SaoColors c) {
    final base = c.isDark ? ThemeData.dark() : ThemeData.light();

    final textTheme = base.textTheme
        .apply(fontFamily: font, bodyColor: c.text, displayColor: c.text)
        .copyWith(
          headlineSmall: TextStyle(
            fontFamily: font,
            fontSize: 24,
            height: 1.2,
            color: c.text,
          ),
          titleMedium: TextStyle(
            fontFamily: font,
            fontSize: 15,
            height: 1.2,
            color: c.text,
          ),
          bodyMedium: TextStyle(
            fontFamily: font,
            fontSize: 13,
            height: 1.35,
            color: c.text,
          ),
          bodySmall: TextStyle(
            fontFamily: font,
            fontSize: 12,
            height: 1.3,
            color: c.muted,
          ),
          labelSmall: TextStyle(
            fontFamily: font,
            fontSize: 10,
            height: 1.2,
            color: c.muted,
            letterSpacing: 0.6,
          ),
        );

    return base.copyWith(
      scaffoldBackgroundColor: c.canvas,
      canvasColor: c.canvas,
      textTheme: textTheme,
      splashFactory: NoSplash.splashFactory,
      splashColor: Colors.transparent,
      highlightColor: Colors.transparent,
      hoverColor: c.selection.withValues(alpha: 0.12),
      visualDensity: VisualDensity.compact,
      colorScheme: base.colorScheme.copyWith(
        primary: c.selection,
        onPrimary: c.onSelection,
        secondary: c.link,
        onSecondary: c.panel,
        error: c.danger,
        surface: c.panel,
        onSurface: c.text,
      ),
      dividerTheme: DividerThemeData(color: c.hairline, thickness: 1, space: 1),
      iconTheme: IconThemeData(color: c.text, size: 18),
      scrollbarTheme: ScrollbarThemeData(
        thickness: WidgetStateProperty.all(4),
        radius: Radius.zero,
        thumbColor: WidgetStateProperty.resolveWith(
          (s) =>
              s.contains(WidgetState.hovered) ? c.hairlineStrong : c.hairline,
        ),
        crossAxisMargin: 2,
      ),
      tooltipTheme: TooltipThemeData(
        decoration: BoxDecoration(
          color: c.panel,
          border: Border.all(color: c.hairlineStrong),
        ),
        textStyle: TextStyle(fontFamily: font, fontSize: 12, color: c.text),
        waitDuration: const Duration(milliseconds: 400),
      ),
      inputDecorationTheme: InputDecorationTheme(
        isDense: true,
        filled: true,
        fillColor: c.panel,
        hintStyle: TextStyle(fontFamily: font, fontSize: 13, color: c.muted),
        contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.zero,
          borderSide: BorderSide(color: c.hairlineStrong),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.zero,
          borderSide: BorderSide(color: c.hairline),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.zero,
          borderSide: BorderSide(color: c.hairlineStrong, width: 1),
        ),
      ),
      extensions: [c],
    );
  }
}

extension SaoLookup on BuildContext {
  SaoColors get sao => Theme.of(this).extension<SaoColors>()!;

  /// Panel surface: hairline border, no elevation, glow instead of shadow.
  BoxDecoration get saoPanel => BoxDecoration(
    color: sao.panel,
    border: Border.all(color: sao.panelEdge),
    boxShadow: [BoxShadow(color: sao.glow, blurRadius: 24, spreadRadius: 0)],
  );
}

extension SaoAccentText on SaoColors {
  /// Amber that stays readable as *text*.
  ///
  /// The fill tone (#EBA601) is ~2:1 on light surfaces and fails AA, so light
  /// mode uses a darker amber for text while fills and borders keep the
  /// reference color.
  Color get selectionText => isDark ? selection : const Color(0xFF8F6200);
}
