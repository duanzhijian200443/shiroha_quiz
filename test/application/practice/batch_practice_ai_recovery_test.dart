import 'package:uuid/uuid.dart';
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shiroha_quiz/application/practice/batch_practice.dart';
import 'package:shiroha_quiz/application/practice/batch_practice_judgement.dart';
import 'package:shiroha_quiz/application/practice/immediate_practice.dart';
import 'package:shiroha_quiz/core/database/database_helper.dart';
import 'package:shiroha_quiz/data/repositories/batch_practice_repository.dart';
import 'package:shiroha_quiz/data/repositories/exact_question_materializer.dart';
import 'package:shiroha_quiz/domain/attempt/answer_attempt.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _bank = 'Batch AI fixture';
const _correct = (verdict: PracticeVerdict.correct, feedback: 'accepted');
const _partial =
    (verdict: PracticeVerdict.partial, feedback: 'review this answer');
const _wrong =
    (verdict: PracticeVerdict.incorrect, feedback: 'check the details');

typedef _Judge = Future<Map<String, PracticeJudgement>> Function(
    List<BatchPracticeInput>);

BatchPracticeItem _question(BatchPracticeSession session, String questionId) =>
    session.items.singleWhere((item) => item.questionId == questionId);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final helper = DatabaseHelper.instance;
  late Directory temp;
  late Map<String, int> questions;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfiNoIsolate;
  });
  setUp(() async {
    await DatabaseHelper.resetRuntimeProfileForTesting();
    temp = await Directory.systemTemp.createTemp('batch_ai_recovery_');
    DatabaseHelper.configureRuntimeProfile(DatabaseRuntimeProfile.explicitFile,
        databasePath: temp.path);
    questions = {};
  });
  tearDown(() async {
    await DatabaseHelper.resetRuntimeProfileForTesting();
    await temp.delete(recursive: true);
  });

  BatchPracticeCommand command(_Judge judge,
          {PracticeStrategy strategy = PracticeStrategy.smart}) =>
      BatchPracticeCommand(
        ticketFactory: const Uuid().v4,
        store: BatchPracticeRepository(helper.database),
        selectQuestions: (_, __) async => materializeExactQuestions(
                await helper.database, questions.keys.toList(),
                maxIds: 40)
            .then(batchPracticeCandidates),
        preferences: () async => (strategy: strategy, manualRating: false),
        judgeBatch: judge,
      );

  Future<BatchPracticeSession> submit(
      BatchPracticeCommand app, Map<String, int> types,
      {Map<String, String> answers = const {}}) async {
    questions = types;
    final db = await helper.database;
    for (final entry in types.entries) {
      await db.insert('questions', {
        'id': entry.key,
        'bank_name': _bank,
        'type': entry.value,
        'content': 'Question ${entry.key}',
        'options': entry.value == 0 ? '["first","second"]' : '[]',
        'standard_answer': entry.value == 0 ? 'A' : 'Reference ${entry.key}',
        'created_at': 100,
      });
    }
    var session = await app.open(_bank, null);
    for (final item in session.items) {
      final payload = switch (types[item.questionId]) {
        0 => AnswerAttemptPayload.legacyChoice(labels: ['A']),
        2 => AnswerAttemptPayload.text(text: 'Reference ${item.questionId}'),
        _ => AnswerAttemptPayload.text(
            text: answers[item.questionId] ?? 'My response ${item.questionId}'),
      };
      session = await app.edit(session, item.id, payload);
    }
    return app.freeze(session);
  }

  test(
      'successful and partial short answers survive reopen; explicit retry only sends the missing ID',
      () async {
    final calls = <List<BatchPracticeInput>>[];
    final app = command((inputs) async {
      calls.add(inputs);
      return {
        for (final item in inputs.reversed)
          if (item.answer != 'My response s1')
            item.itemId: item.answer == 'My response s0' ? _partial : _correct
      };
    });
    final session = await submit(
        app, {'choice': 0, 'fill': 2, for (var i = 0; i < 8; i++) 's$i': 3});
    expect(calls, isEmpty);
    expect(_question(session, 'choice').original, PracticeVerdict.correct);
    expect(_question(session, 'fill').original, PracticeVerdict.correct);
    final reviewed = await app.judgeAi(session, retry: false);
    expect(calls.length, greaterThan(1));
    final essays = session.items.where((i) => questions[i.questionId] == 3);
    expect(
        calls.expand((batch) => batch),
        orderedEquals([
          for (final item in essays)
            (
              itemId: item.id,
              question: 'Question ${item.questionId}',
              standardAnswer: 'Reference ${item.questionId}',
              answer: 'My response ${item.questionId}'
            )
        ]));
    expect(_question(reviewed, 's0').original, PracticeVerdict.partial);
    expect(_question(reviewed, 's0').finalCorrect, isNull);
    expect(_question(reviewed, 's1').aiState, BatchAiState.failed);
    expect(_question(reviewed, 's1').finalCorrect, isNull);
    final retriedCalls = <List<String>>[];
    await helper.close();
    final again = command((inputs) async {
      retriedCalls.add([for (final item in inputs) item.itemId]);
      return {for (final item in inputs) item.itemId: _wrong};
    });
    final saved = await again.open(_bank, null);
    await again.judgeAi(saved, retry: false);
    expect(retriedCalls, isEmpty);
    final retried = await again.judgeAi(saved, retry: true);
    expect(retriedCalls, [
      [_question(saved, 's1').id]
    ]);
    expect(_question(retried, 's1').finalCorrect, isFalse);
    expect(_question(retried, 's0').original, PracticeVerdict.partial);
    expect(_question(retried, 's7').feedback, _correct.feedback);
    expect(await (await helper.database).query('answer_attempts'), isEmpty);
  });

  test(
      'over-budget frozen items can only be self-reviewed, including legacy failure after restart',
      () async {
    final sent = <List<String>>[];
    final app = command((inputs) async {
      sent.add(inputs.map((i) => i.answer).toList());
      return sent.length == 1 ? {} : {inputs.single.itemId: _correct};
    });
    final session =
        await submit(app, {'big': 3, 'short': 3}, answers: {'big': '汉' * 3000});
    final big = _question(session, 'big');
    expect(big.aiState, BatchAiState.none);
    expect(big.exceedsAiBudget, isTrue);
    final first = await app.judgeAi(session, retry: false);
    expect(sent, [
      ['My response short']
    ]);
    expect(_question(first, 'short').retryableAi, isTrue);
    final db = await helper.database;
    // A v38 backup made before oversized inputs were directed to self-review.
    await db.update(
        'batch_practice_items', {'ai_state': 'failed', 'original': 'failed'},
        where: 'id=?', whereArgs: [big.id]);
    await helper.close();
    final restored = command((inputs) async {
      sent.add(inputs.map((i) => i.answer).toList());
      return {inputs.single.itemId: _correct};
    });
    var s = await restored.open(_bank, null);
    expect(_question(s, 'big').retryableAi, isFalse);
    s = await restored.judgeAi(s, retry: true);
    expect(sent, [
      ['My response short'],
      ['My response short']
    ]);
    expect(s.readyToConfirm, isFalse);
    final revision = s.revision;
    s = await restored.judgeAi(s, retry: true);
    expect(s.revision, revision);
    expect(sent, hasLength(2));
    s = await restored.decide(s, big.id, true);
    await restored.confirm(s);
    expect(
        await (await helper.database).query('answer_attempts'), hasLength(2));
  });

  test('a persisted sending claim survives a database reopen without replay',
      () async {
    final calls = <String>[];
    Future<Map<String, PracticeJudgement>> judge(
        List<BatchPracticeInput> items) async {
      calls.addAll(items.map((i) => i.itemId));
      return {for (final item in items) item.itemId: _correct};
    }

    final app = command(judge);
    final session = await submit(app, {'short': 3});
    final id = session.items.single.id;
    const ticket = '76fcf5ad-5787-4210-a08b-2a6aef5c4e44';
    // Crash boundary after dispatch was claimed, before any result was saved.
    await BatchPracticeRepository(helper.database)
        .claim(session, [id], ticket, retry: false);
    await helper.close();
    final restored = command(judge);
    final resumed = await restored.open(_bank, null);
    expect(resumed.items.single.aiState, BatchAiState.sending);
    expect(resumed.items.single.ticket, ticket);
    await restored.judgeAi(resumed, retry: false);
    expect(calls, isEmpty);
    final retried = await restored.judgeAi(resumed, retry: true);
    expect(calls, [id]);
    expect(retried.items.single.original, PracticeVerdict.correct);
    expect(retried.items.single.ticket, isNull);
  });

  test(
      'late response has no authority over either manual judgement or a newer request',
      () async {
    final entered = Completer<List<BatchPracticeInput>>();
    final delayed = Completer<Map<String, PracticeJudgement>>();
    final first = command((items) {
      entered.complete(items);
      return delayed.future;
    });
    final session = await submit(first, {'manual': 3, 'retry': 3});
    final oldResult = first.judgeAi(session, retry: false);
    final submitted = await entered.future.timeout(const Duration(seconds: 5));
    final manual = _question(session, 'manual').id;
    final retry = _question(session, 'retry').id;
    final calls = <List<String>>[];
    final second = command((items) async {
      calls.add(items.map((item) => item.itemId).toList());
      return {for (final item in items) item.itemId: _correct};
    });
    var changed = await second.open(_bank, null);
    changed = await second.decide(changed, manual, true);
    changed = await second.judgeAi(changed, retry: true);
    expect(calls, [
      [retry]
    ]);
    delayed.complete({for (final item in submitted) item.itemId: _wrong});
    await oldResult;
    final finalState = await second.open(_bank, null);
    expect(finalState.revision, changed.revision);
    expect(_question(finalState, 'manual').original, PracticeVerdict.none);
    expect(_question(finalState, 'manual').finalCorrect, isTrue);
    expect(_question(finalState, 'retry').original, PracticeVerdict.correct);
    expect(_question(finalState, 'retry').feedback, _correct.feedback);
    expect(await (await helper.database).query('review_logs'), isEmpty);
  });

  for (final strategy in [PracticeStrategy.mixed, PracticeStrategy.self]) {
    test('${strategy.name} reaches batch confirmation with zero model calls',
        () async {
      var calls = 0;
      final app = command((_) async {
        calls++;
        return {};
      }, strategy: strategy);
      var session = await submit(app, {'choice': 0, 'fill': 2, 'short': 3});
      expect(
          session.items.every((i) => i.aiState == BatchAiState.none), isTrue);
      if (strategy == PracticeStrategy.self) {
        expect(session.items.every((i) => i.finalCorrect == null), isTrue);
      } else {
        expect(_question(session, 'choice').finalCorrect, isTrue);
        expect(_question(session, 'fill').finalCorrect, isTrue);
        expect(_question(session, 'short').finalCorrect, isNull);
      }
      await expectLater(app.judgeAi(session, retry: true), throwsStateError);
      for (final item in session.items.where((i) => i.finalCorrect == null)) {
        session = await app.decide(session, item.id, true);
      }
      expect((await app.confirm(session)).phase, BatchPracticePhase.completed);
      expect(calls, 0);
    });
  }
}
