import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:asuna/core/api/api_exception.dart';
import 'package:asuna/core/auth/auth_controller.dart';
import 'package:asuna/features/assistant/assistant_providers.dart';
import 'package:asuna/core/notifications/notification_service.dart';
import 'package:asuna/core/settings/settings_repository.dart';
import 'package:asuna/data/db/app_database.dart';
import 'package:asuna/data/models/reminders.dart';
import 'package:asuna/ui/theme/sao_theme.dart';
import 'package:asuna/ui/widgets/panel.dart';
import 'package:asuna/ui/widgets/ring_icon.dart';
import 'package:asuna/ui/widgets/sao_window.dart';
import 'package:asuna/ui/widgets/section_label.dart';
import 'package:asuna/ui/widgets/selection_bar.dart';

import 'settings_providers.dart';
import 'daemon_settings_section.dart';

/// The settings panel: server, credentials, theme, toggles, cache and sign out.
///
/// A [ConsumerStatefulWidget] only because the text fields need controllers;
/// every value it shows comes from the providers it watches.
class SettingsScreen extends ConsumerStatefulWidget {
  const SettingsScreen({super.key});

  @override
  ConsumerState<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends ConsumerState<SettingsScreen> {
  late final TextEditingController _serverUrl;
  final _gatePassword = TextEditingController();
  final _elevationToken = TextEditingController();

  bool _serverSaved = false;
  bool _gateBusy = false;
  bool _elevateBusy = false;
  ({String text, bool error})? _gateStatus;
  ({String text, bool error})? _elevationStatus;
  ({String text, bool error})? _assistantStatus;

  @override
  void initState() {
    super.initState();
    _serverUrl = TextEditingController(
      text: ref.read(settingsRepositoryProvider).current.serverUrl,
    );
  }

  @override
  void dispose() {
    _serverUrl.dispose();
    _gatePassword.dispose();
    _elevationToken.dispose();
    super.dispose();
  }

  Future<void> _saveSettings(AppSettings next) =>
      ref.read(settingsNotifierProvider.notifier).save(next);

  Future<void> _saveServer() async {
    await _saveSettings(
      ref
          .read(settingsNotifierProvider)
          .copyWith(serverUrl: _serverUrl.text.trim()),
    );
    if (!mounted) return;
    setState(() => _serverSaved = true);
  }

  Future<void> _unlock() async {
    if (_gateBusy) return;
    final password = _gatePassword.text;
    if (password.isEmpty) {
      setState(
        () => _gateStatus = (text: 'Enter your access code.', error: true),
      );
      return;
    }
    setState(() {
      _gateBusy = true;
      _gateStatus = null;
    });
    try {
      await ref.read(authControllerProvider).gate(password);
      if (!mounted) return;
      _gatePassword.clear();
      setState(() => _gateStatus = (text: 'Session unlocked.', error: false));
    } on ApiException catch (e) {
      if (!mounted) return;
      final message = e.isUnauthorized
          ? 'Wrong password.'
          : e.isNetwork
          ? 'Cannot reach the server.'
          : 'Unlock failed.';
      setState(() => _gateStatus = (text: message, error: true));
    } catch (_) {
      if (!mounted) return;
      setState(() => _gateStatus = (text: 'Unlock failed.', error: true));
    } finally {
      if (mounted) setState(() => _gateBusy = false);
    }
  }

  /// Asks Android for the assistant role (a Home long-press then opens
  /// Asuna's quick sheet), falling back to the system assistant settings.
  Future<void> _requestAssistantRole() async {
    final platform = ref.read(assistantPlatformProvider);
    if (!platform.isSupported) {
      setState(
        () => _assistantStatus = (
          text: 'Assistant integration is Android-only.',
          error: true,
        ),
      );
      return;
    }
    final held = await platform.requestAssistantRole();
    if (!mounted) return;
    setState(
      () => _assistantStatus = held
          ? (text: 'Asuna is the assistant.', error: false)
          : (text: 'Assistant role not granted yet.', error: true),
    );
  }

  Future<void> _elevate() async {
    if (_elevateBusy) return;
    final token = _elevationToken.text;
    if (token.isEmpty) {
      setState(
        () => _elevationStatus = (
          text: 'Enter the elevation token.',
          error: true,
        ),
      );
      return;
    }
    setState(() {
      _elevateBusy = true;
      _elevationStatus = null;
    });
    try {
      final accepted = await ref.read(authControllerProvider).elevate(token);
      if (!mounted) return;
      if (accepted) _elevationToken.clear();
      setState(
        () => _elevationStatus = accepted
            ? (text: 'Full Mode enabled.', error: false)
            : (text: 'Elevation rejected.', error: true),
      );
    } catch (_) {
      if (!mounted) return;
      setState(
        () => _elevationStatus = (text: 'Elevation failed.', error: true),
      );
    } finally {
      if (mounted) setState(() => _elevateBusy = false);
    }
  }

  Future<void> _selectTheme(AppThemeMode mode) => _saveSettings(
    ref.read(settingsNotifierProvider).copyWith(themeMode: mode),
  );

  Future<void> _toggleVoiceAutoplay() {
    final current = ref.read(settingsNotifierProvider);
    return _saveSettings(current.copyWith(ttsAutoplay: !current.ttsAutoplay));
  }

  Future<void> _toggleNotifications() async {
    final current = ref.read(settingsNotifierProvider);
    final enabled = !current.notificationsEnabled;
    await _saveSettings(current.copyWith(notificationsEnabled: enabled));
    if (!enabled) {
      // Withdraw the reminder notifications the platform still holds; the
      // reminders screen reschedules them when notifications come back on.
      await ref
          .read(notificationServiceProvider)
          .syncReminders(
            const ReminderBuckets(pending: [], missed: [], delivered: []),
          );
    }
  }

  Future<void> _clearCache() async {
    final confirmed = await showSaoWindow<bool>(
      context,
      title: 'Clear cache',
      onConfirm: () => Navigator.of(context).pop(true),
      onCancel: () => Navigator.of(context).pop(false),
      child: Text(
        'Delete cached history, reminders and drive listings? Queued messages are kept.',
        style: TextStyle(
          fontFamily: 'SAOUI',
          fontSize: 13,
          color: context.sao.text,
        ),
      ),
    );
    if (confirmed != true) return;
    await clearCache(ref.read(databaseProvider));
    if (!mounted) return;
    ref.invalidate(cacheInfoProvider);
    setState(() => _gateStatus = (text: 'Cache cleared.', error: false));
  }

  Future<void> _signOut() async {
    final confirmed = await showSaoWindow<bool>(
      context,
      title: 'Sign out',
      onConfirm: () => Navigator.of(context).pop(true),
      onCancel: () => Navigator.of(context).pop(false),
      child: Text(
        'Forget the session token on this device? Offline cache stays.',
        style: TextStyle(
          fontFamily: 'SAOUI',
          fontSize: 13,
          color: context.sao.text,
        ),
      ),
    );
    if (confirmed != true) return;
    await ref.read(authControllerProvider).signOut();
  }

  @override
  Widget build(BuildContext context) {
    final sao = context.sao;
    final settings = ref.watch(settingsNotifierProvider);
    final cache = ref.watch(cacheInfoProvider);

    return ColoredBox(
      color: sao.canvas,
      child: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(16),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 560),
              // Material-transparent so the TextFields keep working without
              // painting a surface, exactly like the gate screen.
              child: Material(
                type: MaterialType.transparency,
                child: SaoPanel(
                  padding: EdgeInsets.zero,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      _block('Server URL', [
                        Row(
                          children: [
                            Expanded(
                              child: _field(
                                key: 'settings-server-url',
                                controller: _serverUrl,
                                hint: 'http://127.0.0.1:8443',
                                onChanged: (_) {
                                  if (_serverSaved) {
                                    setState(() => _serverSaved = false);
                                  }
                                },
                              ),
                            ),
                            const SizedBox(width: 8),
                            RingIconButton(
                              key: const ValueKey('save-server'),
                              asset: 'assets/icons/settings.svg',
                              selected: _serverSaved,
                              size: 34,
                              onTap: _saveServer,
                            ),
                          ],
                        ),
                      ]),
                      const SaoDivider(),
                      _block('Gate password', [
                        _field(
                          key: 'settings-gate-password',
                          controller: _gatePassword,
                          hint: 'Password',
                          obscure: true,
                        ),
                        _actionRow(
                          key: 'unlock-now',
                          label: 'Unlock now',
                          onTap: _unlock,
                        ),
                        if (_gateStatus != null) _status(_gateStatus!),
                      ]),
                      const SaoDivider(),
                      _block('Elevation token', [
                        _field(
                          key: 'settings-elevation-token',
                          controller: _elevationToken,
                          hint: 'Elevation token',
                          obscure: true,
                        ),
                        _actionRow(
                          key: 'enable-full-mode',
                          label: 'Enable Full Mode',
                          onTap: _elevate,
                        ),
                        if (_elevationStatus != null)
                          _status(_elevationStatus!),
                      ]),
                      const SaoDivider(),
                      _block('Theme', [
                        for (final mode in AppThemeMode.values)
                          SaoSelectionRow(
                            key: ValueKey('theme-${mode.name}'),
                            label: switch (mode) {
                              AppThemeMode.system => 'System',
                              AppThemeMode.light => 'Light',
                              AppThemeMode.dark => 'Dark',
                            },
                            selected: settings.themeMode == mode,
                            onTap: () => _selectTheme(mode),
                          ),
                      ]),
                      const SaoDivider(),
                      _block('Voice and alerts', [
                        SaoSelectionRow(
                          key: const ValueKey('tts-autoplay'),
                          label: 'Voice autoplay',
                          trailing: _OnOff(settings.ttsAutoplay),
                          onTap: _toggleVoiceAutoplay,
                        ),
                        SaoSelectionRow(
                          key: const ValueKey('notifications'),
                          label: 'Notifications',
                          trailing: _OnOff(settings.notificationsEnabled),
                          onTap: _toggleNotifications,
                        ),
                      ]),
                      const SaoDivider(),
                      _block('Assistant', [
                        _actionRow(
                          key: 'set-assistant',
                          label: 'Set Asuna as the assistant',
                          onTap: _requestAssistantRole,
                        ),
                        _actionRow(
                          key: 'assistant-settings',
                          label: 'Open assistant settings',
                          onTap: () => ref
                              .read(assistantPlatformProvider)
                              .openAssistantSettings(),
                        ),
                        if (_assistantStatus != null) _status(_assistantStatus!),
                      ]),
                      const SaoDivider(),
                      const DaemonSettingsSection(),
                      const SaoDivider(),
                      _block('Cache', [
                        Text(
                          cache.when(
                            data: (info) =>
                                'History: ${info.historyDays} '
                                '${info.historyDays == 1 ? 'day' : 'days'}, '
                                'last sync ${_hhmm(info.lastSync)}',
                            loading: () => 'History: ...',
                            error: (_, _) => 'History: unavailable',
                          ),
                          key: const ValueKey('cache-info'),
                          style: TextStyle(
                            fontFamily: 'SAOUI',
                            fontSize: 12,
                            color: sao.muted,
                          ),
                        ),
                        _actionRow(
                          key: 'clear-cache',
                          label: 'Clear cache',
                          onTap: _clearCache,
                        ),
                      ]),
                      const SaoDivider(),
                      _block('Session', [
                        _actionRow(
                          key: 'sign-out',
                          label: 'Sign out',
                          onTap: _signOut,
                        ),
                      ]),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _block(String label, List<Widget> children) => Padding(
    padding: const EdgeInsets.all(12),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 8,
      children: [SaoSectionLabel(label), ...children],
    ),
  );

  Widget _field({
    required String key,
    required TextEditingController controller,
    required String hint,
    bool obscure = false,
    ValueChanged<String>? onChanged,
  }) {
    final sao = context.sao;
    return TextField(
      key: ValueKey(key),
      controller: controller,
      obscureText: obscure,
      onChanged: onChanged,
      style: TextStyle(fontFamily: 'SAOUI', fontSize: 14, color: sao.text),
      decoration: InputDecoration(hintText: hint),
    );
  }

  Widget _actionRow({
    required String key,
    required String label,
    required VoidCallback onTap,
  }) => SaoSelectionRow(key: ValueKey(key), label: label, onTap: onTap);

  Widget _status(({String text, bool error}) status) {
    final sao = context.sao;
    return Text(
      status.text,
      style: TextStyle(
        fontFamily: 'SAOUI',
        fontSize: 11,
        color: status.error ? sao.danger : sao.muted,
      ),
    );
  }

  /// `HH:MM` in local time, or `--:--` when nothing was ever synced.
  String _hhmm(DateTime? at) {
    if (at == null) return '--:--';
    final local = at.toLocal();
    final h = local.hour.toString().padLeft(2, '0');
    final m = local.minute.toString().padLeft(2, '0');
    return '$h:$m';
  }
}

/// Right-aligned `ON` / `OFF` state label of a toggle row.
class _OnOff extends StatelessWidget {
  const _OnOff(this.on);

  final bool on;

  @override
  Widget build(BuildContext context) {
    final sao = context.sao;
    return Text(
      on ? 'ON' : 'OFF',
      style: TextStyle(
        fontFamily: 'SAOUI',
        fontSize: 11,
        letterSpacing: 1,
        color: on ? sao.selection : sao.muted,
      ),
    );
  }
}
