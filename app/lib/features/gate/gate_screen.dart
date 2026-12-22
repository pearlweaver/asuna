import 'package:flutter/material.dart';

import 'package:perla/core/api/api_exception.dart';
import 'package:perla/core/audio/sfx.dart';
import 'package:perla/core/auth/auth_controller.dart';
import 'package:perla/core/settings/settings_repository.dart';
import 'package:perla/ui/theme/sao_theme.dart';
import 'package:perla/ui/widgets/ring_icon.dart';
import 'package:perla/ui/widgets/sao_window.dart';
import 'package:perla/ui/widgets/tech_circle.dart';

/// The Link Start gate: the password window shown when the daemon needs a
/// session token and no device-local one exists.
///
/// It only renders the form around [AuthController]: the shell decides when
/// the gate is visible from `AuthController.state.gateVisible`, so a
/// successful unlock needs no navigation here.
class GateScreen extends StatefulWidget {
  const GateScreen({
    super.key,
    required this.auth,
    required this.settings,
    this.onOpenSettings,
  });

  final AuthController auth;
  final SettingsRepository settings;

  /// Opens the settings screen; when null the affordance is hidden.
  final VoidCallback? onOpenSettings;

  @override
  State<GateScreen> createState() => _GateScreenState();
}

class _GateScreenState extends State<GateScreen>
    with SingleTickerProviderStateMixin {
  late final AnimationController _rotation;
  final TextEditingController _password = TextEditingController();
  String? _error;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _rotation = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 24),
    )..repeat();
  }

  @override
  void dispose() {
    _rotation.dispose();
    _password.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_busy) return;
    final password = _password.text;
    if (password.isEmpty) {
      setState(() => _error = 'Enter your access code.');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.auth.gate(password);
      if (!mounted) return;
      _password.clear();
    } on ApiException catch (e) {
      if (!mounted) return;
      final String message;
      if (e.isUnauthorized) {
        message = 'Wrong password.';
      } else if (e.isNetwork) {
        message = 'Cannot reach the server.';
      } else {
        message = 'Unlock failed.';
      }
      setState(() => _error = message);
    } catch (_) {
      if (!mounted) return;
      setState(() => _error = 'Unlock failed.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final sao = context.sao;
    final serverMissing = widget.settings.current.serverUrl.isEmpty;

    return ColoredBox(
      color: sao.canvas,
      child: SafeArea(
        child: Stack(
          alignment: Alignment.center,
          children: [
            Opacity(
              opacity: 0.4,
              child: TechCircle(rotation: _rotation, size: 520),
            ),
            LayoutBuilder(
              builder: (context, constraints) => SingleChildScrollView(
                padding: const EdgeInsets.all(24),
                child: ConstrainedBox(
                  constraints: BoxConstraints(
                    // Keeps the card vertically centred when it fits, and
                    // scrollable instead of overflowing when the soft keyboard
                    // shrinks the viewport.
                    minHeight: (constraints.maxHeight - 48).clamp(
                      0,
                      double.infinity,
                    ),
                  ),
                  child: Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 420),
                      // Material-transparent so the TextField keeps working without
                      // painting a surface, exactly like showSaoWindow does.
                      child: Material(
                        type: MaterialType.transparency,
                        child: SaoWindow(
                          title: 'LINK START',
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Text(
                                'ENTER ACCESS CODE',
                                textAlign: TextAlign.center,
                                style: TextStyle(
                                  fontFamily: 'SAOUI',
                                  fontSize: 11,
                                  letterSpacing: 2,
                                  color: sao.muted,
                                ),
                              ),
                              const SizedBox(height: 12),
                              TextField(
                                key: const ValueKey('gate-password'),
                                controller: _password,
                                obscureText: true,
                                enabled: !_busy,
                                onSubmitted: (_) => _submit(),
                                style: TextStyle(
                                  fontFamily: 'SAOUI',
                                  fontSize: 14,
                                  color: sao.text,
                                ),
                                decoration: const InputDecoration(
                                  hintText: 'Password',
                                ),
                              ),
                              if (_error != null) ...[
                                const SizedBox(height: 8),
                                Text(
                                  _error!,
                                  key: const ValueKey('gate-error'),
                                  textAlign: TextAlign.center,
                                  style: TextStyle(
                                    fontFamily: 'SAOUI',
                                    fontSize: 12,
                                    color: sao.danger,
                                  ),
                                ),
                              ],
                              const SizedBox(height: 14),
                              _UnlockButton(busy: _busy, onTap: _submit),
                              if (widget.onOpenSettings != null) ...[
                                const SizedBox(height: 14),
                                Row(
                                  mainAxisAlignment: MainAxisAlignment.center,
                                  spacing: 10,
                                  children: [
                                    if (serverMissing)
                                      Text(
                                        'SERVER NOT CONFIGURED',
                                        style: TextStyle(
                                          fontFamily: 'SAOUI',
                                          fontSize: 10,
                                          letterSpacing: 1,
                                          color: sao.muted,
                                        ),
                                      ),
                                    RingIconButton(
                                      key: const ValueKey('gate-settings'),
                                      asset: 'assets/icons/settings.svg',
                                      selected: false,
                                      onTap: widget.onOpenSettings,
                                      size: 34,
                                    ),
                                  ],
                                ),
                              ],
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// The amber-bordered unlock action.
///
/// A plain [GestureDetector] by design: the theme disables ink splashes and
/// the screen must not rely on the Material button machinery.
class _UnlockButton extends StatelessWidget {
  const _UnlockButton({required this.busy, required this.onTap});

  final bool busy;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final sao = context.sao;
    final color = busy ? sao.muted : sao.selection;
    final textColor = busy ? sao.muted : sao.selectionText;
    return GestureDetector(
      key: const ValueKey('gate-submit'),
      onTap: withClick(busy ? null : onTap),
      behavior: HitTestBehavior.opaque,
      child: Container(
        height: 42,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.10),
          border: Border.all(color: color),
        ),
        child: Text(
          busy ? 'CONNECTING' : 'UNLOCK',
          style: TextStyle(
            fontFamily: 'SAOUI',
            fontSize: 14,
            letterSpacing: 3,
            color: textColor,
          ),
        ),
      ),
    );
  }
}
