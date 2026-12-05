import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shiroha_quiz/application/practice/batch_practice.dart';
import 'package:shiroha_quiz/application/practice/immediate_practice.dart';
import 'package:shiroha_quiz/application/practice/practice_origin.dart';
import 'package:shiroha_quiz/core/database/database_helper.dart';
import 'package:shiroha_quiz/data/repositories/batch_practice_backup_validator.dart';
import 'package:shiroha_quiz/data/repositories/batch_practice_repository.dart';
import 'package:shiroha_quiz/data/repositories/exact_question_materializer.dart';
import 'package:shiroha_quiz/domain/attempt/answer_attempt.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Database db;
  late Directory temp;
  late BatchPracticeRepository repo;
  final helper = DatabaseHelper.instance;
  const prefs = (strategy: PracticeStrategy.smart, manualRating: false);
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfiNoIsolate;
  });
  setUp(() async {
    await DatabaseHelper.resetRuntimeProfileForTesting();
    temp = await Directory.systemTemp.createTemp('formal-practice-storage-');
    db = await helper.openPathForTesting(p.join(temp.path, 'formal.db'));
    repo = BatchPracticeRepository(Future.value(db));
  });
  tearDown(() async {
    if (db.isOpen) await db.close();
    await DatabaseHelper.resetRuntimeProfileForTesting();
    await temp.delete(recursive: true);
  });
  Future<List<BatchPracticeCandidate>> seed(int count) async {
    final ids = [for (var i = 0; i < count; i++) 'q-$i'];
    for (var i = 0; i < count; i++) {
      await db.insert('questions', {
        'id': ids[i],
        'bank_name': i.isEven ? 'Bank' : 'Other',
        'type': 2,
        'content': 'Synthetic $i',
        'standard_answer': '2',
        'created_at': 100,
      });
      await db.insert('review_states', {'question_id': ids[i]});
    }
    return [
      for (var offset = 0; offset < ids.length; offset += 64)
        ...batchPracticeCandidates(await materializeExactQuestions(
            db, ids.skip(offset).take(64).toList(),
            maxIds: 64)),
    ];
  }

  Future<BatchPracticeSession> answer(BatchPracticeSession session,
      {bool correct = true}) async {
    final item = session.items[session.currentIndex];
    session = await repo.edit(
        session, item.id, AnswerAttemptPayload.text(text: 'Synthetic answer'));
    return repo.revealItem(session, item.id, (
      verdict: correct ? PracticeVerdict.correct : PracticeVerdict.incorrect,
      feedback: 'Synthetic feedback'
    ));
  }

  test('exact mixed-bank list survives beyond 40 positions without reselection',
      () async {
    final candidates = (await seed(85)).reversed.toList();
    final origin = PracticeOrigin.categoryReview('["uncategorized"]');
    var session = await repo.startFormal(
        origin, 'Category', candidates, prefs, PracticeMode.batch);
    expect(session.items.map((i) => i.questionId),
        candidates.map((q) => q.storageId));
    session = await repo.move(session, 84);
    session = await repo.edit(
        session, session.items.last.id, AnswerAttemptPayload.text(text: '2'));
    final reopened =
        (await repo.findUnfinished(origin, PracticeMode.immediate))!;
    expect(reopened.id, session.id);
    expect(reopened.mode, PracticeMode.batch);
    expect(reopened.currentIndex, 84);
    expect(reopened.items.last.payload, session.items.last.payload);
    expect(
        await repo.findUnfinished(
            PracticeOrigin.ordinary('Bank', 'mixed'), PracticeMode.batch),
        isNull);
    session = await repo.freeze(reopened);
    session = await repo.confirm(session);
    expect(session.items, hasLength(85));
    expect(
        (await db.query('answer_attempts')).single['session_kind'], 'normal');
    await validateBatchPracticeData(db);
  });

  for (final (origin, kind) in [
    (PracticeOrigin.plan('Bank', 'plan'), AnswerAttemptSessionKind.focused),
    (PracticeOrigin.bank('Bank', null), AnswerAttemptSessionKind.normal),
  ]) {
    test('${kind.name} batch confirmation retains persisted attribution',
        () async {
      var session = await repo.startFormal(
          origin, 'Bank', await seed(1), prefs, PracticeMode.batch);
      final itemId = session.items.single.id;
      session = await repo.edit(
          session, itemId, AnswerAttemptPayload.text(text: '2'));
      session = await repo.freeze(session);
      repo = BatchPracticeRepository(Future.value(db));
      session = (await repo.loadById(session.id))!;
      expect(session.origin!.key, origin.key);
      session = await repo.confirm(session);
      expect(session.phase, BatchPracticePhase.completed);
      final attempt = (await db.query('answer_attempts')).single;
      expect(attempt['attempt_id'], itemId);
      expect(attempt['session_kind'], kind.dbValue);
      expect((await db.query('practice_confirmations')).single['attempt_id'],
          itemId);
      expect(await db.query('review_logs'), hasLength(1));
      await validateBatchPracticeData(db);
    });
  }

  test('immediate Again appends unique identity and replay never appends twice',
      () async {
    final candidates = await seed(2);
    final origin = PracticeOrigin.ordinary('Bank', 'mixed');
    var session = await repo.startFormal(
        origin, 'Bank', candidates, prefs, PracticeMode.immediate);
    final firstId = session.items.first.id;
    session = await repo.edit(
        session, firstId, AnswerAttemptPayload.text(text: 'draft'));
    await expectLater(repo.decide(session, firstId, true),
        throwsA(isA<BatchPracticeConflict>()));
    session = await answer(session, correct: false);
    final beforeConfirm = session;
    session = await repo.confirmItem(session, firstId, false, 1);
    expect(session.items, hasLength(3));
    expect(session.items.last.questionId, candidates.first.storageId);
    expect(session.items.last.id, isNot(firstId));
    expect(session.currentIndex, 1);
    expect(session.items.first.settled, isTrue);
    await expectLater(repo.decide(session, firstId, true),
        throwsA(isA<BatchPracticeConflict>()));
    session = await repo.move(session, 0);
    expect(session.items.first.view, isNotNull);
    session = await repo.move(session, 1);
    expect((await repo.confirmItem(beforeConfirm, firstId, false, 1)).revision,
        session.revision);
    expect(await db.query('answer_attempts'), hasLength(1));
    await validateBatchPracticeData(db);
    await expectLater(
        repo.edit(
            session, firstId, AnswerAttemptPayload.text(text: 'cannot change')),
        throwsStateError);
    session = await repo.skipItem(session, session.items[1].id);
    expect(session.currentIndex, 2);
    session = await answer(session);
    session = await repo.confirmItem(session, session.items[2].id, true, 1);
    expect(session.items, hasLength(4)); // Manual Again on a correct answer.
    expect(session.currentIndex, 3);
    session = await answer(session);
    session = await repo.confirmItem(session, session.items.last.id, true, 3);
    expect(session.phase, BatchPracticePhase.completed);
    expect(await db.query('answer_attempts'), hasLength(3));
    expect(await db.query('practice_confirmations'), hasLength(3));
    expect(await db.query('review_logs'), hasLength(3));
    expect(session.items[1].payload, isNull);
    expect(session.items[1].finalCorrect, isNull);
    await validateBatchPracticeData(db);
  });

  test('1001 exact positions use chunked source reads on start and reopen',
      () async {
    final candidates = (await seed(1001)).reversed.toList();
    final origin = PracticeOrigin.categoryReview('["uncategorized"]');
    var session = await repo.startFormal(
        origin, 'Category', candidates, prefs, PracticeMode.batch);
    expect(session.items.map((i) => i.questionId),
        candidates.map((q) => q.storageId));
    session = await repo.move(session, 1000);
    final reopened = (await repo.loadById(session.id))!;
    expect(reopened.items, hasLength(1001));
    expect(reopened.currentIndex, 1000);
    expect(reopened.items.last.questionId, candidates.last.storageId);
    await validateBatchPracticeData(db);
  });

  test('revealed unresolved smart short answer accepts explicit AI once',
      () async {
    final candidates = await seed(1);
    await db.update('questions', {'type': 3});
    final exact = batchPracticeCandidates(await materializeExactQuestions(
        db, [candidates.single.storageId],
        maxIds: 1));
    var session = await repo.startFormal(PracticeOrigin.bank('Bank', null),
        'Bank', exact, prefs, PracticeMode.immediate);
    final id = session.items.single.id;
    session =
        await repo.edit(session, id, AnswerAttemptPayload.text(text: 'text'));
    session = await repo
        .revealItem(session, id, (verdict: PracticeVerdict.none, feedback: ''));
    session = await repo.revealItem(
        session, id, (verdict: PracticeVerdict.correct, feedback: 'AI'));
    expect(session.items.single.finalCorrect, isTrue);
    await expectLater(
        repo.revealItem(session, id,
            (verdict: PracticeVerdict.incorrect, feedback: 'late')),
        throwsStateError);
  });

  test('invalidated submitted photo remains an immutable fact without rating',
      () async {
    final candidates = await seed(1);
    var session = await repo.startFormal(PracticeOrigin.bank('Bank', null),
        'Bank', candidates, prefs, PracticeMode.immediate);
    final item = session.items.single;
    session = await repo.savePhoto(
        session,
        item.id,
        AnswerAttempt(
            attemptId: item.id,
            questionId: item.questionId,
            sessionKind: AnswerAttemptSessionKind.normal,
            modality: AnswerAttemptModality.image,
            answerPayloadJson:
                AnswerAttemptPayload.image(sourceFileId: 'synthetic-photo'),
            correctness: true,
            answeredAt: 123));
    await db.delete('questions', where: 'id=?', whereArgs: [item.questionId]);
    session = (await repo.loadById(session.id))!;
    expect(session.items.single.invalid, isTrue);
    session = await repo.skipItem(session, item.id);
    expect(session.phase, BatchPracticePhase.completed);
    expect(await db.query('answer_attempts'), hasLength(1));
    expect(await db.query('practice_confirmations'), isEmpty);
    expect(await db.query('review_logs'), isEmpty);
    await validateBatchPracticeData(db);
  });

  test('source identity keeps focused and ordinary attempts separate',
      () async {
    final candidates = await seed(1);
    final focused = PracticeOrigin.plan('Bank', 'plan-id');
    var session = await repo.startFormal(
        focused, 'Bank', candidates, prefs, PracticeMode.immediate);
    session = await answer(session);
    final old = session;
    session = await repo.decide(session, session.items.single.id, false);
    await expectLater(
        repo.confirmItem(old, old.items.single.id, true, 3), throwsStateError);
    session =
        await repo.confirmItem(session, session.items.single.id, false, 2);
    expect(
        (await db.query('answer_attempts')).single['session_kind'], 'focused');
    expect(session.origin!.key, focused.key);
    expect(
        await repo.findUnfinished(
            PracticeOrigin.ordinary('Bank', 'mixed'), PracticeMode.immediate),
        isNull);
    await validateBatchPracticeData(db);
  });

  test('photo submission keeps exactly one Attempt through final rating',
      () async {
    final candidates = await seed(1);
    var session = await repo.startFormal(PracticeOrigin.plan('Bank', 'plan'),
        'Bank', candidates, prefs, PracticeMode.immediate);
    final item = session.items.single;
    final photo = AnswerAttempt(
        attemptId: item.id,
        questionId: item.questionId,
        sessionKind: AnswerAttemptSessionKind.focused,
        modality: AnswerAttemptModality.image,
        answerPayloadJson:
            AnswerAttemptPayload.image(sourceFileId: 'synthetic-photo'),
        correctness: true,
        answeredAt: 123,
        durationMs: 456);
    session = await repo.savePhoto(session, item.id, photo);
    expect(session.items.single.revealed, isTrue);
    expect(await db.query('answer_attempts'), hasLength(1));
    expect(await db.query('practice_confirmations'), isEmpty);
    await validateBatchPracticeData(db);
    final pending = session;
    session = await repo.confirmItem(session, item.id, true, 3);
    await repo.confirmItem(pending, item.id, true, 3);
    expect(session.phase, BatchPracticePhase.completed);
    expect(await db.query('answer_attempts'), hasLength(1));
    expect(await db.query('practice_confirmations'), hasLength(1));
    await validateBatchPracticeData(db);
  });

  test('B0 rejects malformed source and mode preferences', () async {
    final candidates = await seed(1);
    await repo.startFormal(PracticeOrigin.bank('Bank', null), 'Bank',
        candidates, prefs, PracticeMode.batch);
    await db.insert(
        'app_settings', {'key': 'practice_mode_v1', 'value': 'unknown'});
    await expectLater(validateBatchPracticeData(db), throwsFormatException);
    await db.delete('app_settings',
        where: 'key=?', whereArgs: ['practice_mode_v1']);
    await db.update('batch_practice_sessions', {'session_kind': 'focused'});
    await expectLater(validateBatchPracticeData(db), throwsFormatException);
  });

  test('passive unfinished availability does not decode or mutate source',
      () async {
    final candidates = await seed(1);
    final origin = PracticeOrigin.bank('Bank', null);
    expect(await repo.hasUnfinished(origin), isFalse);
    await repo.startFormal(
        origin, 'Bank', candidates, prefs, PracticeMode.batch);
    await db.update('questions', {'type': 'unreadable'});
    final before = await db.rawQuery('SELECT total_changes()');
    expect(await repo.hasUnfinished(origin), isTrue);
    expect(await repo.hasUnfinished(origin), isTrue);
    expect(
        await repo.hasUnfinished(PracticeOrigin.plan('Bank', 'plan')), isFalse);
    expect(await db.rawQuery('SELECT total_changes()'), before);
    expect((await db.query('batch_practice_items')).single['invalid'], 0);
  });

  test('uncertain photo preserves original Attempt through manual decision',
      () async {
    final candidates = await seed(1);
    var session = await repo.startFormal(PracticeOrigin.plan('Bank', 'plan'),
        'Bank', candidates, prefs, PracticeMode.immediate);
    final item = session.items.single;
    final photo = AnswerAttempt(
        attemptId: item.id,
        questionId: item.questionId,
        sessionKind: AnswerAttemptSessionKind.focused,
        modality: AnswerAttemptModality.image,
        answerPayloadJson:
            AnswerAttemptPayload.image(sourceFileId: 'uncertain-photo'),
        correctness: null,
        answeredAt: 123);
    session = await repo.savePhoto(session, item.id, photo);
    expect(session.items.single.finalCorrect, isNull);
    await validateBatchPracticeData(db);
    session = (await repo.loadById(session.id))!;
    session = await repo.decide(session, item.id, false);
    final decided = session;
    session = await repo.confirmItem(session, item.id, false, 2);
    final replay = await repo.confirmItem(decided, item.id, false, 2);
    expect(replay.revision, session.revision);
    expect(session.items.single.finalCorrect, isFalse);
    expect((await db.query('answer_attempts')).single, photo.toMap());
    expect(
        (await db.query('practice_confirmations')).single['original'], 'none');
    expect((await db.query('practice_confirmations')).single['grade'], 2);
    await validateBatchPracticeData(db);
  });

  test('immediate terminal failure rolls back all learning and item changes',
      () async {
    final candidates = await seed(1);
    var session = await repo.startFormal(PracticeOrigin.bank('Bank', null),
        'Bank', candidates, prefs, PracticeMode.immediate);
    session = await answer(session);
    await db.execute("CREATE TRIGGER abort_immediate BEFORE UPDATE OF phase ON "
        "batch_practice_sessions WHEN NEW.phase='completed' "
        "BEGIN SELECT RAISE(ABORT,'synthetic immediate failure'); END");
    await expectLater(
        repo.confirmItem(session, session.items.single.id, true, 3),
        throwsA(isA<DatabaseException>()));
    for (final table in [
      'answer_attempts',
      'practice_confirmations',
      'review_logs'
    ]) {
      expect(await db.query(table), isEmpty, reason: table);
    }
    expect((await repo.loadById(session.id))!.revision, session.revision);
    expect((await repo.loadById(session.id))!.items.single.settled, isFalse);
    await db.execute('DROP TRIGGER abort_immediate');
    session = await repo.confirmItem(session, session.items.single.id, true, 3);
    expect(session.phase, BatchPracticePhase.completed);
    await validateBatchPracticeData(db);
  });

  test('completed source starts fresh and concurrent starts resume one round',
      () async {
    final candidates = await seed(1);
    final origin = PracticeOrigin.bank('Bank', null);
    var first = await repo.startFormal(
        origin, 'Bank', candidates, prefs, PracticeMode.immediate);
    first = await repo.skipItem(first, first.items.single.id);
    expect(first.phase, BatchPracticePhase.completed);
    final rounds = await Future.wait([
      repo.startFormal(origin, 'Bank', candidates, prefs, PracticeMode.batch),
      repo.startFormal(
          origin, 'Bank', candidates, prefs, PracticeMode.immediate),
    ]);
    expect(rounds[0].id, rounds[1].id);
    expect(rounds[0].id, isNot(first.id));
    expect(
        (await db.query('batch_practice_sessions',
            where: "phase!='completed'")),
        hasLength(1));
    await expectLater(
        repo.startFormal(
            origin, 'Bank', candidates, prefs, PracticeMode.immediate,
            replacing: first.id),
        throwsStateError);
    final active = rounds.first;
    var completed = await repo.freeze(active);
    completed = await repo.confirm(completed);
    final next = await repo.startFormal(
        origin, 'Bank', candidates, prefs, PracticeMode.immediate,
        replacing: completed.id);
    expect(next.mode, PracticeMode.immediate);
    expect(next.id, isNot(completed.id));
    await expectLater(
        repo.startFormal(
            origin, 'Bank', candidates, prefs, PracticeMode.immediate,
            replacing: completed.id),
        throwsStateError);
    await validateBatchPracticeData(db);
  });
}
