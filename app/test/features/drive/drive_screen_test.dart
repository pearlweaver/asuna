import 'dart:io';

import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:asuna/core/api/api_client.dart';
import 'package:asuna/core/clock.dart';
import 'package:asuna/core/connectivity/connectivity_controller.dart';
import 'package:asuna/data/db/app_database.dart';
import 'package:asuna/data/models/drive.dart';
import 'package:asuna/data/repositories/cached.dart';
import 'package:asuna/data/repositories/drive_repository.dart';
import 'package:asuna/features/drive/drive_providers.dart';
import 'package:asuna/features/drive/drive_screen.dart';
import 'package:asuna/ui/theme/sao_theme.dart';
import 'package:asuna/ui/widgets/sao_window.dart';
import 'package:asuna/ui/widgets/selection_bar.dart';

/// A pinned "now" so cache ages render deterministically.
class _FixedClock implements Clock {
  _FixedClock(this.fixed);

  final DateTime fixed;

  @override
  DateTime now() => fixed;
}

/// The reachability seam, mutable so a test can flip the daemon offline.
class _FakeOnline implements OnlineStatus {
  _FakeOnline(this.online);

  bool online;

  @override
  bool get isOnline => online;
}

/// Fake of the concrete repository: every read and mutation returns the queued
/// result and records the request, so the screen never touches the network.
class _FakeDriveRepository extends DriveRepository {
  _FakeDriveRepository(AppDatabase db, Clock clock, OnlineStatus online)
    : super(
        api: ApiClient(dio: Dio(BaseOptions(baseUrl: 'http://x'))),
        db: db,
        online: online,
        clock: clock,
      );

  /// The listing each directory returns; unset paths list as empty.
  final Map<String, Cached<DriveListing>> listings = {};

  final List<String> listRequests = [];
  final List<String> viewed = [];
  final List<String> deleted = [];
  final List<String> restored = [];
  final List<({String from, String to})> copies = [];
  final List<({String from, String to})> moves = [];

  String viewResult = '';

  /// What the daemon reports as the trash entry's name for a delete.
  String? deleteTrashName;

  @override
  Future<Cached<DriveListing>> list(
    String path, {
    bool hidden = false,
    bool refresh = false,
  }) async {
    listRequests.add(path);
    return listings[path] ??
        Cached(
          value: DriveListing(path: path, entries: const []),
        );
  }

  @override
  Future<String> view(String path) async {
    viewed.add(path);
    return viewResult;
  }

  final List<String> downloaded = [];
  List<int> downloadBytes = const [];

  @override
  Future<List<int>> download(String path) async {
    downloaded.add(path);
    return downloadBytes;
  }

  @override
  Future<String?> delete(String path) async {
    deleted.add(path);
    return deleteTrashName;
  }

  @override
  Future<void> restore(String path) async {
    restored.add(path);
  }

  @override
  Future<void> copy(String from, String to) async {
    copies.add((from: from, to: to));
  }

  @override
  Future<void> move(String from, String to) async {
    moves.add((from: from, to: to));
  }
}

/// Fake [FilePicker] that captures `saveFile` calls without opening a dialog.
class _FakeFilePicker extends FilePicker {
  String? savedFileName;
  Uint8List? savedBytes;
  String? resultPath;
  Object? error;

  @override
  Future<String?> saveFile({
    String? dialogTitle,
    String? fileName,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Uint8List? bytes,
    bool lockParentWindow = false,
  }) async {
    savedFileName = fileName;
    savedBytes = bytes;
    if (error != null) throw error!;
    return resultPath;
  }
}

DriveEntry entry(
  String name, {
  bool isDir = false,
  int size = 0,
  String modified = '2026-12-21T09:00:00',
}) => DriveEntry(name: name, isDir: isDir, size: size, modified: modified);

Cached<DriveListing> listing(
  String path,
  List<DriveEntry> entries, {
  DateTime? fetchedAt,
}) => Cached(
  value: DriveListing(path: path, entries: entries),
  fetchedAt: fetchedAt,
);

