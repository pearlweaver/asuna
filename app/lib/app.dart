import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:asuna/core/settings/settings_repository.dart';
import 'package:asuna/features/root_screen.dart';
import 'package:asuna/features/settings/settings_providers.dart';
import 'package:asuna/ui/theme/sao_theme.dart';

/// The app: SAO theming (following the saved setting) over the root screen.
class AsunaApp extends ConsumerWidget {
  const AsunaApp({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = ref.watch(themeModeProvider);
    return MaterialApp(
      title: 'Asuna',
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
