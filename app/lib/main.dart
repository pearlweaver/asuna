import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'package:asuna/app.dart';
import 'package:asuna/core/audio/sfx.dart';
import 'package:asuna/core/clock.dart';
import 'package:asuna/core/notifications/flutter_notification_backend.dart';
import 'package:asuna/core/notifications/notification_service.dart';
import 'package:asuna/core/providers.dart';
import 'package:asuna/core/settings/settings_repository.dart';
import 'package:asuna/data/db/app_database.dart';
import 'package:asuna/features/call/overlay/call_overlay_main.dart';

/// The floating call bubble's entry point.
///
/// `flutter_overlay_window` starts a second Flutter engine with the function
/// named `overlayMain` from the app's main library, so it lives here even
/// though the bubble itself is under features/call/overlay. It never runs on
/// Linux (nothing starts it), and `main` never runs it on Android either.
@pragma('vm:entry-point')
void overlayMain() {
  runCallOverlayApp();
}


Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  Sfx.instance = AssetSfxPlayer();

  // The cache and the outbox live in one SQLite file in the app's support
  // directory; `asuna.sqlite` is created on first run.
  final support = await getApplicationSupportDirectory();
  await support.create(recursive: true);
  final database = AppDatabase(
    NativeDatabase(File(p.join(support.path, 'asuna.sqlite'))),
  );

  final settings = SettingsRepository(kv: database.kvDao);
  await settings.load();

  // Timezone data and the Android channel have to exist before any reminder
  // or reply notification is scheduled.
  final notifications = NotificationService(
    backend: FlutterNotificationBackend(),
    clock: const SystemClock(),
  );
  await notifications.init();

  runApp(
    ProviderScope(
      overrides: appOverrides(
        database: database,
        settings: settings,
        notifications: notifications,
      ),
      child: const AsunaApp(),
    ),
  );
}
