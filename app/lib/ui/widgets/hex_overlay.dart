import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';

import '../theme/sao_theme.dart';

/// Locked/unavailable state overlay (e.g. Tier 2 without elevation).
///
/// While [locked] is true the whole subtree is wrapped in an
/// [AbsorbPointer] so taps never reach [child], and the hex sheet from
/// `assets/icons/hex_locked.svg` plus the optional [message] are stacked on
/// top. When unlocked it is a pure passthrough: no overlay, no absorption.
class HexStateOverlay extends StatelessWidget {
  const HexStateOverlay({
    super.key,
    required this.locked,
    required this.child,
    this.message,
  });

  final bool locked;
  final Widget child;
  final String? message;

  @override
  Widget build(BuildContext context) {
    final sao = context.sao;
    final textTheme = Theme.of(context).textTheme;

    return AbsorbPointer(
      absorbing: locked,
      child: Stack(
        alignment: Alignment.center,
        children: [
          child,
          if (locked) ...[
            Positioned.fill(
              child: IgnorePointer(
                child: SvgPicture.asset(
                  'assets/icons/hex_locked.svg',
                  fit: BoxFit.contain,
                ),
              ),
            ),
            if (message != null)
              Positioned.fill(
                child: IgnorePointer(
                  child: Center(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Text(
                        message!.toUpperCase(),
                        textAlign: TextAlign.center,
                        style: textTheme.titleMedium?.copyWith(
                          fontFamily: 'SAOUIWelcome',
                          fontSize: 18,
                          letterSpacing: 2,
                          color: sao.text,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ],
      ),
    );
  }
}
