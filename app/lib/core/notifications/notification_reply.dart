import 'dart:async';
import 'dart:io';
import 'dart:ui' show DartPluginRegistrant;

import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'package:asuna/core/api/api_client.dart';
import 'package:asuna/core/api/endpoints.dart';
import 'package:asuna/core/auth/token_store.dart';
import 'package:asuna/core/notifications/notification_backend.dart';
import 'package:asuna/core/settings/settings_repository.dart';
import 'package:asuna/data/db/app_database.dart';

/// Sends the text typed into a notification's inline reply to its tier.
///
/// Plugin-free on purpose so it is unit tested: the background entry point
/// below only assembles the dependencies (database, token, Dio) and hands them
/// here. Anything that is not the reply action, or an empty reply, is ignored
/// - the user may have dismissed the notification instead.
Future<void> sendNotificationReply({
  required ApiClient api,
  required String? actionId,
  required String? input,
  required int tier,
}) async {
  if (actionId != replyActionId) return;
  final text = (input ?? '').trim();
  if (text.isEmpty) return;
  await api.postJson(
    Api.text,
    body: {'message': text, 'tier': tier},
    receiveTimeout: ApiClient.turnTimeout,
  );
}

/// The tier out of a reply notification's payload (`reply:<tier>`).
///
/// Falls back to Tier 1 for a missing or malformed payload: a reply must still
/// reach a conversation, and Tier 1 is the daemon's default session.
int replyTierFromPayload(String? payload) {
  if (payload == null || !payload.startsWith(replyPayloadPrefix)) return 1;
  final tier = int.tryParse(payload.substring(replyPayloadPrefix.length));
  if (tier != null && (tier == 1 || tier == 2)) return tier;
  return 1;
}

/// The background isolate's entry point for notification actions.
///
/// `flutter_local_notifications` starts this in a fresh isolate (the app may
/// not be running), so it must be top-level and annotated, and it must bring
/// up the plugin registrant before touching path_provider or secure storage.
@pragma('vm:entry-point')
void notificationTapBackground(NotificationResponse response) {
  // Binding first: the plugins this handler needs (path provider, secure
  // storage, drift's sqlite) are registered per isolate.
  DartPluginRegistrant.ensureInitialized();
  unawaited(_handleNotificationAction(response));
}

/// Reads the app's own state and sends the reply; best effort.
///
/// A failure cannot be shown to the user from here (there is no UI in this
/// isolate), so it is only debug-printed; the notification is already gone by
/// then and the message stays in the chat's outbox only if it was sent.
Future<void> _handleNotificationAction(NotificationResponse response) async {
  if (response.actionId != replyActionId) return;
  AppDatabase? database;
  try {
    final support = await getApplicationSupportDirectory();
    database = AppDatabase(
      NativeDatabase(File(p.join(support.path, 'asuna.sqlite'))),
    );
    final settings = SettingsRepository(kv: database.kvDao);
    await settings.load();
    final token = await SecureTokenStore().read();
    final dio = Dio(BaseOptions(baseUrl: settings.current.serverUrl));
    final api = ApiClient(dio: dio, tokenProvider: () async => token);
    await sendNotificationReply(
      api: api,
      actionId: response.actionId,
      input: response.input,
      tier: replyTierFromPayload(response.payload),
    );
  } catch (error) {
    debugPrint('[notifications] background reply failed: $error');
  } finally {
    await database?.close();
  }
}
