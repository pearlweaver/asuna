import 'package:flutter_test/flutter_test.dart';
import 'package:asuna/data/models/turn_outcome.dart';

void main() {
  test('plain text reply', () {
    final o = parseTurnOutcome({
      'text': 'hi',
      'tier': 1,
      'question_required': false,
      'image': null,
      'clip': null,
      'file': null,
    });
    expect(o, isA<TurnReply>());
    expect((o as TurnReply).text, 'hi');
  });
  test('question payload wins over confirm', () {
    final o = parseTurnOutcome({
      'question_required': true,
      'confirm_required': true,
      'request_id': 'que_1',
      'questions': [
        {
          'key': 'k',
          'question': 'Q?',
          'description': '',
          'multiple': false,
          'custom': true,
          'options': [
            {'label': 'A', 'description': 'a'},
          ],
        },
      ],
      'tier': 1,
    });
    expect(o, isA<TurnQuestion>());
    final q = o as TurnQuestion;
    expect(q.requestId, 'que_1');
    expect(q.questions.single.options.single.label, 'A');
  });
  test('permission payload', () {
    final o = parseTurnOutcome({
      'permission_required': true,
      'request_id': 'per_1',
      'permission': 'bash',
      'patterns': ['rm'],
      'command': 'rm -rf build',
      'directories': ['/home/x'],
      'tier': 2,
    });
    expect(o, isA<TurnPermission>());
    expect((o as TurnPermission).command, 'rm -rf build');
  });
  test('permission wins over question and confirm', () {
    final o = parseTurnOutcome({
      'permission_required': true,
      'question_required': true,
      'confirm_required': true,
      'request_id': 'per_1',
      'permission': 'bash',
      'patterns': <String>[],
      'directories': <String>[],
      'tier': 2,
    });
    expect(o, isA<TurnPermission>());
  });
  test('confirm, interrupted and voice replies', () {
    expect(
      parseTurnOutcome({
        'text': 'sure?',
        'confirm_required': true,
        'action': 'lock',
      }),
      isA<TurnConfirm>(),
    );
    expect(
      parseTurnOutcome({'text': 'stopped', 'tier': 1, 'interrupted': true}),
      isA<TurnInterrupted>(),
    );
    final v = parseTurnOutcome({
      'transcript': 'hey',
      'text': 'hello',
      'voice': '/api/voice/x.webm',
      'clip': '/api/clip/12',
      'confirm_required': false,
      'action': null,
      'tier': 1,
      'image': null,
      'file': null,
    });
    expect((v as TurnReply).transcript, 'hey');
    expect(v.voiceUrl, '/api/voice/x.webm');
    expect(v.clip, '/api/clip/12');
  });
  test('the blank voice payload is its own outcome, not an empty reply', () {
    final o = parseTurnOutcome({
      'transcript': '',
      'text': null,
      'clip': null,
      'voice': null,
      'tier': 1,
      'blank': true,
    });
    expect(o, isA<TurnBlank>());
    expect(o, isNot(isA<TurnReply>()));
  });
  test('a payload without blank is still a reply', () {
    expect(
      parseTurnOutcome({'text': '', 'tier': 1, 'blank': false}),
      isA<TurnReply>(),
    );
  });
}
