import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:asuna/core/auth/auth_controller.dart';
import 'package:asuna/core/connectivity/connectivity_controller.dart';
import 'package:asuna/core/providers.dart';
import 'package:asuna/core/settings/settings_repository.dart';
import 'package:asuna/core/widgets/home_widget_bridge.dart';
import 'package:asuna/features/actions/actions_providers.dart';
import 'package:asuna/features/chat/chat_screen.dart';
import 'package:asuna/features/drive/drive_providers.dart';
import 'package:asuna/features/gate/gate_screen.dart';
import 'package:asuna/features/history/history_providers.dart';
import 'package:asuna/features/reminders/reminders_providers.dart';
import 'package:asuna/features/settings/settings_panel.dart';
import 'package:asuna/features/settings/settings_providers.dart';
import 'package:asuna/ui/layout/destinations.dart';
import 'package:asuna/ui/layout/shell.dart';
import 'package:asuna/ui/layout/shell_controller.dart';
import 'package:asuna/ui/theme/sao_theme.dart';

/// The app root: the Link Start gate while auth asks for it, the shell
/// otherwise.
///
/// Auth never guards the shell: offline with cached data enters the shell with
/// no gate at all, and a 401 only brings the gate back while online. The root
/// also runs the startup sequence and reacts to daemon reachability changes.
class RootScreen extends ConsumerStatefulWidget {
  const RootScreen({super.key});

  /// How long reachability must stay changed before the open destination is
  /// refreshed, so a flapping link does not re-fetch on every transition.
  static const Duration refreshDebounce = Duration(milliseconds: 300);

  @override
  ConsumerState<RootScreen> createState() => _RootScreenState();
}

class _RootScreenState extends ConsumerState<RootScreen>
    with WidgetsBindingObserver {
  late ConnectivityController _connectivity;
  StreamSubscription<DaemonStatus>? _statusSubscription;
  Timer? _refresh;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // The provider write is not allowed during mount, so the first sync runs
    // after the tree is built.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _syncForeground(WidgetsBinding.instance.lifecycleState);
    });
    _listenToConnectivity();
    unawaited(_start());
  }

  /// Drives the queue's foreground gate and the chat visibility predicate.
  void _syncForeground(AppLifecycleState? state) {
    final resumed = state == null || state == AppLifecycleState.resumed;
    ref.read(sendQueueProvider).setForeground(resumed);
    ref.read(appResumedProvider.notifier).set(resumed);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _syncForeground(state);
  }

  /// (Re)binds the status listener to the current connectivity controller.
  ///
  /// Called again after a server URL change rebuilds the provider graph.
  void _listenToConnectivity() {
    _statusSubscription?.cancel();
    _connectivity = ref.read(connectivityControllerProvider);
    _statusSubscription = _connectivity.changes.listen(_onStatusChanged);
  }

  /// The startup sequence: reachability, auth, the outbox and today's chat.
  Future<void> _start() async {
    _connectivity.start();
    // `start` polls in the background, but auth's gate decision reads
    // `isOnline` immediately: await one check so the first bootstrap already
    // knows whether the daemon is reachable.
    await _connectivity.checkNow();
    if (!mounted) return;
    ref.read(sendQueueProvider).setOnline(_connectivity.isOnline);
    await ref.read(authControllerProvider).bootstrap();
    if (!mounted) return;
    await ref.read(sendQueueProvider).recover();
    if (!mounted) return;
    await ref.read(chatControllerProvider).loadToday();
  }

  void _onStatusChanged(DaemonStatus status) {
    // The queue must hear about reachability immediately; the visible data
    // can wait out the debounce.
    ref.read(sendQueueProvider).setOnline(status == DaemonStatus.online);
    // The home-screen widget shows the daemon status; this is the only place
    // that sees every transition.
    unawaited(
      ref
          .read(homeWidgetPublisherProvider)
          .publish(
            status: status == DaemonStatus.online ? 'ONLINE' : 'OFFLINE',
          ),
    );
    _refresh?.cancel();
    _refresh = Timer(RootScreen.refreshDebounce, _refreshVisible);
  }

  /// Re-fetches whatever the open destination shows and reschedules the
  /// reminder notifications.
  void _refreshVisible() {
    if (!mounted) return;
    switch (ref.read(shellControllerProvider).destination) {
      case Destination.chat:
        // The transcript may hold live turns, so only re-seed it from
        // history while it is still empty.
        final chat = ref.read(chatControllerProvider);
        if (chat.state.byTier.isEmpty) unawaited(chat.loadToday());
      case Destination.drive:
        ref.invalidate(
          driveListingProvider((
            path: ref.read(drivePathProvider),
            hidden: ref.read(driveShowHiddenProvider),
          )),
        );
      case Destination.history:
        ref.invalidate(historyDaysProvider);
        final day = ref.read(selectedHistoryDayProvider);
        if (day != null) ref.invalidate(historyDayProvider(day));
      case Destination.reminders:
        ref.invalidate(remindersProvider);
      case Destination.actions:
        ref.invalidate(scopedCommandsProvider);
    }
    // Reloading the reminders also resyncs their scheduled notifications.
    ref.invalidate(remindersProvider);
  }

  Future<void> _openSettings() async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        // The panel carries its own header and close ring: on desktop there
        // is no system back gesture to escape a bare screen.
        builder: (context) => Scaffold(
          backgroundColor: context.sao.canvas,
          body: SettingsPanel(onClose: () => Navigator.of(context).maybePop()),
        ),
      ),
    );
  }

  /// Rebuilds the API graph and restarts the app against a new daemon URL.
  ///
  /// The API client captured the URL when it was built, so everything derived
  /// from it (connectivity, repositories, the send queue, auth) must be
  /// rebuilt; then the startup sequence runs again against the new server.
  Future<void> _restartForServerUrl() async {
    ref.invalidate(apiClientProvider);
    _listenToConnectivity();
    await _start();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _refresh?.cancel();
    _statusSubscription?.cancel();
    _connectivity.stop();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // A server URL can change from any settings surface (the gate's route or
    // the shell's overlay); one listener here catches them all.
    ref.listen(settingsNotifierProvider, (previous, next) {
      if (previous?.serverUrl == next.serverUrl) return;
      unawaited(_restartForServerUrl());
    });
    final auth = ref.watch(authStateProvider);
    if (auth.gateVisible) {
      return GateScreen(
        auth: ref.read(authControllerProvider),
        settings: ref.read(settingsRepositoryProvider),
        onOpenSettings: _openSettings,
      );
    }
    return const Shell();
  }
}