void main() {
  late AppDatabase db;
  late _FakeOnline online;
  late _FakeDriveRepository repo;

  setUp(() {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    online = _FakeOnline(true);
    repo = _FakeDriveRepository(
      db,
      _FixedClock(DateTime(2026, 12, 21, 10)),
      online,
    );
  });

  tearDown(() => db.close());

  Future<void> pumpDrive(
    WidgetTester tester, {
    Size size = const Size(1200, 800),
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          driveRepositoryProvider.overrideWithValue(repo),
          driveOnlineProvider.overrideWithValue(online),
        ],
        child: MaterialApp(theme: Sao.dark, home: const DriveScreen()),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('lists entries and descends into directories', (tester) async {
    repo.listings[''] = listing('', [
      entry('docs', isDir: true),
      entry('notes.txt', size: 12, modified: '2026-12-21T09:05:00'),
    ]);
    repo.listings['docs'] = listing('docs', [entry('inner.txt', size: 3)]);
    await pumpDrive(tester);

    expect(find.text('docs'), findsOneWidget);
    expect(find.text('notes.txt'), findsOneWidget);
    // Wide layout carries the file's size and modified stamp.
    expect(find.text('12B'), findsOneWidget);
    expect(find.text('12-21 09:05'), findsOneWidget);
    // The drive is rooted at $HOME, so the root crumb says Home, not "/".
    expect(find.text('Home'), findsOneWidget);
    expect(find.byKey(const ValueKey('drive-crumb-root')), findsOneWidget);
    expect(find.byKey(const ValueKey('drive-crumb-0')), findsNothing);

    await tester.tap(find.byKey(const ValueKey('drive-entry-docs')));
    await tester.pumpAndSettle();

    expect(repo.listRequests, ['', 'docs']);
    expect(find.text('inner.txt'), findsOneWidget);
    expect(find.text('notes.txt'), findsNothing);
    expect(find.text('Home'), findsOneWidget);
    expect(find.byKey(const ValueKey('drive-crumb-0')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('drive-crumb-root')));
    await tester.pumpAndSettle();

    expect(find.text('notes.txt'), findsOneWidget);
    expect(find.text('inner.txt'), findsNothing);
  });

  testWidgets('offline cached listing disables mutations', (tester) async {
    online.online = false;
    repo.listings[''] = listing('', [
      entry('notes.txt'),
    ], fetchedAt: DateTime(2026, 12, 21, 9, 30));
    await pumpDrive(tester);

    expect(find.byKey(const ValueKey('drive-cached')), findsOneWidget);
    expect(find.text('as of 09:30'), findsOneWidget);

    GestureDetector ringOf(Key key) => tester.widget<GestureDetector>(
      find.descendant(
        of: find.byKey(key),
        matching: find.byType(GestureDetector),
      ),
    );
    expect(
      ringOf(const ValueKey('drive-upload')).onTap,
      isNull,
      reason: 'uploading needs the daemon',
    );
    expect(
      ringOf(const ValueKey('drive-new-folder')).onTap,
      isNull,
      reason: 'creating a folder needs the daemon',
    );
    expect(ringOf(const ValueKey('drive-refresh')).onTap, isNotNull);
    expect(ringOf(const ValueKey('drive-hidden')).onTap, isNotNull);

    await tester.tap(find.byKey(const ValueKey('drive-entry-notes.txt')));
    await tester.pumpAndSettle();

    expect(find.byType(SaoWindow), findsOneWidget);
    for (final action in [
      'view',
      'download',
      'add-to-chat',
      'copy',
      'move',
      'delete',
    ]) {
      expect(
        tester
            .widget<SaoSelectionRow>(
              find.byKey(ValueKey('drive-action-$action')),
            )
            .onTap,
        isNull,
        reason: '$action needs the daemon',
      );
    }
  });

  testWidgets('viewing a text file shows its content in a SaoWindow', (
    tester,
  ) async {
    repo.listings[''] = listing('', [entry('notes.txt')]);
    repo.viewResult = 'hello from the daemon';
    await pumpDrive(tester);

    // A long press opens the same item menu as a tap.
    await tester.longPress(find.byKey(const ValueKey('drive-entry-notes.txt')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('drive-action-view')));
    await tester.pumpAndSettle();

    expect(repo.viewed, ['notes.txt']);
    expect(find.byType(SaoWindow), findsOneWidget);
    expect(find.text('hello from the daemon'), findsOneWidget);
  });

  testWidgets('viewing an image file renders it instead of text', (
    tester,
  ) async {
    repo.listings[''] = listing('', [entry('photo.png')]);
    repo.downloadBytes = _onePixelPng;
    await pumpDrive(tester);

    await tester.longPress(find.byKey(const ValueKey('drive-entry-photo.png')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('drive-action-view')));
    await tester.pumpAndSettle();

    // Images are fetched as bytes and shown - never parsed as text.
    expect(repo.downloaded, ['photo.png']);
    expect(repo.viewed, isEmpty);
    expect(find.byKey(const ValueKey('drive-view-image')), findsOneWidget);
  });

  testWidgets('narrow layout drops the size and modified columns', (
    tester,
  ) async {
    repo.listings[''] = listing('', [
      entry('notes.txt', size: 12, modified: '2026-12-21T09:05:00'),
    ]);
    await pumpDrive(tester, size: const Size(400, 800));

    expect(find.text('notes.txt'), findsOneWidget);
    expect(find.text('12B'), findsNothing);
    expect(find.text('12-21 09:05'), findsNothing);
  });

  testWidgets('a deleted entry stays listed as trashed and restores', (
    tester,
  ) async {
    // The daemon may dedupe the trash name; restore must use its answer, not
    // the entry's basename.
    const trashName = '2026-12-22T10-00-00_items';
    repo.deleteTrashName = trashName;
    repo.listings[''] = listing('', [entry('notes.txt')]);
    await pumpDrive(tester);

    await tester.tap(find.byKey(const ValueKey('drive-entry-notes.txt')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('drive-action-delete')));
    await tester.pumpAndSettle();

    // Deleting asks first.
    expect(find.byType(SaoWindow), findsOneWidget);
    expect(repo.deleted, isEmpty);

    await tester.tap(find.byKey(const ValueKey('window-confirm')));
    await tester.pumpAndSettle();

    expect(repo.deleted, ['notes.txt']);
    expect(find.text('TRASHED'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('drive-entry-notes.txt')));
    await tester.pumpAndSettle();

    // In the trash the menu offers restore instead of delete.
    expect(find.byKey(const ValueKey('drive-action-delete')), findsNothing);
    await tester.tap(find.byKey(const ValueKey('drive-action-restore')));
    await tester.pumpAndSettle();

    expect(repo.restored, [trashName]);
    expect(find.text('TRASHED'), findsNothing);
  });

  testWidgets('downloading passes bytes to saveFile and does not reopen path', (
    tester,
  ) async {
    final picker = _FakeFilePicker()
      ..resultPath = '/nonexistent/document/primary:Download/notes.txt';
    FilePicker.platform = picker;

    repo.listings[''] = listing('', [entry('notes.txt')]);
    repo.downloadBytes = [1, 2, 3, 4];
    await pumpDrive(tester);

    await tester.tap(find.byKey(const ValueKey('drive-entry-notes.txt')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('drive-action-download')));
    await tester.pumpAndSettle();

    expect(repo.downloaded, ['notes.txt']);
    expect(picker.savedFileName, 'notes.txt');
    expect(picker.savedBytes, Uint8List.fromList([1, 2, 3, 4]));
    expect(find.text('Saved notes.txt'), findsOneWidget);
  });

  testWidgets('downloading surfaces saveFile platform errors in status', (
    tester,
  ) async {
    final picker = _FakeFilePicker()
      ..error = PlatformException(code: 'save_failed', message: 'Disk full');
    FilePicker.platform = picker;

    repo.listings[''] = listing('', [entry('notes.txt')]);
    repo.downloadBytes = [1, 2, 3];
    await pumpDrive(tester);

    await tester.tap(find.byKey(const ValueKey('drive-entry-notes.txt')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('drive-action-download')));
    await tester.pumpAndSettle();

    expect(find.text('Disk full'), findsOneWidget);
  });

  testWidgets('downloading an empty file creates it on desktop', (tester) async {
    final tempDir = Directory.systemTemp.createTempSync('asuna-drive-test-');
    addTearDown(() => tempDir.deleteSync(recursive: true));
    final targetPath = '${tempDir.path}/empty.txt';
    final picker = _FakeFilePicker()..resultPath = targetPath;
    FilePicker.platform = picker;

    repo.listings[''] = listing('', [entry('empty.txt')]);
    repo.downloadBytes = const [];
    await pumpDrive(tester);

    await tester.tap(find.byKey(const ValueKey('drive-entry-empty.txt')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('drive-action-download')));
    // Real dart:io File.writeAsBytes completes outside FakeAsync.
    await tester.runAsync(() async {
      final deadline = DateTime.now().add(const Duration(seconds: 2));
      while (find.text('Saved empty.txt').evaluate().isEmpty &&
          DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
        await tester.pump();
      }
    });
    await tester.pumpAndSettle();

    expect(picker.savedFileName, 'empty.txt');
    expect(picker.savedBytes, Uint8List(0));
    expect(File(targetPath).existsSync(), isTrue);
    expect(File(targetPath).readAsBytesSync(), isEmpty);
    expect(find.text('Saved empty.txt'), findsOneWidget);
  });

  testWidgets('cancelling download shows no error status', (tester) async {
    final picker = _FakeFilePicker()..resultPath = null;
    FilePicker.platform = picker;

    repo.listings[''] = listing('', [entry('notes.txt')]);
    repo.downloadBytes = [1, 2, 3];
    await pumpDrive(tester);

    await tester.tap(find.byKey(const ValueKey('drive-entry-notes.txt')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('drive-action-download')));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('drive-status')), findsNothing);
  });
}

/// A 1x1 transparent PNG: the smallest valid image for Image.memory.
const _onePixelPng = <int>[
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, // signature
  0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52, // IHDR
  0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, // 1x1
  0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4, 0x89,
  0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41, 0x54, // IDAT
  0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00, 0x05, 0x00, 0x01,
  0x0D, 0x0A, 0x2D, 0xB4,
  0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, // IEND
  0xAE, 0x42, 0x60, 0x82,
];
