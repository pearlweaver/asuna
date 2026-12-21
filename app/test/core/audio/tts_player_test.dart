import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http_mock_adapter/http_mock_adapter.dart';
import 'package:perla/core/api/endpoints.dart';
import 'package:perla/core/audio/daemon_tts_player.dart';
import 'package:perla/core/audio/just_audio_tts_player.dart';
import 'package:perla/core/audio/tts_player.dart';

import '../../helpers/fake_api.dart';

void main() {
  late Dio dio;
  late DioAdapter adapter;

  setUp(() {
    dio = Dio(BaseOptions(baseUrl: 'http://127.0.0.1:8443'));
    adapter = DioAdapter(dio: dio);
  });

  TtsPlayer create({required bool isLinux, required bool isLocalSource}) =>
      createTtsPlayer(
        isLinux: isLinux,
        isLocalSource: isLocalSource,
        api: fakeApi(adapter, token: 'tok'),
        baseUrl: () => 'http://127.0.0.1:8443',
        token: () => 'tok',
      );

  test('a local Linux source speaks through the daemon', () async {
    adapter.onPost(
      Api.speakLocal,
      data: {'text': 'hi'},
      (s) => s.reply(200, {'spoken': true}),
    );
    final player = create(isLinux: true, isLocalSource: true);
    expect(player, isA<DaemonTtsPlayer>());
    await player.speak(text: 'hi');
    await player.stop();
  });

  test('a remote source plays the returned audio url', () {
    expect(
      create(isLinux: true, isLocalSource: false),
      isA<JustAudioTtsPlayer>(),
    );
  });

  test('an Android local source plays the returned audio url', () {
    expect(
      create(isLinux: false, isLocalSource: true),
      isA<JustAudioTtsPlayer>(),
    );
  });

  test('an Android remote source plays the returned audio url', () {
    expect(
      create(isLinux: false, isLocalSource: false),
      isA<JustAudioTtsPlayer>(),
    );
  });
}
