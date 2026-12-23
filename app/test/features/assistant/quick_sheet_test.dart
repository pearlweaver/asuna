// The quick sheet: its controller against a mocked daemon and faked platform
// edges (recorder, assistant platform), plus one widget test of the surface.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http_mock_adapter/http_mock_adapter.dart';
import 'package:asuna/core/api/api_client.dart';
import 'package:asuna/core/voice/voice_recorder.dart';
import 'package:asuna/features/assistant/assistant_platform.dart';
import 'package:asuna/features/assistant/quick_sheet.dart';
import 'package:asuna/ui/theme/sao_theme.dart';

class _FakePlatform implements AssistantPlatform {
  final StreamController<AssistantLaunch> _launches =
      StreamController.broadcast();
  final List<String> returnedText = [];
  int finishes = 0;
  Uint8List? nextScreenshot;

  @override
  bool get isSupported => true;

  @override
  Stream<AssistantLaunch> get launches => _launches.stream;

  @override
  Future<AssistantLaunch?> initialLaunch() async => null;

  @override
  Future<bool> isAssistantRoleHeld() async => true;

  @override
  Future<bool> requestAssistantRole() async => true;

  @override
  Future<void> openAssistantSettings() async {}

  @override
  Future<Uint8List?> captureScreenshot() async => nextScreenshot;

  @override
  Future<void> finishWithText(String text) async => returnedText.add(text);

  @override
  Future<void> finish() async => finishes++;

  void launch(AssistantLaunch launch) => _launches.add(launch);

  Future<void> close() => _launches.close();
}

class _FakeRecorder implements VoiceRecorder {
  String? nextPath;
  int starts = 0;
  int stops = 0;
  bool deny = false;

  @override
  bool get isSupported => true;

  @override
  Future<void> start({bool requestAudioFocus = true}) async {
    starts++;
    if (deny) throw const MicrophonePermissionDenied();
  }

  @override
  Future<String?> stop() async {
    stops++;
    return nextPath;
  }

  @override
  Future<void> cancel() async {}

  @override
  Stream<double> amplitudes({
    Duration interval = const Duration(milliseconds: 50),
  }) => const Stream.empty();
}

class _Requests extends Interceptor {
  final List<RequestOptions> calls = [];

  RequestOptions last(String path) =>
      calls.lastWhere((call) => call.path == path);

  @override
  void onRequest(RequestOptions options, RequestInterceptorHandler handler) {
    calls.add(options);
    handler.next(options);
  }
}

