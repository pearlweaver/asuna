import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'assistant_platform.dart';

/// The Android assistant surfaces (a no-op on Linux).
///
/// Tests override it with a fake so the quick sheet never touches a channel.
final assistantPlatformProvider = Provider<AssistantPlatform>(
  (ref) => createAssistantPlatform(isAndroid: Platform.isAndroid),
);
