// The avatar bridge is the one place the call and the page agree on a wire
// format: host -> page JavaScript calls and page -> host JSON channel
// messages. Both directions are pure string handling, so they are tested
// without a WebView.

import 'package:flutter_test/flutter_test.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:asuna/features/call/avatar_webview.dart';

void main() {
  group('host commands', () {
    test('setToken injects the token as a JSON string literal', () {
      expect(
        AvatarBridge.setToken('abc123'),
        'AsunaAvatar.setToken("abc123")',
      );
    });

    test('setToken escapes quotes and backslashes', () {
      expect(
        AvatarBridge.setToken('a"b\\c'),
        'AsunaAvatar.setToken("a\\"b\\\\c")',
      );
    });

    test('setState names a page state', () {
      expect(
        AvatarBridge.setState('listening'),
        'AsunaAvatar.setState("listening")',
      );
    });

    test('play carries the audio path and the playback id', () {
      expect(
        AvatarBridge.play('/api/audio/a.mp3', 'call-1'),
        'AsunaAvatar.play("/api/audio/a.mp3", "call-1")',
      );
    });

    test('play escapes both arguments independently', () {
      expect(
        AvatarBridge.play('/a"b.mp3', 'id"1'),
        'AsunaAvatar.play("/a\\"b.mp3", "id\\"1")',
      );
    });

    test('stop takes no arguments', () {
      expect(AvatarBridge.stop(), 'AsunaAvatar.stop()');
    });
  });

  group('page messages', () {
    test('a JSON object is decoded', () {
      expect(AvatarBridge.parseMessage('{"type":"ready"}'), {
        'type': 'ready',
      });
      expect(
        AvatarBridge.parseMessage(
          '{"type":"playback-ended","id":"call-1"}',
        ),
        {'type': 'playback-ended', 'id': 'call-1'},
      );
    });

    test('garbage is ignored instead of throwing', () {
      expect(AvatarBridge.parseMessage('not json'), isNull);
      expect(AvatarBridge.parseMessage(''), isNull);
    });

    test('a non-object JSON value is ignored', () {
      expect(AvatarBridge.parseMessage('[1,2,3]'), isNull);
      expect(AvatarBridge.parseMessage('"ready"'), isNull);
    });
  });

  group('page URL', () {
    test('trailing slashes are stripped from the server URL', () {
      expect(avatarBaseUrl('http://host:8443/'), 'http://host:8443');
      expect(avatarBaseUrl('http://host:8443///'), 'http://host:8443');
      expect(avatarBaseUrl('http://host:8443'), 'http://host:8443');
    });
  });

  group('WebViewAvatar', () {
    test('commands run through the injected JavaScript runner', () async {
      final scripts = <String>[];
      final avatar = WebViewAvatar(runJavaScript: (script) async {
        scripts.add(script);
      });

      avatar.setToken('t');
      avatar.setState('thinking');
      avatar.play('/a.mp3', 'call-1');
      avatar.stop();
      await pumpEventQueue();

      expect(scripts, [
        'AsunaAvatar.setToken("t")',
        'AsunaAvatar.setState("thinking")',
        'AsunaAvatar.play("/a.mp3", "call-1")',
        'AsunaAvatar.stop()',
      ]);
    });

    test('platform channel messages are decoded onto the event stream',
        () async {
      final avatar = WebViewAvatar(runJavaScript: (_) async {});
      final received = <Map<String, dynamic>>[];
      final subscription = avatar.messages.listen(received.add);
      addTearDown(subscription.cancel);

      avatar.handlePlatformMessage(
        const JavaScriptMessage(message: '{"type":"ready"}'),
      );
      avatar.handlePlatformMessage(
        const JavaScriptMessage(message: 'not json'),
      );
      await pumpEventQueue();

      expect(received, [
        {'type': 'ready'},
      ]);
    });
  });
}
