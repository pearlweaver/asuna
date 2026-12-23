import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';

import 'package:asuna/core/api/api_client.dart';
import 'package:asuna/core/audio/tts_player.dart';
import 'package:asuna/core/auth/auth_controller.dart';
import 'package:asuna/core/auth/local_token_source.dart';
import 'package:asuna/core/auth/token_store.dart';
import 'package:asuna/core/clock.dart';
import 'package:asuna/core/connectivity/connectivity_controller.dart';
import 'package:asuna/core/notifications/notification_backend.dart';
import 'package:asuna/core/notifications/notification_service.dart';
import 'package:asuna/core/providers.dart';
import 'package:asuna/core/voice/voice_recorder.dart';
import 'package:asuna/data/db/app_database.dart';
import 'package:asuna/data/models/actions.dart';
import 'package:asuna/data/models/drive.dart';
import 'package:asuna/data/models/history.dart';
import 'package:asuna/data/models/reminders.dart';
import 'package:asuna/data/queue/send_item.dart';
import 'package:asuna/data/repositories/actions_repository.dart';
import 'package:asuna/data/repositories/cached.dart';
import 'package:asuna/data/repositories/drive_repository.dart';
import 'package:asuna/data/repositories/history_repository.dart';
import 'package:asuna/data/repositories/reminders_repository.dart';
import 'package:asuna/features/actions/actions_providers.dart';
import 'package:asuna/features/chat/chat_controller.dart';
import 'package:asuna/features/chat/chat_message.dart';
import 'package:asuna/features/chat/chat_screen.dart';
import 'package:asuna/features/drive/drive_providers.dart';
import 'package:asuna/features/history/history_providers.dart';
import 'package:asuna/features/reminders/reminders_providers.dart';
import 'package:asuna/ui/layout/shell.dart';
import 'package:asuna/ui/layout/shell_controller.dart';
import 'package:asuna/ui/theme/sao_theme.dart';

/// The shell over every destination, with each throwing provider faked.
///
/// One in-memory database backs the cache-aware fakes and the settings
/// repository; every other provider is a small in-process fake, so the whole
/// shell (all five destinations are built by the IndexedStack) renders without
/// a daemon.
///
/// [chat] can be supplied by the caller to drive prompt and transcript state;
/// [isDesktop] mirrors the platform flag the reminders screen reads; [online]
/// defaults to a reachable daemon.
Widget appWithFakes({
  HarnessChatController? chat,
  bool isDesktop = true,
  OnlineStatus? online,
  List<String> historyDays = const [],
  List<HistoryEntry> historyEntries = const [],
  ApiClient? api,
  TtsPlayer? tts,
  List<Override> overrides = const [],
}) {
  final db = AppDatabase.forTesting(NativeDatabase.memory());
  final status = online ?? HarnessOnlineStatus();
  final chatController = chat ?? HarnessChatController();

  return ProviderScope(
    overrides: [
      databaseProvider.overrideWith((ref) {
        ref.onDispose(db.close);
        return db;
      }),
      apiClientProvider.overrideWithValue(api ?? _api()),
      chatControllerProvider.overrideWithValue(chatController),
      authControllerProvider.overrideWithValue(_fakeAuth()),
      notificationServiceProvider.overrideWithValue(
        NotificationService(
          backend: _NoopNotificationBackend(),
          clock: const SystemClock(),
        ),
      ),
      isDesktopProvider.overrideWithValue(isDesktop),
      remindersRepositoryProvider.overrideWithValue(
        _FakeRemindersRepository(db),
      ),
      driveRepositoryProvider.overrideWithValue(_FakeDriveRepository(db)),
      driveOnlineProvider.overrideWithValue(status),
      actionsRepositoryProvider.overrideWithValue(_FakeActionsRepository()),
      actionsBytesProvider.overrideWithValue((_) async => const <int>[]),
      historyRepositoryProvider.overrideWithValue(
        _FakeHistoryRepository(
          db,
          daysResult: Cached(value: historyDays),
          dayResult: Cached(value: historyEntries),
        ),
      ),
      shellOnlineProvider.overrideWithValue(status),
      voiceRecorderProvider.overrideWithValue(const UnsupportedVoiceRecorder()),
      ttsPlayerProvider.overrideWithValue(tts ?? _NoopTtsPlayer()),
      ...overrides,
    ],
    child: MaterialApp(theme: Sao.dark, home: const Shell()),
  );
}

/// A [ChatController] stand-in for widget tests: it publishes a hand-built
/// [ChatState] and swallows every command.
///
/// It implements the controller instead of extending it because the real
/// constructor needs a whole send queue; the queue has its own tests.
class HarnessChatController extends ChangeNotifier implements ChatController {
  ChatState _state = const ChatState();

  @override
  ChatState get state => _state;

  /// Every confirm answer the shell forwarded, in order.
  final List<bool> confirms = [];

