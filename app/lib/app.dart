import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:perla/core/settings/settings_repository.dart';
import 'package:perla/features/root_screen.dart';
import 'package:perla/features/settings/settings_providers.dart';
import 'package:perla/ui/theme/sao_theme.dart';

/// The app: SAO theming (following the saved setting) over the root screen.
class PerlaApp extends ConsumerWidget {
  const PerlaApp({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = ref.watch(themeModeProvider);
    return MaterialApp(
      title: 'Perla',
      debugShowCheckedModeBanner: false,
      theme: Sao.light,
      darkTheme: Sao.dark,
      themeMode: switch (theme) {
        AppThemeMode.system => ThemeMode.system,
        AppThemeMode.light => ThemeMode.light,
        AppThemeMode.dark => ThemeMode.dark,
      },
      home: const RootScreen(),
    );
  }
}
