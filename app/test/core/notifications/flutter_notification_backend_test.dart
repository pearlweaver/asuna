// What the platform backend attaches to each notification: the inline reply
// action on reply notifications only, never on reminders or prompts.
import 'package:flutter_test/flutter_test.dart';
import 'package:asuna/core/notifications/flutter_notification_backend.dart';
import 'package:asuna/core/notifications/notification_backend.dart';

void main() {
  test('a reply notification carries the inline reply action', () {
    final details = FlutterNotificationBackend.detailsFor('reply:2');
    final actions = details.android?.actions ?? const [];
    expect(actions, hasLength(1));
    expect(actions.single.id, replyActionId);
    expect(actions.single.inputs, isNotEmpty);
    expect(actions.single.showsUserInterface, isFalse);
  });

  test('reminder notifications get no reply action', () {
    final details = FlutterNotificationBackend.detailsFor('reminder:ab');
    expect(details.android?.actions ?? const [], isEmpty);
  });

  test('plain notifications get no reply action', () {
    expect(
      FlutterNotificationBackend.detailsFor(null).android?.actions ?? const [],
      isEmpty,
    );
  });
}
