import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;

import 'package:asuna/core/api/api_client.dart';
import 'package:asuna/core/audio/just_audio_clip_player.dart';
import 'package:asuna/core/auth/auth_controller.dart';
import 'package:asuna/core/auth/local_token_source.dart';
import 'package:asuna/core/auth/token_holder.dart';
import 'package:asuna/core/auth/token_store.dart';
import 'package:asuna/core/clock.dart';
import 'package:asuna/core/connectivity/connectivity_controller.dart';
import 'package:asuna/core/notifications/notification_service.dart';
import 'package:asuna/core/settings/settings_repository.dart';
import 'package:asuna/core/widgets/home_widget_bridge.dart';
import 'package:asuna/data/db/app_database.dart';
import 'package:asuna/data/queue/send_queue.dart';
import 'package:asuna/data/repositories/actions_repository.dart';
import 'package:asuna/data/repositories/drive_repository.dart';
import 'package:asuna/data/repositories/history_repository.dart';
import 'package:asuna/data/repositories/reminders_repository.dart';
import 'package:asuna/features/actions/actions_providers.dart';
import 'package:asuna/features/call/call_background_service.dart';
import 'package:asuna/features/chat/chat_controller.dart';
import 'package:asuna/features/chat/chat_screen.dart';
import 'package:asuna/features/drive/drive_providers.dart';
import 'package:asuna/features/history/history_providers.dart';
import 'package:asuna/features/reminders/reminders_providers.dart';
import 'package:asuna/ui/layout/destinations.dart';
import 'package:asuna/ui/layout/shell_controller.dart';

/// The bearer token shared between the API client and the auth controller.
///
/// Neither depends on the other: [AuthController] writes the current token
/// here and the [ApiClient] reads it per request through its token provider.
final tokenHolderProvider = Provider<AuthTokenHolder>(
  (ref) => AuthTokenHolder(),
);

/// The app's single HTTP client, pointed at the configured daemon.
final apiClientProvider = Provider<ApiClient>((ref) {
  final settings = ref.watch(settingsRepositoryProvider);
  final token = ref.watch(tokenHolderProvider);
  return ApiClient(
    dio: Dio(BaseOptions(baseUrl: settings.current.serverUrl)),
    tokenProvider: () async => token.token,
  );
});

/// Daemon reachability, shared by auth, the shell, the repositories and the
/// send queue.
final connectivityControllerProvider = Provider<ConnectivityController>((ref) {
  final controller = ConnectivityController(api: ref.watch(apiClientProvider));
  ref.onDispose(controller.stop);
  return controller;
});

/// Whether the app is in the foreground (`resumed`), driven by the root's
/// [WidgetsBindingObserver].
///
/// The send queue only starts work while the app is in front, and a reply is
/// only "already seen" while the app is actually on screen.
class AppResumedNotifier extends Notifier<bool> {
  @override
  bool build() => true;

  /// Publishes the latest lifecycle answer.
  void set(bool resumed) => state = resumed;
}

/// Whether the app is resumed (in front of the user).
final appResumedProvider = NotifierProvider<AppResumedNotifier, bool>(
  AppResumedNotifier.new,
);

/// Whether a chat reply is already visible: resumed with chat open.
///
/// A reply that lands while the app is backgrounded (or another destination is
/// open) is not seen, so the reply notification is raised for it.
final chatVisibleProvider = Provider<bool>((ref) {
  final auth = ref.watch(authStateProvider);
  final shell = ref.watch(shellControllerProvider);
  return ref.watch(appResumedProvider) &&
      !auth.gateVisible &&
      shell.destination == Destination.chat;
});

/// The reply notifications shared by chat and call, gated by the setting.
///
/// The gate reads the setting at notify time, so toggling it applies to the
/// next reply without rebuilding anything.
final replyNotifierProvider = Provider<ReplyNotifier>((ref) {
  return GatedReplyNotifier(
    inner: ref.watch(notificationServiceProvider),
    enabled: () =>
        ref.read(settingsRepositoryProvider).current.notificationsEnabled,
  );
});

/// The foreground service that keeps a call alive while the app is in the
/// background (Android only; elsewhere it reports itself unavailable and the
/// call falls back to pausing).
final callBackgroundServiceProvider = Provider<CallBackgroundService>((ref) {
  final service = ForegroundCallService();
  ref.onDispose(service.dispose);
  return service;
});

