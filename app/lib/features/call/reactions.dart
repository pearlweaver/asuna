import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:asuna/core/api/api_client.dart';
import 'package:asuna/core/api/endpoints.dart';
import 'package:asuna/core/providers.dart';

/// Reads the daemon's reaction tag vocabulary (`GET /api/reactions`).
///
/// The daemon owns the list (clips.py ALLOWED_TAGS), so the Reactions menu
/// asks instead of carrying a copy that could drift.
Future<List<String>> loadReactionTags(ApiClient api) async {
  final json = await api.getJson(Api.reactions);
  return [
    for (final tag in json['tags'] as List? ?? const [])
      if (tag is String) tag,
  ];
}

/// The reaction tags the daemon knows, for the call's Reactions menu.
final reactionTagsProvider = FutureProvider<List<String>>(
  (ref) => loadReactionTags(ref.watch(apiClientProvider)),
);
