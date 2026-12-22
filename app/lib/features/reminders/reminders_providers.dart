import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:asuna/core/clock.dart';
import 'package:asuna/core/notifications/notification_service.dart';
import 'package:asuna/data/models/reminders.dart';
import 'package:asuna/data/repositories/cached.dart';
import 'package:asuna/data/repositories/reminders_repository.dart';
import 'package:asuna/features/settings/settings_providers.dart';

/// Whether the app runs on the desktop (Linux) rather than the phone.
///
/// The reminders create/cancel route is local-only, so the shell overrides
/// this per platform and widgets read it instead of checking `Platform`.
final isDesktopProvider = Provider<bool>(
  (ref) => defaultTargetPlatform != TargetPlatform.android,
);

/// The screen's source of "now", for a new reminder's default due time.
final remindersClockProvider = Provider<Clock>((ref) => const SystemClock());

/// The daemon's reminders behind the screen.
///
/// Startup wires it from the API client, database and reachability providers;
/// tests override it with a fake so the screen never touches the network.
final remindersRepositoryProvider = Provider<RemindersRepository>(
  (ref) => throw UnimplementedError(
    'remindersRepositoryProvider must be overridden with a RemindersRepository',
  ),
);

/// The reminders as served or cached by the repository.
///
/// Every successful load resyncs the platform's scheduled notifications: with
/// the loaded buckets while notifications are enabled, and with no buckets
/// when they are off, so loading never resurrects withdrawn notifications.
final remindersProvider = FutureProvider<Cached<ReminderBuckets>>((ref) async {
  final cached = await ref.watch(remindersRepositoryProvider).load();
  final enabled = ref.watch(settingsNotifierProvider).notificationsEnabled;
  await ref
      .watch(notificationServiceProvider)
      .syncReminders(
        enabled
            ? cached.value
            : const ReminderBuckets(pending: [], missed: [], delivered: []),
      );
  return cached;
});