/// The FIFO send pipeline, backed by the database outbox.
final sendQueueProvider = Provider<SendQueue>((ref) {
  final queue = SendQueue(
    api: ref.watch(apiClientProvider),
    outbox: ref.watch(databaseProvider).outboxDao,
    clock: const SystemClock(),
    // A 401 drops the session token and asks for the gate again when online.
    onUnauthorized: () => ref.read(authControllerProvider).handleUnauthorized(),
  );
  ref.onDispose(queue.disposeQueue);
  return queue;
});

/// The root provider overrides that wire the real app together.
///
/// [database], [settings] and [notifications] are prepared by `main` (the
/// database is opened, the settings loaded and the notification backend
/// initialized); everything else is composed from the providers above.
List<Override> appOverrides({
  required AppDatabase database,
  required SettingsRepository settings,
  required NotificationService notifications,
}) {
  // The daemon's device-local secret exists only on the machine it runs on.
  final localToken = Platform.isLinux
      ? LinuxLocalTokenSource()
      : const NoLocalTokenSource();

  return [
    databaseProvider.overrideWithValue(database),
    settingsRepositoryProvider.overrideWithValue(settings),
    notificationServiceProvider.overrideWithValue(notifications),

    // Auth publishes into [authStateProvider] so the root can rebuild when
    // the gate appears or the session unlocks.
    authControllerProvider.overrideWith((ref) {
      final connectivity = ref.watch(connectivityControllerProvider);
      return AuthController(
        api: ref.watch(apiClientProvider),
        store: SecureTokenStore(),
        localToken: localToken,
        isOnline: () => connectivity.isOnline,
        onChanged: (state) =>
            ref.read(authStateProvider.notifier).publish(state),
        holder: ref.watch(tokenHolderProvider),
      );
    }),

    chatControllerProvider.overrideWith((ref) {
      final chat = ChatController(
        queue: ref.watch(sendQueueProvider),
        history: ref.watch(historyRepositoryProvider),
        notifier: ref.watch(replyNotifierProvider),
        clock: const SystemClock(),
        // Only a reply that lands while chat is actually on screen (app
        // resumed, no gate) is already seen.
        isVisible: () => ref.read(chatVisibleProvider),
        widgetPublisher: ref.watch(homeWidgetPublisherProvider),
      );
      ref.onDispose(chat.dispose);
      return chat;
    }),

    shellOnlineProvider.overrideWith(
      (ref) => ref.watch(connectivityControllerProvider),
    ),
    driveOnlineProvider.overrideWith(
      (ref) => ref.watch(connectivityControllerProvider),
    ),
    driveRepositoryProvider.overrideWith(
      (ref) => DriveRepository(
        api: ref.watch(apiClientProvider),
        db: ref.watch(databaseProvider),
        online: ref.watch(connectivityControllerProvider),
        clock: const SystemClock(),
        // A 401 on any read returns to the gate (when online) while the
        // cached view stays on screen.
        onUnauthorized: () =>
            ref.read(authControllerProvider).handleUnauthorized(),
      ),
    ),
    remindersRepositoryProvider.overrideWith(
      (ref) => RemindersRepository(
        api: ref.watch(apiClientProvider),
        db: ref.watch(databaseProvider),
        online: ref.watch(connectivityControllerProvider),
        clock: const SystemClock(),
        onUnauthorized: () =>
            ref.read(authControllerProvider).handleUnauthorized(),
      ),
    ),
    historyRepositoryProvider.overrideWith(
      (ref) => HistoryRepository(
        api: ref.watch(apiClientProvider),
        db: ref.watch(databaseProvider),
        online: ref.watch(connectivityControllerProvider),
        clock: const SystemClock(),
        onUnauthorized: () =>
            ref.read(authControllerProvider).handleUnauthorized(),
      ),
    ),
    actionsRepositoryProvider.overrideWith(
      (ref) => ActionsRepository(api: ref.watch(apiClientProvider)),
    ),
    actionsBytesProvider.overrideWith((ref) {
      final api = ref.watch(apiClientProvider);
      return api.getBytes;
    }),

    clipPlayerProvider.overrideWith((ref) {
      final settings = ref.watch(settingsRepositoryProvider);
      final token = ref.watch(tokenHolderProvider);
      return JustAudioClipPlayer(
        baseUrl: () => settings.current.serverUrl,
        token: () => token.token,
      );
    }),
  ];
}
