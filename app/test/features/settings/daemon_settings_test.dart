// The daemon settings surface: payload parsing, the /api/settings round trip
// over a mocked Dio, and the section widget with a fake notifier - including
// that the effort list follows the selected model.
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http_mock_adapter/http_mock_adapter.dart';
import 'package:asuna/core/api/api_client.dart';
import 'package:asuna/features/settings/daemon_settings.dart';
import 'package:asuna/features/settings/daemon_settings_section.dart';
import 'package:asuna/ui/theme/sao_theme.dart';

const Map<String, dynamic> _payload = {
  'settings': {
    'whisper_model': 'small',
    'clip_reactions': true,
    'opencode_model': 'opencode/m1',
    'opencode_effort': 'high',
  },
  'defaults': {
    'whisper_model': 'small',
    'clip_reactions': true,
    'opencode_model': 'opencode/m1',
    'opencode_effort': '',
  },
  'whisper_models': ['small', 'tiny'],
  'models': [
    {
      'id': 'm1',
      'providerID': 'opencode',
      'name': 'Model One',
      'variants': ['low', 'high'],
    },
    {
      'id': 'm2',
      'providerID': 'opencode',
      'name': 'Model Two',
      'variants': ['minimal', 'medium'],
    },
  ],
};

class _FakeDaemonSettingsNotifier extends DaemonSettingsNotifier {
  _FakeDaemonSettingsNotifier(this.current);

  DaemonSettings current;
  final List<Map<String, Object?>> saved = [];

  @override
  Future<DaemonSettings> build() async => current;

  @override
  Future<void> save(Map<String, Object?> patch) async {
    saved.add(patch);
    current = DaemonSettings(
      values: {...current.values, ...patch},
      defaults: current.defaults,
      whisperModels: current.whisperModels,
      models: current.models,
    );
    state = AsyncData(current);
  }
}

void main() {
  group('DaemonSettings', () {
    test('parses the daemon payload and derives the effort options', () {
      final settings = DaemonSettings.fromJson(Map<String, dynamic>.from(_payload));
      expect(settings.whisperModel, 'small');
      expect(settings.clipReactions, isTrue);
      expect(settings.opencodeModel, 'opencode/m1');
      expect(settings.opencodeEffort, 'high');
      expect(settings.efforts, ['low', 'high']);
      expect(settings.models.first.name, 'Model One');
      expect(settings.whisperModels, ['small', 'tiny']);
    });

    test('an unknown selected model has no effort options', () {
      final settings = DaemonSettings.fromJson({
        ..._payload,
        'settings': {..._payload['settings']!, 'opencode_model': 'opencode/gone'},
      });
      expect(settings.efforts, isEmpty);
    });

    test('a model entry without a provider is ignored', () {
      final settings = DaemonSettings.fromJson({
        ..._payload,
        'models': [
          {'id': 'm1'},
          {'id': 'm2', 'providerID': 'p', 'variants': ['a']},
        ],
      });
      expect(settings.models.map((model) => model.ref), ['p/m2']);
    });
  });

  group('DaemonSettingsRepository', () {
    late Dio dio;
    late DioAdapter adapter;
    late DaemonSettingsRepository repository;

    setUp(() {
      dio = Dio(BaseOptions(baseUrl: 'http://daemon'));
      adapter = DioAdapter(dio: dio);
      repository = DaemonSettingsRepository(api: ApiClient(dio: dio));
    });

    test('loads the settings from /api/settings', () async {
      adapter.onGet('/api/settings', (server) => server.reply(200, _payload));
      final settings = await repository.load();
      expect(settings.opencodeModel, 'opencode/m1');
    });

    test('saves a patch and reads the daemon answer', () async {
      final requests = <RequestOptions>[];
      dio.interceptors.add(InterceptorsWrapper(
        onRequest: (options, handler) {
          requests.add(options);
          handler.next(options);
        },
      ));
      adapter.onPost(
        '/api/settings',
        (server) => server.reply(200, {
          ..._payload,
          'settings': {..._payload['settings']!, 'whisper_model': 'tiny'},
        }),
        data: {'whisper_model': 'tiny'},
      );
      final settings = await repository.save({'whisper_model': 'tiny'});
      expect(settings.whisperModel, 'tiny');
      expect(requests.single.path, '/api/settings');
      expect(requests.single.data, {'whisper_model': 'tiny'});
    });
  });

  group('DaemonSettingsSection', () {
    late _FakeDaemonSettingsNotifier notifier;

    Future<void> pump(WidgetTester tester) async {
      final settings = DaemonSettings.fromJson(
        Map<String, dynamic>.from(_payload),
      );
      notifier = _FakeDaemonSettingsNotifier(settings);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            daemonSettingsProvider.overrideWith(() => notifier),
          ],
          child: MaterialApp(
            theme: Sao.dark,
            home: Scaffold(
              body: SingleChildScrollView(child: DaemonSettingsSection()),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    testWidgets('shows the current values and the selected model efforts',
        (tester) async {
      await pump(tester);
      expect(find.byKey(const ValueKey('whisper-model-small')), findsOneWidget);
      expect(find.byKey(const ValueKey('clip-reactions')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('opencode-effort-low')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('opencode-effort-high')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('opencode-effort-minimal')),
        findsNothing,
        reason: 'minimal belongs to the other model',
      );
    });

    testWidgets('switching model clears an effort the new model lacks',
        (tester) async {
      await pump(tester);
      await tester.ensureVisible(
        find.byKey(const ValueKey('opencode-model-opencode/m2')),
      );
      await tester.tap(find.byKey(const ValueKey('opencode-model-opencode/m2')));
      await tester.pumpAndSettle();
      expect(notifier.saved.single, {
        'opencode_model': 'opencode/m2',
        'opencode_effort': '',
      });
      expect(
        find.byKey(const ValueKey('opencode-effort-medium')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('opencode-effort-high')),
        findsNothing,
      );
    });

    testWidgets('every row saves its own key', (tester) async {
      await pump(tester);
      await tester.tap(find.byKey(const ValueKey('clip-reactions')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(
        find.byKey(const ValueKey('whisper-model-tiny')),
      );
      await tester.tap(find.byKey(const ValueKey('whisper-model-tiny')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(
        find.byKey(const ValueKey('opencode-effort-low')),
      );
      await tester.tap(find.byKey(const ValueKey('opencode-effort-low')));
      await tester.pumpAndSettle();
      expect(notifier.saved, [
        {'clip_reactions': false},
        {'whisper_model': 'tiny'},
        {'opencode_effort': 'low'},
      ]);
    });
  });
}