  /// Every message the chat surface sent, with the tier it used.
  final List<({String text, int tier})> sent = [];

  /// Replaces the state and notifies the shell, like a queue event would.
  void emit(ChatState next) {
    _state = next;
    notifyListeners();
  }

  @override
  Future<void> loadToday() async {}

  @override
  Future<void> sendText(
    String text, {
    int tier = 1,
    List<String> imageDataUrls = const [],
    List<TextAttachment> textFiles = const [],
  }) async {
    sent.add((text: text, tier: tier));
  }

  @override
  Future<void> sendVoice(String filePath, {int tier = 1}) async {}

  @override
  Future<void> interrupt(int tier) async {}

  @override
  Future<void> answerQuestion(List<List<String>> answers) async {}

  @override
  Future<void> answerPermission(String reply) async {}

  @override
  Future<void> confirm(bool yes) async {
    confirms.add(yes);
  }

  @override
  Future<void> retry(String itemId) async {}

  @override
  Future<void> dismiss(String itemId) async {}

  @override
  String startCallEntry({required int tier, required String callId}) =>
      'call-$callId';

  @override
  void appendCallLine(
    String entryId, {
    required MessageRole role,
    required String text,
    bool interrupted = false,
  }) {}

  @override
  void finishCallEntry(String entryId) {}
}

/// The reachability seam with a switchable answer.
class HarnessOnlineStatus implements OnlineStatus {
  HarnessOnlineStatus({this.online = true});

  bool online;

  @override
  bool get isOnline => online;
}

// --- fakes -----------------------------------------------------------------

ApiClient _api() => ApiClient(dio: Dio(BaseOptions(baseUrl: 'http://x')));

AuthController _fakeAuth() => AuthController(
  api: _api(),
  store: InMemoryTokenStore(),
  localToken: _NoLocalToken(),
  isOnline: () => true,
  onChanged: (_) {},
);

class _NoLocalToken implements LocalTokenSource {
  @override
  Future<String?> read() async => null;
}

class _NoopNotificationBackend implements NotificationBackend {
  @override
  bool get supportsScheduling => true;

  @override
  Future<void> init() async {}

  @override
  Future<void> zonedSchedule({
    required int id,
    required String title,
    required String body,
    required String payload,
    required DateTime when,
  }) async {}

  @override
  Future<void> show({
    required int id,
    required String title,
    required String body,
    String? payload,
  }) async {}

  @override
  Future<List<PendingNotification>> pending() async => const [];

  @override
  Future<void> cancel(int id) async {}
}

class _NoopTtsPlayer implements TtsPlayer {
  @override
  Future<void> speak({required String text, String? audioUrl}) async {}

  @override
  Future<void> playClip(String audioUrl) async {}

  @override
  Future<void> stop() async {}
}

class _FakeRemindersRepository extends RemindersRepository {
  _FakeRemindersRepository(AppDatabase db)
    : super(
        api: _api(),
        db: db,
        online: HarnessOnlineStatus(),
        clock: const SystemClock(),
      );

  @override
  Future<Cached<ReminderBuckets>> load({bool refresh = false}) async =>
      const Cached(
        value: ReminderBuckets(pending: [], missed: [], delivered: []),
      );
}

class _FakeDriveRepository extends DriveRepository {
  _FakeDriveRepository(AppDatabase db)
    : super(
        api: _api(),
        db: db,
        online: HarnessOnlineStatus(),
        clock: const SystemClock(),
      );

  @override
  Future<Cached<DriveListing>> list(
    String path, {
    bool hidden = false,
    bool refresh = false,
  }) async => Cached(
    value: DriveListing(path: path, entries: const []),
  );
}

class _FakeHistoryRepository extends HistoryRepository {
  _FakeHistoryRepository(
    AppDatabase db, {
    this.daysResult = const Cached(value: []),
    this.dayResult = const Cached(value: []),
  }) : super(
         api: _api(),
         db: db,
         online: HarnessOnlineStatus(),
         clock: const SystemClock(),
       );

  final Cached<List<String>> daysResult;
  final Cached<List<HistoryEntry>> dayResult;

  @override
  Future<Cached<List<String>>> days({bool refresh = false}) async => daysResult;

  @override
  Future<Cached<List<HistoryEntry>>> day(
    String date, {
    bool refresh = false,
  }) async => dayResult;
}

class _FakeActionsRepository extends ActionsRepository {
  _FakeActionsRepository() : super(api: _api());

  @override
  Future<List<ScopedCommand>> scopedCommands() async => const [];

  @override
  Future<ActionResult> quickAction(String action, {String? target}) async =>
      const ActionResult(ok: true, output: '');

  @override
  Future<ActionResult> scopedCommand(String name, {String? target}) async =>
      const ActionResult(ok: true, output: '');

  @override
  Future<bool> checkSession() async => true;

  @override
  Future<void> restartService() async {}
}
