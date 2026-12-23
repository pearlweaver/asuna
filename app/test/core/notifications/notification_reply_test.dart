// The notification's inline reply: the pure send path (the background entry
// point itself needs a device) and the payload's tier parsing.
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http_mock_adapter/http_mock_adapter.dart';
import 'package:asuna/core/api/api_client.dart';
import 'package:asuna/core/notifications/notification_backend.dart';
import 'package:asuna/core/notifications/notification_reply.dart';

void main() {
  group('replyTierFromPayload', () {
    test('reads the tier the reply notification was raised for', () {
      expect(replyTierFromPayload('reply:1'), 1);
      expect(replyTierFromPayload('reply:2'), 2);
    });

    test('falls back to tier 1 for anything else', () {
      expect(replyTierFromPayload(null), 1);
      expect(replyTierFromPayload(''), 1);
      expect(replyTierFromPayload('reminder:ab'), 1);
      expect(replyTierFromPayload('reply:9'), 1);
      expect(replyTierFromPayload('reply:'), 1);
    });
  });

  group('sendNotificationReply', () {
    late Dio dio;
    late DioAdapter adapter;
    late ApiClient api;

    setUp(() {
      dio = Dio(BaseOptions(baseUrl: 'http://daemon'));
      adapter = DioAdapter(dio: dio);
      api = ApiClient(dio: dio);
    });

    test('posts the typed text to its tier', () async {
      adapter.onPost(
        '/api/text',
        (server) => server.reply(200, {'text': 'ok'}),
        data: {'message': 'do the thing', 'tier': 2},
      );
      await sendNotificationReply(
        api: api,
        actionId: replyActionId,
        input: '  do the thing  ',
        tier: 2,
      );
    });

    test('ignores other actions, empty input and no input', () async {
      // No adapter stubs: any request would fail the test.
      await sendNotificationReply(
        api: api,
        actionId: 'other',
        input: 'text',
        tier: 1,
      );
      await sendNotificationReply(
        api: api,
        actionId: replyActionId,
        input: '   ',
        tier: 1,
      );
      await sendNotificationReply(
        api: api,
        actionId: replyActionId,
        input: null,
        tier: 1,
      );
    });
  });
}
