import 'package:flutter/material.dart';

import '../theme/sao_theme.dart';

/// Small uppercase section heading, e.g. "INVENTORY".
class SaoSectionLabel extends StatelessWidget {
  const SaoSectionLabel(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) {
    return Text(
      text.toUpperCase(),
      style: Theme.of(context).textTheme.labelSmall?.copyWith(
            color: context.sao.muted,
            letterSpacing: 0.6,
          ),
    );
  }
}

/// A single hairline rule.
class SaoDivider extends StatelessWidget {
  const SaoDivider({super.key});

  @override
  Widget build(BuildContext context) {
    return Divider(height: 1, thickness: 1, color: context.sao.hairline);
  }
}
