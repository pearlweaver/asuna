import 'package:flutter/material.dart';

import 'package:asuna/ui/theme/sao_theme.dart';

import 'call_overlay_layout.dart';

/// Boots the floating call bubble.
///
/// Runs in the second Flutter engine `flutter_overlay_window` creates, not in
/// the app's main isolate: it has no providers, no API client and no call
/// state of its own. Everything it shows arrives over the isolate-port
/// channel; everything the user presses goes back the same way. `main.dart`
/// exposes this as the `overlayMain` entry point the plugin starts.
void runCallOverlayApp() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const CallOverlayApp());
}

/// The bubble's root: SAO theming over a transparent surface (the Android
/// window behind it is translucent).
class CallOverlayApp extends StatelessWidget {
  const CallOverlayApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: Sao.dark,
      home: const ColoredBox(
        color: Color(0x00000000),
        child: CallOverlayHead(),
      ),
    );
  }
}

/// Asuna's circular chat head: her profile picture in a ring.
///
/// The ring's colour and pulse are the call status at a glance (amber
/// listening, blue thinking/speaking, red muted/error); the full bubble adds
/// the reply and controls around it.
class CallOverlayHead extends StatelessWidget {
  const CallOverlayHead({super.key});

  @override
  Widget build(BuildContext context) {
    final sao = context.sao;
    return Center(
      child: Container(
        key: const ValueKey('call-overlay-head'),
        width: CallOverlayLayout.headSize,
        height: CallOverlayLayout.headSize,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          border: Border.all(color: sao.selection, width: 2),
          boxShadow: [BoxShadow(color: sao.glow, blurRadius: 12)],
        ),
        clipBehavior: Clip.antiAlias,
        child: Image.asset(
          'assets/icons/asuna_avatar.png',
          fit: BoxFit.cover,
        ),
      ),
    );
  }
}
