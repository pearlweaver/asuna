import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:asuna/core/auth/auth_controller.dart';
import 'package:asuna/core/settings/settings_repository.dart';

import 'gate_screen.dart';

/// The Link Start gate, wired from the app-wide auth and settings providers.
final gateScreenProvider = Provider<GateScreen>(
  (ref) => GateScreen(
    auth: ref.watch(authControllerProvider),
    settings: ref.watch(settingsRepositoryProvider),
  ),
);
