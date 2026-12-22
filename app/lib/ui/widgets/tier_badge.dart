import 'package:flutter/material.dart';

import 'package:perla/ui/theme/sao_theme.dart';

/// The `T1` / `T2` tier marker shown in the shell chrome.
class TierBadge extends StatelessWidget {
  const TierBadge({super.key, required this.tier});

  final int tier;

  @override
  Widget build(BuildContext context) {
    final sao = context.sao;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
      decoration: BoxDecoration(border: Border.all(color: sao.selection)),
      child: Text(
        'T$tier',
        style: TextStyle(
          fontFamily: 'SAOUI',
          fontSize: 9,
          letterSpacing: 1,
          // Amber as text needs the readable variant on light surfaces.
          color: sao.selectionText,
        ),
      ),
    );
  }
}
