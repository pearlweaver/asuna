import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_svg/flutter_svg.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:perla/core/api/api_client.dart';
import 'package:perla/core/audio/tts_player.dart';
import 'package:perla/core/auth/auth_controller.dart';
import 'package:perla/core/connectivity/connectivity_controller.dart';
import 'package:perla/core/providers.dart';
import 'package:perla/data/models/history.dart';
import 'package:perla/data/queue/send_queue.dart';
import 'package:perla/features/chat/chat_controller.dart';
import 'package:perla/features/chat/chat_screen.dart';
import 'package:perla/features/chat/widgets/prompt_window.dart';
import 'package:perla/features/drive/drive_screen.dart';
import 'package:perla/features/settings/settings_screen.dart';
import 'package:perla/ui/layout/destinations.dart';
import 'package:perla/ui/layout/shell.dart';
import 'package:perla/ui/layout/shell_controller.dart';

import '../../helpers/app_harness.dart';

/// Records the daemon paths the shell asks for as bytes.
class _RecordingApi extends ApiClient {
  _RecordingApi() : super(dio: Dio());

  final List<String> paths = [];

  @override
  Future<List<int>> getBytes(String path) async {
    paths.add(path);
    return utf8.encode('hello file');
  }
}

/// Records what the shell asks the speech seam to play.
class _RecordingTts implements TtsPlayer {
  final List<({String text, String? audioUrl})> spoken = [];
  final List<String> clips = [];

  @override
  Future<void> speak({required String text, String? audioUrl}) async {
    spoken.add((text: text, audioUrl: audioUrl));
  }

  @override
  Future<void> playClip(String audioUrl) async => clips.add(audioUrl);

  @override
  Future<void> stop() async {}
}

/// Auth state a test can republish, standing in for the controller's pushes.
class _MutableAuthState extends AuthStateNotifier {
  _MutableAuthState(this.initial);

  final AuthState initial;

  @override
  AuthState build() => initial;
}

/// Daemon status a test can flip, standing in for the connectivity stream.
class _MutableDaemonStatus extends DaemonStatusNotifier {
  _MutableDaemonStatus(this.initial);

  final DaemonStatus initial;

  @override
  DaemonStatus build() => initial;

  void set(DaemonStatus status) => state = status;
}

