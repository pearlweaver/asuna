import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'package:perla/app.dart';
import 'package:perla/core/audio/sfx.dart';
import 'package:perla/core/clock.dart';
import 'package:perla/core/notifications/flutter_notification_backend.dart';
import 'package:perla/core/notifications/notification_service.dart';
import 'package:perla/core/providers.dart';
import 'package:perla/core/settings/settings_repository.dart';
import 'package:perla/data/db/app_database.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  Sfx.instance = AssetSfxPlayer();

  // The cache and the outbox live in one SQLite file in the app's support
  // directory; `perla.sqlite` is created on first run.
  final support = await getApplicationSupportDirectory();
  await support.create(recursive: true);
  final database = AppDatabase(
    NativeDatabase(File(p.join(support.path, 'perla.sqlite'))),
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
      child: const PerlaApp(),
    ),
  );
}
