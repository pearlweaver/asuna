// The call entry's look: one panel for a whole call, collapsed to its
// summary line and expandable to the plain-text transcript - no per-turn
// bubbles, no outbox chip, no audio controls.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:asuna/features/chat/chat_message.dart';
import 'package:asuna/features/chat/widgets/message_panel.dart';
import 'package:asuna/ui/theme/sao_theme.dart';

ChatMessage _callMessage() => ChatMessage(
  id: 'call-1',
  role: MessageRole.assistant,
  text: '',
  tier: 1,
  at: DateTime(2026, 12, 21, 10, 5),
  call: CallEntry(
    callId: 'abc-1234',
    startedAt: DateTime(2026, 12, 21, 10, 5),
    endedAt: DateTime(2026, 12, 21, 10, 9, 30),
    lines: const [
      CallLine(role: MessageRole.user, text: 'hello'),
      CallLine(role: MessageRole.assistant, text: 'hi there'),
    ],
  ),
);

void main() {
  testWidgets('a call entry renders collapsed and expands to the transcript', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: Sao.dark,
        home: Scaffold(body: MessagePanel(_callMessage())),
      ),
    );

    expect(find.text('Voice call · 4 min · 10:05'), findsOneWidget);
    expect(find.text('You: hello'), findsNothing);
    expect(find.text('Asuna: hi there'), findsNothing);
    expect(find.byKey(const ValueKey('outbox-call-1')), findsNothing);

    await tester.tap(find.byKey(const ValueKey('call-entry-summary')));
    await tester.pumpAndSettle();

    expect(find.text('You: hello'), findsOneWidget);
    expect(find.text('Asuna: hi there'), findsOneWidget);
  });

  testWidgets('the long-press menu plays the user voice, never the reply clip', (
    tester,
  ) async {
    final played = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        theme: Sao.dark,
        home: Scaffold(
          body: MessagePanel(
            ChatMessage(
              id: 'a1',
              role: MessageRole.assistant,
              text: 'hi there',
              tier: 1,
              at: DateTime(2026, 12, 21, 10, 5),
              clipUrl: '/api/clip/12',
              voiceUrl: '/api/voice/user.wav',
            ),
            onPlayAudio: played.add,
          ),
        ),
      ),
    );

    await tester.longPress(find.byKey(const ValueKey('message-a1')));
    await tester.pumpAndSettle();

    expect(find.text('Play voice'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('message-play-voice')));
    await tester.pumpAndSettle();
    expect(played, ['/api/voice/user.wav']);
  });
}