void main() {
  late Dio dio;
  late DioAdapter adapter;
  late _Requests requests;
  late _FakeRecorder recorder;
  late _FakePlatform platform;
  late QuickSheetController controller;
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('asuna_quick_sheet');
    dio = Dio(BaseOptions(baseUrl: 'http://daemon'));
    adapter = DioAdapter(dio: dio);
    requests = _Requests();
    dio.interceptors.add(requests);
    recorder = _FakeRecorder();
    recorder.nextPath = '${tempDir.path}/clip.m4a';
    await File(recorder.nextPath!).writeAsBytes(const [1, 2, 3]);
    platform = _FakePlatform();
    controller = QuickSheetController(
      api: ApiClient(dio: dio),
      recorder: recorder,
      platform: platform,
      tier: 2,
    );
  });

  tearDown(() async {
    controller.dispose();
    await platform.close();
    await tempDir.delete(recursive: true);
  });

  test('typing sends the message on the pinned tier and shows the reply',
      () async {
    adapter.onPost(
      '/api/text',
      (server) => server.reply(200, {'text': 'Asuna answers', 'tier': 2}),
      data: Matchers.any,
    );

    await controller.sendText('  hello  ');

    expect(controller.phase, QuickSheetPhase.replied);
    expect(controller.reply, 'Asuna answers');
    final body = requests.last('/api/text').data as Map<String, dynamic>;
    expect(body['message'], 'hello');
    expect(body['tier'], 2);
    expect(body.containsKey('images'), isFalse);
  });

  test('an empty message with no screenshot is not sent', () async {
    await controller.sendText('   ');
    expect(requests.calls, isEmpty);
    expect(controller.phase, QuickSheetPhase.idle);
  });

  test('a captured screenshot rides along as an image attachment', () async {
    platform.nextScreenshot = Uint8List.fromList([9, 8, 7]);
    await controller.captureScreenshot();
    expect(controller.screenshot, isNotNull);

    adapter.onPost(
      '/api/text',
      (server) => server.reply(200, {'text': 'I see it'}),
      data: Matchers.any,
    );
    await controller.sendText('what is this?');

    final body = requests.last('/api/text').data as Map<String, dynamic>;
    expect(body['images'], ['data:image/png;base64,${base64Encode([9, 8, 7])}']);
    expect(controller.screenshot, isNull, reason: 'consumed by the send');
  });

  test('a declined screenshot is an error, not an empty attachment', () async {
    platform.nextScreenshot = null;
    await controller.captureScreenshot();
    expect(controller.screenshot, isNull);
    expect(controller.phase, QuickSheetPhase.error);
    expect(controller.error, contains('cancelled'));
  });

  test('the mic records, stops and uploads the clip with the tier', () async {
    adapter.onPost(
      '/api/voice',
      (server) => server.reply(200, {'text': 'heard you', 'tier': 2}),
      data: Matchers.any,
    );

    await controller.toggleMic();
    expect(controller.recording, isTrue);
    await controller.toggleMic();

    expect(recorder.starts, 1);
    expect(recorder.stops, 1);
    expect(controller.phase, QuickSheetPhase.replied);
    expect(controller.reply, 'heard you');
    final form = requests.last('/api/voice').data as FormData;
    expect(
      form.fields.firstWhere((entry) => entry.key == 'tier').value,
      '2',
    );
    expect(form.files.single.key, 'audio');
  });

  test('a denied microphone shows the reason and stays idle-ish', () async {
    recorder.deny = true;
    await controller.toggleMic();
    expect(controller.phase, QuickSheetPhase.error);
    expect(controller.error, contains('Microphone permission denied'));
  });

  test('a daemon error surfaces its message', () async {
    adapter.onPost(
      '/api/text',
      (server) => server.reply(500, {'error': 'model exploded'}),
      data: Matchers.any,
    );
    await controller.sendText('hi');
    expect(controller.phase, QuickSheetPhase.error);
    expect(controller.error, 'model exploded');
  });

  test('a question reply becomes a note instead of a silent dead end',
      () async {
    adapter.onPost(
      '/api/text',
      (server) => server.reply(200, {
        'question_required': true,
        'request_id': 'q1',
        'questions': [
          {'question': 'Which one?', 'options': ['a', 'b']},
        ],
      }),
      data: Matchers.any,
    );
    await controller.sendText('do it');
    expect(controller.note, contains('question'));
    expect(controller.reply, isNull);
  });

  test('a selection launch returns the reply to the caller', () async {
    adapter.onPost(
      '/api/text',
      (server) => server.reply(200, {'text': 'the answer'}),
      data: Matchers.any,
    );
    await controller.sendText('fix this');
    await controller.useReply();
    expect(platform.returnedText, ['the answer']);
  });

  testWidgets('the sheet shows the tier, sends typed text and renders a reply',
      (tester) async {
    adapter.onPost(
      '/api/text',
      (server) => server.reply(200, {'text': 'rendered reply'}),
      data: Matchers.any,
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: Sao.dark,
        home: Scaffold(
          body: QuickSheet(controller: controller),
        ),
      ),
    );

    expect(find.byKey(const ValueKey('quick-sheet-tier')), findsOneWidget);
    expect(find.text('TIER 2'), findsOneWidget);

    await tester.enterText(
      find.byKey(const ValueKey('quick-sheet-input')),
      'hello there',
    );
    await tester.tap(find.byKey(const ValueKey('quick-sheet-send')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(find.byKey(const ValueKey('quick-sheet-reply')), findsOneWidget);
    expect(find.text('rendered reply'), findsOneWidget);
  });
}
