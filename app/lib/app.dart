import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:asuna/core/settings/settings_repository.dart';
import 'package:asuna/features/assistant/assistant_host.dart';
import 'package:asuna/features/root_screen.dart';
import 'package:asuna/features/settings/settings_providers.dart';
import 'package:asuna/ui/theme/sao_theme.dart';

/// The system chrome for the whole app.
///
/// The area behind the status bar stays dark on every screen (the shell's
/// black top bar, the call screen's SAO canvas, the gate over the SAO navy),
/// so the status icons must be light: Android defaults to dark icons, which
/// vanish on that background. The navigation bar continues the app's dark
/// chrome, with light icons to match.
final SystemUiOverlayStyle appSystemUiOverlayStyle = SystemUiOverlayStyle(
  statusBarColor: Colors.transparent,
  // Android reads iconBrightness; iOS-style platforms read statusBarBrightness
  // (a dark status bar means light content).
  statusBarIconBrightness: Brightness.light,
  statusBarBrightness: Brightness.dark,
  systemNavigationBarColor: SaoColors.dark.canvas,
  systemNavigationBarIconBrightness: Brightness.light,
  systemNavigationBarDividerColor: Colors.transparent,
  systemStatusBarContrastEnforced: false,
  systemNavigationBarContrastEnforced: false,
);

/// The app: SAO theming (following the saved setting) over the root screen.
class AsunaApp extends ConsumerWidget {
  const AsunaApp({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = ref.watch(themeModeProvider);
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: appSystemUiOverlayStyle,
      child: MaterialApp(
        title: 'Asuna',
        debugShowCheckedModeBanner: false,
        theme: Sao.light,
        darkTheme: Sao.dark,
        themeMode: switch (theme) {
          AppThemeMode.system => ThemeMode.system,
          AppThemeMode.light => ThemeMode.light,
          AppThemeMode.dark => ThemeMode.dark,
        },
        // MaterialApp's fallback text style is red monospace with a yellow
        // double underline - a warning for text that is not under a Material.
        // The SAO shell has no Scaffold by design, so that warning shows up as
        // stray yellow underlines under ordinary labels. Give the app a real
        // default instead; Material widgets still install their own style.
        builder: (context, child) => DefaultTextStyle(
          style: Theme.of(context).textTheme.bodyMedium!
              .copyWith(decoration: TextDecoration.none),
          child: child ?? const SizedBox.shrink(),
        ),
        // The assistant host sits above the root so a Home long-press,
        // selected text or a share opens the quick sheet over anything.
        home: const AssistantHost(child: RootScreen()),
      ),
    );
  }
}