void main() {
  /// Pumps the shell at [size]; the view size is restored after the test.
  Future<void> pumpShell(
    WidgetTester tester, {
    required Size size,
    HarnessChatController? chat,
    bool isDesktop = true,
    List<String> historyDays = const [],
    List<HistoryEntry> historyEntries = const [],
    ApiClient? api,
    TtsPlayer? tts,
    List<Override> overrides = const [],
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      appWithFakes(
        chat: chat,
        isDesktop: isDesktop,
        historyDays: historyDays,
        historyEntries: historyEntries,
        api: api,
        tts: tts,
        overrides: overrides,
      ),
    );
    await tester.pump();
  }

  testWidgets('wide layouts show the vertical ring rail', (tester) async {
    await pumpShell(tester, size: const Size(1400, 900));

    expect(find.byKey(const ValueKey('ring-rail-vertical')), findsOneWidget);
    expect(find.byKey(const ValueKey('ring-bar-horizontal')), findsNothing);
  });

  testWidgets('narrow layouts show the bottom ring bar and one panel at a '
      'time', (tester) async {
    await pumpShell(tester, size: const Size(400, 800), isDesktop: false);

    expect(find.byKey(const ValueKey('ring-bar-horizontal')), findsOneWidget);
    expect(find.byKey(const ValueKey('ring-rail-vertical')), findsNothing);
    expect(find.byType(ChatScreen), findsOneWidget);
    expect(find.byType(DriveScreen), findsNothing);

    await tester.tap(find.byKey(const ValueKey('ring-1')));
    await tester.pump();

    expect(find.text('DRIVE'), findsOneWidget);
    expect(find.byType(DriveScreen), findsOneWidget);
    expect(find.byType(ChatScreen), findsNothing);
  });

  testWidgets('the prompt window is global: it shows over the drive '
      'destination', (tester) async {
    final chat = HarnessChatController();
    await pumpShell(
      tester,
      size: const Size(400, 800),
      chat: chat,
      isDesktop: false,
    );
    await tester.tap(find.byKey(const ValueKey('ring-1')));
    await tester.pump();
    expect(find.byType(PromptWindow), findsNothing);

    chat.emit(
      ChatState(
        prompt: ConfirmPrompt(
          itemId: 'item-1',
          text: 'Run the action?',
          tier: 1,
        ),
      ),
    );
    await tester.pump();

    expect(find.byType(PromptWindow), findsOneWidget);
    expect(find.text('CONFIRM'), findsOneWidget);
    expect(find.text('Run the action?'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('window-confirm')));
    await tester.pump();
    expect(chat.confirms, [true]);
  });

  testWidgets('the footer tier switcher changes the send tier', (tester) async {
    final chat = HarnessChatController();
    await pumpShell(tester, size: const Size(1400, 900), chat: chat);
    final container = ProviderScope.containerOf(
      tester.element(find.byType(Shell)),
    );
    expect(container.read(selectedTierProvider), 1);

    await tester.tap(find.byKey(const ValueKey('tier-row-2')));
    await tester.pump();
    expect(container.read(selectedTierProvider), 2);

    // The chat surface reads the same tier: a send goes out on tier 2.
    await tester.enterText(
      find.byKey(const ValueKey('composer-input')),
      'to tier two',
    );
    await tester.tap(find.byKey(const ValueKey('composer-send')));
    await tester.pump();
    expect(chat.sent.single.tier, 2);

    // The chat screen's own tabs write that same source of truth.
    await tester.tap(find.byKey(const ValueKey('tier-tab-1')));
    await tester.pump();
    expect(container.read(selectedTierProvider), 1);
  });

  testWidgets('the settings ring opens the settings overlay and the close '
      'ring dismisses it', (tester) async {
    await pumpShell(tester, size: const Size(1400, 900));
    expect(find.byType(SettingsScreen), findsNothing);

    await tester.tap(find.byKey(const ValueKey('settings-ring')));
    await tester.pumpAndSettle();
    expect(find.byType(SettingsScreen), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('settings-close')));
    await tester.pumpAndSettle();
    expect(find.byType(SettingsScreen), findsNothing);
  });

  testWidgets('the system back gesture closes the settings overlay', (
    tester,
  ) async {
    await pumpShell(tester, size: const Size(1400, 900));
    await tester.tap(find.byKey(const ValueKey('settings-ring')));
    await tester.pumpAndSettle();
    expect(find.byType(SettingsScreen), findsOneWidget);

    // The Android back button, as the platform sends it.
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      'flutter/navigation',
      const JSONMethodCodec().encodeMethodCall(const MethodCall('popRoute')),
      (_) {},
    );
    await tester.pumpAndSettle();

    expect(find.byType(SettingsScreen), findsNothing);
  });

  testWidgets('the desktop rail swaps to the selected icon variant', (
    tester,
  ) async {
    await pumpShell(tester, size: const Size(1400, 900));

    // Chat (index 0) is the initial destination: its ring must use the _on
    // asset, and the others their resting asset.
    String assetOf(int index) {
      final svg = tester.widget<SvgPicture>(
        find.descendant(
          of: find.byKey(ValueKey('ring-$index')),
          matching: find.byType(SvgPicture),
        ),
      );
      return (svg.bytesLoader as SvgAssetLoader).assetName;
    }

    expect(assetOf(0), 'assets/icons/chat_on.svg');
    expect(assetOf(1), 'assets/icons/drive.svg');

    await tester.tap(find.byKey(const ValueKey('ring-1')));
    await tester.pump();

    expect(assetOf(0), 'assets/icons/chat.svg');
    expect(assetOf(1), 'assets/icons/drive_on.svg');
  });

  testWidgets('history file and voice rows reach the shell actions', (
    tester,
  ) async {
    final api = _RecordingApi();
    final tts = _RecordingTts();
    await pumpShell(
      tester,
      size: const Size(1400, 900),
      historyDays: const ['2026-12-21'],
      historyEntries: [
        HistoryEntry(
          time: '09:00',
          tier: 1,
          source: 'remote',
          input: 'hi',
          response: 'yo',
          file: const FileRef(filename: 'note.txt', id: 'abc'),
          voice: 'turn.wav',
        ),
      ],
      api: api,
      tts: tts,
    );

    await tester.tap(find.byKey(const ValueKey('ring-2')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('history-day-2026-12-21')));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('history-voice-turn.wav')));
    await tester.pump();
    expect(tts.clips.single, '/api/voice/turn.wav');
    expect(tts.spoken, isEmpty);

    await tester.tap(find.byKey(const ValueKey('history-file-abc')));
    await tester.pumpAndSettle();
    expect(api.paths.single, '/api/files/abc/note.txt');
    expect(find.text('NOTE.TXT'), findsOneWidget);
  });

  testWidgets('the status strip follows daemon reachability changes', (
    tester,
  ) async {
    await pumpShell(
      tester,
      size: const Size(1400, 900),
      overrides: [
        daemonStatusProvider.overrideWith(
          () => _MutableDaemonStatus(DaemonStatus.online),
        ),
      ],
    );
    expect(find.text('ONLINE'), findsOneWidget);

    final container = ProviderScope.containerOf(
      tester.element(find.byType(Shell)),
    );
    (container.read(daemonStatusProvider.notifier) as _MutableDaemonStatus).set(
      DaemonStatus.offline,
    );
    await tester.pumpAndSettle();

    expect(find.text('ONLINE'), findsNothing);
    expect(find.textContaining('OFFLINE'), findsOneWidget);
  });

  testWidgets('the elevation gauge survives a zero remaining duration', (
    tester,
  ) async {
    await pumpShell(
      tester,
      size: const Size(1400, 900),
      overrides: [
        authStateProvider.overrideWith(
          () => _MutableAuthState(
            const AuthState(elevated: true, elevationRemaining: Duration.zero),
          ),
        ),
      ],
    );
    expect(find.byKey(const ValueKey('life-gauge')), findsOneWidget);
    expect(tester.takeException(), isNull);

    // A second build with a zero total used to divide 0 by 0 (NaN).
    final container = ProviderScope.containerOf(
      tester.element(find.byType(Shell)),
    );
    container
        .read(authStateProvider.notifier)
        .publish(
          AuthState(
            token: 'next',
            elevated: true,
            elevationRemaining: Duration.zero,
          ),
        );
    await tester.pump();

    expect(tester.takeException(), isNull);
    expect(find.byKey(const ValueKey('life-gauge')), findsOneWidget);
  });

  test('chat visibility requires focus and the chat destination', () {
    final container = ProviderContainer();
    addTearDown(container.dispose);

    expect(container.read(chatVisibleProvider), isTrue);

    container.read(appResumedProvider.notifier).set(false);
    expect(container.read(chatVisibleProvider), isFalse);

    container.read(appResumedProvider.notifier).set(true);
    container.read(shellControllerProvider.notifier).select(Destination.drive);
    expect(container.read(chatVisibleProvider), isFalse);

    container.read(shellControllerProvider.notifier).select(Destination.chat);
    container
        .read(authStateProvider.notifier)
        .publish(const AuthState(gateVisible: true));
    expect(container.read(chatVisibleProvider), isFalse);
  });

  test('destinations expose uppercase labels and ring assets', () {
    expect(Destination.chat.label, 'CHAT');
    expect(Destination.drive.label, 'DRIVE');
    expect(Destination.history.label, 'HISTORY');
    expect(Destination.reminders.label, 'REMINDERS');
    expect(Destination.actions.label, 'ACTIONS');
    for (final destination in Destination.values) {
      expect(destination.icon, startsWith('assets/icons/'));
      expect(destination.iconSelected, startsWith('assets/icons/'));
    }
  });
}
