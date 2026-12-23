// The home-screen widget bridge: what the app publishes over the channel.
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:asuna/core/widgets/home_widget_bridge.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('asuna/widget');
  late List<MethodCall> calls;
  late MethodChannelHomeWidgetPublisher publisher;

  setUp(() {
    calls = [];
    publisher = MethodChannelHomeWidgetPublisher();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          return null;
        });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  test('publishes the status and the last reply together', () async {
    await publisher.publish(status: 'ONLINE', lastReply: 'Hello');
    expect(calls.single.method, 'publish');
    expect(calls.single.arguments, {'status': 'ONLINE', 'lastReply': 'Hello'});
  });

  test('publishes only what changed', () async {
    await publisher.publish(lastReply: 'Just this');
    expect(calls.single.arguments, {'lastReply': 'Just this'});
  });

  test('publishing nothing is not a request', () async {
    await publisher.publish();
    expect(calls, isEmpty);
  });

  test('a missing bridge never throws', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    // A platform without a widget has no handler: best effort, no error.
    await publisher.publish(status: 'OFFLINE', lastReply: 'x');
  });
}
