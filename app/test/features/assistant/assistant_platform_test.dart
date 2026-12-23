// The assistant platform seam: launch payload parsing and the method-channel
// wrapper. The real Android bridge is not under test here (no device in the
// Linux test runner); everything is exercised with a mocked channel.
import 'dart:convert';


import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:asuna/features/assistant/assistant_platform.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('AssistantLaunch', () {
    test('parses every launch kind', () {
      expect(
        AssistantLaunch.fromMap({'kind': 'quick-sheet'}),
        const AssistantLaunch(kind: AssistantLaunchKind.quickSheet),
      );
      expect(
        AssistantLaunch.fromMap({'kind': 'process-text', 'text': 'selected'}),
        const AssistantLaunch(
          kind: AssistantLaunchKind.processText,
          text: 'selected',
        ),
      );
      expect(
        AssistantLaunch.fromMap({
          'kind': 'send',
          'text': 'shared',
          'droppedImage': true,
        }),
        const AssistantLaunch(
          kind: AssistantLaunchKind.send,
          text: 'shared',
          droppedImage: true,
        ),
      );
    });

    test('ignores unknown or missing kinds', () {
      expect(AssistantLaunch.fromMap(null), isNull);
      expect(AssistantLaunch.fromMap({'kind': 'camera'}), isNull);
      expect(AssistantLaunch.fromMap({'text': 'x'}), isNull);
    });

    test('round-trips through the channel map', () {
      const launch = AssistantLaunch(
        kind: AssistantLaunchKind.processText,
        text: 'hello',
      );
      expect(AssistantLaunch.fromMap(launch.toMap()), launch);
    });

    test('only a selection launch can return text', () {
      expect(
        const AssistantLaunch(kind: AssistantLaunchKind.processText)
            .canReturnText,
        isTrue,
      );
      expect(
        const AssistantLaunch(kind: AssistantLaunchKind.quickSheet)
            .canReturnText,
        isFalse,
      );
      expect(
        const AssistantLaunch(kind: AssistantLaunchKind.send).canReturnText,
        isFalse,
      );
    });
  });

  group('MethodChannelAssistantPlatform', () {
    const channel = MethodChannel('asuna/assistant');
    late MethodChannelAssistantPlatform platform;
    late List<MethodCall> calls;

    void mockHandler(Future<Object?> Function(MethodCall call) handler) {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) {
            calls.add(call);
            return handler(call);
          });
    }

    setUp(() {
      calls = [];
      platform = MethodChannelAssistantPlatform(channel: channel);
      mockHandler((call) async => switch (call.method) {
        'initialLaunch' => {'kind': 'quick-sheet'},
        'assistantRoleHeld' => true,
        'requestAssistantRole' => false,
        'captureScreenshot' => base64Encode([1, 2, 3]),
        _ => null,
      });
    });

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    test('consumes the starting intent', () async {
      expect(
        await platform.initialLaunch(),
        const AssistantLaunch(kind: AssistantLaunchKind.quickSheet),
      );
      expect(calls.single.method, 'initialLaunch');
    });

    test('reads and requests the assistant role', () async {
      expect(await platform.isAssistantRoleHeld(), isTrue);
      expect(await platform.requestAssistantRole(), isFalse);
      expect(calls.map((call) => call.method), [
        'assistantRoleHeld',
        'requestAssistantRole',
      ]);
    });

    test('decodes a screenshot from base64', () async {
      expect(await platform.captureScreenshot(), Uint8List.fromList([1, 2, 3]));
    });

    test('a declined screenshot is null', () async {
      mockHandler((call) async => null);
      expect(await platform.captureScreenshot(), isNull);
    });

    test('forwards the reply for a selection launch', () async {
      await platform.finishWithText('the answer');
      expect(calls.single.method, 'finishWithText');
      expect(calls.single.arguments, {'text': 'the answer'});
    });

    test('delivers launch intents that arrive while running', () async {
      final launches = <AssistantLaunch>[];
      final subscription = platform.launches.listen(launches.add);
      await TestDefaultBinaryMessengerBinding
          .instance
          .defaultBinaryMessenger
          .handlePlatformMessage(
            channel.name,
            const StandardMethodCodec().encodeMethodCall(
              const MethodCall('launch', {'kind': 'send', 'text': 'shared'}),
            ),
            (_) {},
          );
      await pumpEventQueue();
      expect(launches, [
        const AssistantLaunch(kind: AssistantLaunchKind.send, text: 'shared'),
      ]);
      await subscription.cancel();
    });

    test('the Linux platform is a supported no-op', () async {
      const linux = UnsupportedAssistantPlatform();
      expect(linux.isSupported, isFalse);
      expect(await linux.initialLaunch(), isNull);
      expect(await linux.captureScreenshot(), isNull);
      expect(await linux.launches.toList(), isEmpty);
    });
  });
}
