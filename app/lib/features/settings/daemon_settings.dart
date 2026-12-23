import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:asuna/core/api/api_client.dart';
import 'package:asuna/core/api/endpoints.dart';
import 'package:asuna/core/providers.dart';

/// One OpenCode model as the daemon advertises it.
class DaemonModel {
  const DaemonModel({
    required this.id,
    required this.providerId,
    required this.name,
    required this.variants,
  });

  final String id;
  final String providerId;
  final String name;

  /// The model's reasoning variants ("efforts"): low, high, max, ...
  final List<String> variants;

  /// The `provider/model` reference the settings store.
  String get ref => '$providerId/$id';

  static DaemonModel? fromJson(Object? json) {
    if (json is! Map) return null;
    final id = json['id'];
    final provider = json['providerID'];
    if (id is! String || provider is! String) return null;
    return DaemonModel(
      id: id,
      providerId: provider,
      name: json['name'] as String? ?? id,
      variants: [
        for (final variant in json['variants'] as List? ?? const [])
          if (variant is String) variant,
      ],
    );
  }
}

/// The daemon's runtime settings plus everything the pickers need.
///
/// [values] is what is in effect, [defaults] the Nix-provided values behind
/// it (the overlay only holds what the user changed).
class DaemonSettings {
  const DaemonSettings({
    required this.values,
    required this.defaults,
    required this.whisperModels,
    required this.models,
  });

  final Map<String, Object?> values;
  final Map<String, Object?> defaults;
  final List<String> whisperModels;
  final List<DaemonModel> models;

  String get whisperModel => values['whisper_model'] as String? ?? '';
  bool get clipReactions => values['clip_reactions'] == true;
  String get opencodeModel => values['opencode_model'] as String? ?? '';
  String get opencodeEffort => values['opencode_effort'] as String? ?? '';

  /// The effort options of the selected model (empty when it has none or is
  /// not in the catalog).
  List<String> get efforts {
    for (final model in models) {
      if (model.ref == opencodeModel) return model.variants;
    }
    return const [];
  }

  static DaemonSettings fromJson(Map<String, dynamic> json) {
    Map<String, Object?> object(Object? value) => value is Map
        ? {for (final entry in value.entries) '${entry.key}': entry.value}
        : const {};
    return DaemonSettings(
      values: object(json['settings']),
      defaults: object(json['defaults']),
      whisperModels: [
        for (final model in json['whisper_models'] as List? ?? const [])
          if (model is String) model,
      ],
      models: [
        for (final model in json['models'] as List? ?? const [])
          ?DaemonModel.fromJson(model),
      ],
    );
  }
}

/// Loads and changes the daemon's runtime settings over the authenticated
/// `/api/settings` route.
class DaemonSettingsRepository {
  DaemonSettingsRepository({required this._api});

  final ApiClient _api;

  Future<DaemonSettings> load() async =>
      DaemonSettings.fromJson(await _api.getJson(Api.settings));

  /// Saves [patch] and returns the new state; the daemon validates it.
  Future<DaemonSettings> save(Map<String, Object?> patch) async =>
      DaemonSettings.fromJson(await _api.postJson(Api.settings, body: patch));
}

final daemonSettingsRepositoryProvider = Provider<DaemonSettingsRepository>(
  (ref) => DaemonSettingsRepository(api: ref.watch(apiClientProvider)),
);

/// The live daemon settings; [DaemonSettingsNotifier.save] publishes the
/// daemon's answer so every picker rebuilds immediately.
class DaemonSettingsNotifier extends AsyncNotifier<DaemonSettings> {
  @override
  Future<DaemonSettings> build() =>
      ref.watch(daemonSettingsRepositoryProvider).load();

  Future<void> save(Map<String, Object?> patch) async {
    final repository = ref.read(daemonSettingsRepositoryProvider);
    state = const AsyncLoading();
    state = await AsyncValue.guard(() => repository.save(patch));
  }
}

final daemonSettingsProvider =
    AsyncNotifierProvider<DaemonSettingsNotifier, DaemonSettings>(
      DaemonSettingsNotifier.new,
    );
