import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http_mock_adapter/http_mock_adapter.dart';
import 'package:asuna/core/api/endpoints.dart';
import 'package:asuna/core/audio/daemon_tts_player.dart';
import 'package:asuna/core/audio/just_audio_tts_player.dart';
import 'package:asuna/core/audio/tts_player.dart';

import '../../helpers/fake_api.dart';

/// A URL player stand-in that records clip URLs instead of touching audio.
class _RecordingClipPlayer implements TtsPlayer {
  final List<String> clips = [];

  @override
  Future<void> playClip(String audioUrl) async => clips.add(audioUrl);

  @override
  Future<void> speak({required String text, String? audioUrl}) async {}

  @override
  Future<void> stop() async {}
}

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

  test('a local Linux source replays clips by URL, never through '
      'speak-local', () async {
    final clip = _RecordingClipPlayer();
    final player = createTtsPlayer(
      isLinux: true,
      isLocalSource: true,
      api: fakeApi(adapter, token: 'tok'),
      baseUrl: () => 'http://127.0.0.1:8443',
      token: () => 'tok',
      createUrlPlayer: () => clip,
    );
    expect(player, isA<DaemonTtsPlayer>());

    // No /api/speak-local mock is registered: posting there would throw.
    await player.playClip('/api/voice/turn.wav');
    expect(clip.clips, ['/api/voice/turn.wav']);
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
