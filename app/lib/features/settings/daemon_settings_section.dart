import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:asuna/ui/theme/sao_theme.dart';
import 'package:asuna/ui/widgets/section_label.dart';
import 'package:asuna/ui/widgets/selection_bar.dart';

import 'daemon_settings.dart';

/// The daemon's runtime settings inside the settings panel.
///
/// Every tap is one authenticated POST; the daemon validates and answers with
/// the new state, so the rows always show what is actually in effect. The
/// effort list is the selected model's own variants - switching the model
/// clears an effort the new model does not have.
class DaemonSettingsSection extends ConsumerWidget {
  const DaemonSettingsSection({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final sao = context.sao;
    final settings = ref.watch(daemonSettingsProvider);
    final notifier = ref.read(daemonSettingsProvider.notifier);
    return Padding(
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 8,
        children: [
          const SaoSectionLabel('Asuna settings'),
          Text(
            'The daemon\'s defaults come from the Nix configuration; changes '
            'here apply to the next turn.',
            style: TextStyle(
              fontFamily: 'SAOUI',
              fontSize: 10,
              color: sao.muted,
            ),
          ),
          settings.when(
            loading: () => Text(
              'Loading...',
              key: const ValueKey('daemon-settings-loading'),
              style: TextStyle(
                fontFamily: 'SAOUI',
                fontSize: 11,
                color: sao.muted,
              ),
            ),
            error: (error, _) => Row(
              children: [
                Expanded(
                  child: Text(
                    'Unavailable: $error',
                    key: const ValueKey('daemon-settings-error'),
                    style: TextStyle(
                      fontFamily: 'SAOUI',
                      fontSize: 11,
                      color: sao.danger,
                    ),
                  ),
                ),
                TextButton(
                  key: const ValueKey('daemon-settings-retry'),
                  onPressed: () =>
                      ref.invalidate(daemonSettingsProvider),
                  child: Text(
                    'RETRY',
                    style: TextStyle(
                      fontFamily: 'SAOUI',
                      fontSize: 10,
                      color: sao.link,
                    ),
                  ),
                ),
              ],
            ),
            data: (settings) => _Loaded(settings: settings, notifier: notifier),
          ),
        ],
      ),
    );
  }
}

class _Loaded extends StatelessWidget {
  const _Loaded({required this.settings, required this.notifier});

  final DaemonSettings settings;
  final DaemonSettingsNotifier notifier;

  @override
  Widget build(BuildContext context) {
    final sao = context.sao;
    final efforts = settings.efforts;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 6,
      children: [
        _SubLabel('Whisper model'),
        for (final model in settings.whisperModels)
          SaoSelectionRow(
            key: ValueKey('whisper-model-$model'),
            label: model,
            selected: settings.whisperModel == model,
            onTap: () => notifier.save({'whisper_model': model}),
          ),
        const SizedBox(height: 6),
        _SubLabel('Voice'),
        SaoSelectionRow(
          key: const ValueKey('clip-reactions'),
          label: 'Clip reactions',
          trailing: Text(
            settings.clipReactions ? 'ON' : 'OFF',
            style: TextStyle(
              fontFamily: 'SAOUI',
              fontSize: 11,
              letterSpacing: 1,
              color: settings.clipReactions ? sao.selection : sao.muted,
            ),
          ),
          onTap: () =>
              notifier.save({'clip_reactions': !settings.clipReactions}),
        ),
        const SizedBox(height: 6),
        _SubLabel('OpenCode model'),
        if (settings.models.isEmpty)
          Text(
            'No model list (OpenCode server offline).',
            key: const ValueKey('daemon-models-empty'),
            style: TextStyle(
              fontFamily: 'SAOUI',
              fontSize: 11,
              color: sao.muted,
            ),
          ),
        for (final model in settings.models)
          SaoSelectionRow(
            key: ValueKey('opencode-model-${model.ref}'),
            label: model.name,
            selected: settings.opencodeModel == model.ref,
            onTap: () => notifier.save({
              'opencode_model': model.ref,
              // Keep the effort only when the new model has it.
              'opencode_effort': model.variants.contains(settings.opencodeEffort)
                  ? settings.opencodeEffort
                  : '',
            }),
          ),
        if (efforts.isNotEmpty) ...[
          const SizedBox(height: 6),
          _SubLabel('Effort'),
          SaoSelectionRow(
            key: const ValueKey('opencode-effort-default'),
            label: 'Model default',
            selected: settings.opencodeEffort.isEmpty,
            onTap: () => notifier.save({'opencode_effort': ''}),
          ),
          for (final effort in efforts)
            SaoSelectionRow(
              key: ValueKey('opencode-effort-$effort'),
              label: effort,
              selected: settings.opencodeEffort == effort,
              onTap: () => notifier.save({'opencode_effort': effort}),
            ),
        ],
      ],
    );
  }
}

class _SubLabel extends StatelessWidget {
  const _SubLabel(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Text(
    text.toUpperCase(),
    style: TextStyle(
      fontFamily: 'SAOUI',
      fontSize: 10,
      letterSpacing: 1,
      color: context.sao.muted,
    ),
  );
}
