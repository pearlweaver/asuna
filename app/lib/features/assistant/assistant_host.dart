import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:asuna/core/providers.dart';
import 'package:asuna/features/chat/chat_screen.dart';
import 'package:asuna/features/assistant/quick_sheet.dart';
import 'package:asuna/ui/layout/shell_controller.dart';

import 'assistant_platform.dart';
import 'assistant_providers.dart';

/// Opens the assistant quick sheet whenever Android launches it (assist,
/// "Ask Asuna" on a selection, share-to-Asuna).
///
/// Wraps the app's home so the sheet is one modal route above whatever is
/// open. Every launch carries the shell's current tier into the sheet; the
/// sheet itself never changes it.
class AssistantHost extends ConsumerStatefulWidget {
  const AssistantHost({super.key, required this.child});

  final Widget child;

  @override
  ConsumerState<AssistantHost> createState() => _AssistantHostState();
}

class _AssistantHostState extends ConsumerState<AssistantHost> {
  StreamSubscription<AssistantLaunch>? _subscription;
  bool _open = false;

  @override
  void initState() {
    super.initState();
    final platform = ref.read(assistantPlatformProvider);
    _subscription = platform.launches.listen(_show);
    unawaited(platform.initialLaunch().then((launch) {
      if (launch != null) _show(launch);
    }));
  }

  @override
  void dispose() {
    _subscription?.cancel();
    super.dispose();
  }

  /// Opens the sheet for [launch], unless one is already up (one sheet at a
  /// time: a second intent while it is open would stack modal routes).
  Future<void> _show(AssistantLaunch launch) async {
    if (_open || !mounted) return;
    _open = true;
    final controller = QuickSheetController(
      api: ref.read(apiClientProvider),
      recorder: ref.read(voiceRecorderProvider),
      platform: ref.read(assistantPlatformProvider),
      tier: ref.read(selectedTierProvider),
    );
    try {
      await showModalBottomSheet<void>(
        context: context,
        isScrollControlled: true,
        backgroundColor: Colors.transparent,
        builder: (context) => QuickSheet(
          controller: controller,
          initialText: launch.text,
          droppedImage: launch.droppedImage,
          canReturnText: launch.canReturnText,
        ),
      );
    } finally {
      controller.dispose();
      _open = false;
    }
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
