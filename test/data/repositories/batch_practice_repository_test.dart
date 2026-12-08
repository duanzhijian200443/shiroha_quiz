import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shiroha_quiz/application/practice/batch_practice.dart';
import 'package:shiroha_quiz/application/practice/immediate_practice.dart';
import 'package:shiroha_quiz/application/practice/practice_origin.dart';
import 'package:shiroha_quiz/core/database/database_helper.dart';
import 'package:shiroha_quiz/data/models/persisted_question.dart';
import 'package:shiroha_quiz/data/persistence/question_v2_persistence_mapper.dart';
import 'package:shiroha_quiz/domain/content/content_node.dart';
import 'package:shiroha_quiz/domain/content/rich_content.dart';
import 'package:shiroha_quiz/domain/question/question_draft_v2.dart';
import 'package:shiroha_quiz/data/repositories/batch_practice_repository.dart';
import 'package:shiroha_quiz/data/repositories/exact_question_materializer.dart';
import 'package:shiroha_quiz/domain/attempt/answer_attempt.dart';
// The FFI driver's underlying sqflite_common exposes structured SQL events.
// ignore: depend_on_referenced_packages
import 'package:sqflite_common/sqflite_logger.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

typedef _ItemWrite = ({String method, int rows, bool noResult});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Database db;
  late Directory temp;
  late BatchPracticeRepository repo;
  final helper = DatabaseHelper.instance;
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfiNoIsolate;
  });
  setUp(() async {
    await DatabaseHelper.resetRuntimeProfileForTesting();
    temp = await Directory.systemTemp.createTemp('batch-practice-repository-');
    db = await helper.openPathForTesting(p.join(temp.path, 'batch.db'));
    repo = BatchPracticeRepository(Future.value(db));
  });
  tearDown(() async {
    if (db.isOpen) await db.close();
    await DatabaseHelper.resetRuntimeProfileForTesting();
    await temp.delete(recursive: true);
  });

  Future<PersistedQuestion> seed(String id,
      {int type = 2,
      String answer = '2',
      String content = 'Synthetic question',
      bool withState = true}) async {
    await db.insert('questions', {
      'id': id,
      'bank_name': 'Bank',
      'type': type,
      'standard_answer': answer,
      'content': content,
      'created_at': 100,
      'options': '["A. first","B. second","C. third"]'
    });
    if (withState) await db.insert('review_states', {'question_id': id});
    return (await materializeExactQuestions(db, [id], maxIds: 1)).single;
  }

  Future<BatchPracticeSession> start(List<PersistedQuestion> questions,
          {PracticeStrategy strategy = PracticeStrategy.smart,
          bool manual = false}) =>
      repo.start('Bank', -1, batchPracticeCandidates(questions),
          (strategy: strategy, manualRating: manual));
  Future<BatchPracticeSession> startImmediate(
          List<PersistedQuestion> questions) =>
      repo.startFormal(
          PracticeOrigin.ordinary('Bank', 'mixed'),
          'Bank',
          batchPracticeCandidates(questions),
          (strategy: PracticeStrategy.smart, manualRating: false),
          PracticeMode.immediate);
  String textAnswer(String value) => AnswerAttemptPayload.text(text: value);

  Future<int?> savedDuration(String id) async =>
      (await db.query('batch_practice_items',
              columns: ['duration_ms'], where: 'id=?', whereArgs: [id]))
          .single['duration_ms'] as int?;

  Future<BatchPracticeRepository> observeDatabase(
      SqfliteLoggerOptions options) async {
    // ignore: experimental_member_use
    final factory = SqfliteDatabaseFactoryLogger(databaseFactoryFfiNoIsolate,
        options: options);
    final observed = await factory.openDatabase(db.path,
        options: OpenDatabaseOptions(
            singleInstance: false,
            onConfigure: (db) => db.execute('PRAGMA foreign_keys = ON')));
    addTearDown(observed.close);
    return BatchPracticeRepository(Future.value(observed));
  }

  Future<BatchPracticeRepository> observeSql(
          void Function(SqfliteLoggerSqlEvent) observe) =>
      observeDatabase(SqfliteLoggerOptions(log: (event) {
        if (event is SqfliteLoggerSqlEvent) observe(event);
      }));

  Future<BatchPracticeRepository> observeItemWrites(List<_ItemWrite> writes) {
    bool insertsItem(Map operation) => (operation['sql'] as String? ?? '')
        .contains('INTO batch_practice_items ');
    // The invoke logger reports one call for a batch, including its SQL operations.
    return observeDatabase(SqfliteLoggerOptions(
        type: SqfliteDatabaseFactoryLoggerType.invoke,
        log: (event) {
          if (event is! SqfliteLoggerInvokeEvent) return;
          final args = event.arguments;
          if (args is! Map) return;
          final statements = event.method == 'batch'
              ? (args['operations'] as List).cast<Map>()
              : [args];
          final rows = statements.where(insertsItem).length;
          if (rows > 0) {
            writes.add((
              method: event.method,
              rows: rows,
              noResult: args['noResult'] == true
            ));
          }
        }));
  }

  Future<void> expectMatchesReload(BatchPracticeSession returned) async {
    final reloaded = (await repo.loadById(returned.id))!;
    Object header(BatchPracticeSession session) => (
          session.id,
          session.bank,
          session.origin?.key,
          session.mode,
          session.filterType,
          session.revision,
          session.phase,
          session.currentIndex,
          session.strategy,
          session.manualRating
        );
    Object fields(BatchPracticeItem item) => (
          item.id,
          item.questionId,
          item.fingerprint,
          item.view?.stemText,
          item.view?.answerText,
          item.modality,
          item.payload,
          item.invalid,
          item.revealed,
          item.settled,
          item.original,
          item.feedback,
          item.finalCorrect,
          item.manualGrade,
          item.aiState,
          item.ticket
        );
    expect(header(returned), header(reloaded));
    expect(returned.items.map(fields), reloaded.items.map(fields));
  }

  Future<void> expectRollback(
      Future<BatchPracticeSession> Function() action, Matcher failure) async {
    final headers = await db.query('batch_practice_sessions');
    final items = await db.query('batch_practice_items', orderBy: 'position');
    await expectLater(action(), failure);
    expect(await db.query('batch_practice_sessions'), headers);
    expect(await db.query('batch_practice_items', orderBy: 'position'), items);
  }

  Future<void> expectNoWrites() async {
    for (final table in [
      'answer_attempts',
      'review_logs',
      'practice_confirmations'
    ]) {
      expect(await db.query(table), isEmpty, reason: table);
    }
    for (final state in await db.query('review_states')) {
      expect(state['reps'], 0);
    }
  }

  for (final (count, sizes) in const [
    (1, [1]),
    (40, [40]),
    (64, [64]),
    (65, [64, 1]),
  ]) {
    test('formal start batches $count positions and resume writes none',
        () async {
      final questions = [
        for (var i = 0; i < count; i++) await seed('q-$i', type: i % 4)
      ];
      final selected = batchPracticeCandidates(questions.reversed);
      final origin = PracticeOrigin.plan('Bank', 'adopted-plan');
      const prefs = (strategy: PracticeStrategy.mixed, manualRating: true);
      final mode = count.isEven ? PracticeMode.batch : PracticeMode.immediate;
      final writes = <_ItemWrite>[];
      final observed = await observeItemWrites(writes);
      final round =
          await observed.startFormal(origin, 'Bank', selected, prefs, mode);
      expect(writes.where((write) => write.method != 'batch').length, 0,
          reason: 'Individual item-insert driver calls');
      expect(writes, [
        for (final size in sizes) (method: 'batch', rows: size, noResult: true)
      ]);

      final rows = await db.query('batch_practice_items', orderBy: 'position');
      expect(rows.map((row) => row['session_id']), everyElement(round.id));
      expect(
          rows.map((row) => row['position']), List.generate(count, (i) => i));
      expect(rows.map((row) => row['question_id']),
          selected.map((q) => q.storageId));
      expect(rows.map((row) => row['fingerprint']),
          selected.map((q) => q.practiceFingerprint));
      expect(rows.map((row) => row['modality']),
          [for (var i = count - 1; i >= 0; i--) i % 4 < 2 ? 'choice' : 'text']);
      final ids = rows.map((row) => row['id']).toList();
      expect(ids.toSet(), hasLength(count));
      expect(round.items.map((item) => item.id), ids);
      expect(round.origin?.key, origin.key);
      expect(round.mode, mode);
      expect(round.strategy, prefs.strategy);
      expect(round.manualRating, isTrue);
      expect(round.phase, BatchPracticePhase.answering);
      expect(round.currentIndex, 0);
      expect(round.revision, 1);
      await expectMatchesReload(round);

      writes.clear();
      final reopened = await observed.startFormal(
          origin,
          'Bank',
          const [],
          (strategy: PracticeStrategy.self, manualRating: false),
          mode == PracticeMode.batch
              ? PracticeMode.immediate
              : PracticeMode.batch);
      expect(reopened.id, round.id);
      expect(reopened.mode, mode);
      expect(reopened.strategy, prefs.strategy);
      expect(reopened.manualRating, isTrue);
      expect(reopened.items.map((item) => item.id), ids);
      expect(writes, isEmpty);
    });
  }

  test('later item batch failure restores both completed rounds on replacement',
      () async {
    final selected = batchPracticeCandidates(
        [for (var i = 0; i < 67; i++) await seed('q-$i')]);
    final origin = PracticeOrigin.bank('Bank', null);
    const prefs = (strategy: PracticeStrategy.smart, manualRating: false);
    final one = [selected.first];
    var immediate = await repo.startFormal(
        origin, 'Bank', one, prefs, PracticeMode.immediate);
    immediate = await repo.skipItem(immediate, immediate.items.single.id);
    var batch =
        await repo.startFormal(origin, 'Bank', one, prefs, PracticeMode.batch);
    batch = await repo.confirm(await repo.freeze(batch));
    expect([immediate.phase, batch.phase],
        everyElement(BatchPracticePhase.completed));

    final writes = <_ItemWrite>[];
    final observed = await observeItemWrites(writes);
    Future<BatchPracticeSession> replace(
            List<BatchPracticeCandidate> candidates) =>
        observed.startFormal(
            origin, 'Bank', candidates, prefs, PracticeMode.batch,
            replacing: immediate.id);
    final stale = [...selected];
    stale[65] = (storageId: stale[65].storageId, practiceFingerprint: '0' * 64);
    await expectRollback(
        () => replace(stale), throwsA(isA<BatchPracticeConflict>()));
    expect(writes, [(method: 'batch', rows: 64, noResult: true)]);

    // Abort after the first 64 and the first row of the second batch exist.
    await db.execute(
        '''CREATE TRIGGER abort_late_item BEFORE INSERT ON batch_practice_items
      WHEN NEW.position=65 AND
        (SELECT COUNT(*) FROM batch_practice_items WHERE session_id=NEW.session_id)=65
      BEGIN SELECT RAISE(ABORT, 'synthetic late item'); END''');
    writes.clear();
    await expectRollback(
        () => replace(selected),
        throwsA(isA<DatabaseException>().having((error) => error.toString(),
            'trigger', contains('synthetic late item'))));
    expect(writes, [
      (method: 'batch', rows: 64, noResult: true),
      (method: 'batch', rows: 3, noResult: true)
    ]);
    await db.execute('DROP TRIGGER abort_late_item');
    final fresh = await replace(selected);
    expect((await db.query('batch_practice_sessions')).single['id'], fresh.id);
    expect(
        (await db.query('batch_practice_items'))
            .map((row) => row['session_id']),
        everyElement(fresh.id));
    expect(fresh.items, hasLength(67));
  });

  test('bank summaries count persisted progress without reconciling sources',
      () async {
    const automatic = (strategy: PracticeStrategy.self, manualRating: false);
    const manual = (strategy: PracticeStrategy.self, manualRating: true);
    final fill = await seed('fill');
    final removed = await seed('removed');
    final laterChanged = await seed('later-changed');
    final blank = await seed('blank');
    final multiple = await seed('multiple', type: 1);
    expect(await repo.listUnfinished('Bank'), isEmpty);
    var all = await start([fill, removed]);
    all = await repo.edit(all, all.items.last.id, textAnswer('kept'));
    await db.delete('questions', where: 'id=?', whereArgs: ['removed']);
    all = await repo.move(all, 1); // Persists the removed position as invalid.
    var review = await repo.start('Bank', 2,
        batchPracticeCandidates([fill, laterChanged, blank]), manual);
    for (final item in review.items.take(2)) {
      review = await repo.edit(review, item.id, textAnswer('saved'));
    }
    review = await repo.freeze(review);
    review = await repo.decide(
        review, review.items.first.id, true); // Missing grade.
    expect((await repo.listUnfinished('Bank')).last.pending, 2);
    review =
        await repo.decide(review, review.items[1].id, false, manualGrade: 2);
    final multi = await repo.start(
        'Bank', 1, batchPracticeCandidates([multiple]), automatic);
    await repo
        .start('Bank', 0, batchPracticeCandidates([multiple]), automatic)
        .then(repo.freeze)
        .then(repo.confirm);
    // Listing summaries must neither inspect nor invalidate this newly edited source.
    await db.update('questions', {'type': 'unreadable'},
        where: 'id=?', whereArgs: ['later-changed']);
    final before = await db.rawQuery('SELECT total_changes()');
    final summaries = await repo.listUnfinished('Bank');
    expect(summaries.map((s) => s.id), [all.id, multi.id, review.id]);
    expect(
        summaries.map((s) =>
            (s.filterType, s.phase, s.total, s.answered, s.invalid, s.pending)),
        [
          (-1, BatchPracticePhase.answering, 2, 0, 1, 0),
          (1, BatchPracticePhase.answering, 1, 0, 0, 0),
          (2, BatchPracticePhase.review, 3, 2, 0, 1),
        ]);
    expect(await repo.listUnfinished('Another bank'), isEmpty);
    expect(await repo.listUnfinished('Bank'), summaries);
    expect(await db.rawQuery('SELECT total_changes()'), before);
    await expectNoWrites();
  });

  test(
      'resume verifies the exact bank, filter, unfinished phase and round in storage',
      () async {
    final q = await seed('one');
    final original = await start([q], strategy: PracticeStrategy.self);
    var latest =
        await repo.edit(original, original.items.first.id, textAnswer('saved'));
    latest = await repo.freeze(latest);
    final firstRead = await repo.load('Bank', -1, unfinishedId: original.id);
    expect(firstRead!.phase, BatchPracticePhase.review);
    expect(firstRead.items.first.payload, textAnswer('saved'));
    expect(firstRead.id, original.id);
    expect(await repo.load('Other', -1, unfinishedId: original.id), isNull);
    expect(await repo.load('Bank', 2, unfinishedId: original.id), isNull);
    latest = await repo.decide(latest, latest.items.first.id, false);
    final completed = await repo.confirm(latest);
    expect(await repo.load('Bank', -1, unfinishedId: original.id), isNull);
    final next = await repo.start('Bank', -1, batchPracticeCandidates([q]),
        (strategy: PracticeStrategy.smart, manualRating: true),
        replacing: completed.id);
    await db.delete('questions', where: 'id=?', whereArgs: ['one']);
    final before = await db.rawQuery('SELECT total_changes()');
    expect(await repo.load('Bank', -1, unfinishedId: original.id), isNull);
    expect((await repo.listUnfinished('Bank')).single.invalid, 0);
    expect((await repo.listUnfinished('Bank')).single.id, next.id);
    expect(await db.rawQuery('SELECT total_changes()'), before);
    await db.delete('batch_practice_sessions');
    expect(await repo.load('Bank', -1, unfinishedId: next.id), isNull);
    expect(await repo.listUnfinished('Bank'), isEmpty);
  });

  for (final interruptAtTerminal in [false, true]) {
    test(
        'all formal writes roll back on ${interruptAtTerminal ? 'terminal transition' : 'second item receipt'} failure and replay exactly once',
        () async {
      final first = await seed('first', withState: false);
      final second = await seed('second');
      final blank = await seed('blank');
      var session = await start([first, second, blank]);
      session = await repo.edit(session, session.items[0].id, textAnswer('2'));
      session =
          await repo.edit(session, session.items[1].id, textAnswer('wrong'));
      session = await repo.move(session, 2);
      session = await repo.freeze(session);
      expect(session.items.map((i) => i.original), [
        PracticeVerdict.correct,
        PracticeVerdict.incorrect,
        PracticeVerdict.none
      ]);
      expect(session.readyToConfirm, isTrue);
      await expectNoWrites();
      final guard = interruptAtTerminal
          ? "BEFORE UPDATE OF phase ON batch_practice_sessions WHEN NEW.phase='completed'"
          : "BEFORE INSERT ON practice_confirmations WHEN (SELECT COUNT(*) FROM practice_confirmations)=1";
      await db.execute(
          "CREATE TRIGGER abort_batch $guard BEGIN SELECT RAISE(ABORT,'synthetic batch failure'); END");
      await expectLater(
          repo.confirm(session), throwsA(isA<DatabaseException>()));
      final reopened = (await repo.load('Bank', -1))!;
      expect(reopened.phase, BatchPracticePhase.review);
      expect(reopened.revision, session.revision);
      expect(reopened.currentIndex, 2);
      await expectNoWrites();
      expect(
          await db.query('review_states',
              where: 'question_id=?', whereArgs: ['first']),
          isEmpty);
      await db.execute('DROP TRIGGER abort_batch');
      final concurrent =
          await Future.wait([repo.confirm(session), repo.confirm(session)]);
      expect(concurrent.map((s) => s.phase),
          everyElement(BatchPracticePhase.completed));
      expect(concurrent.map((s) => s.revision).toSet(), {session.revision + 1});
      expect(
          (await db.query('answer_attempts', orderBy: 'question_id')).map(
              (r) => [r['question_id'], r['correctness'], r['session_kind']]),
          [
            ['first', 1, 'normal'],
            ['second', 0, 'normal']
          ]);
      expect(
          (await db.query('review_logs', orderBy: 'question_id'))
              .map((r) => r['grade']),
          [3, 1]);
      expect(
          (await db.query('practice_confirmations'))
              .map((r) => r['attempt_id'])
              .toSet(),
          {session.items[0].id, session.items[1].id});
      final state = await db.query('review_states', orderBy: 'question_id');
      expect(state.map((r) => r['reps']), [0, 1, 1]);
      expect(state.map((r) => r['lapses']), [0, 0, 1]);
      final restored = await start([first]);
      expect(restored.id, session.id);
      expect(restored.phase, BatchPracticePhase.completed);
      final next = await repo.start(
          'Bank',
          -1,
          batchPracticeCandidates([first]),
          (strategy: PracticeStrategy.self, manualRating: false),
          replacing: restored.id);
      expect(next.id, isNot(restored.id));
      await expectLater(repo.confirm(session), throwsStateError);
      expect(
          (await repo.load('Bank', -1))!.phase, BatchPracticePhase.answering);
    });
  }

  test(
      'changed and deleted questions keep positions, inputs and permanent invalidation',
      () async {
    final changed = await seed('changed');
    final deleted = await seed('deleted');
    final survivor = await seed('survivor');
    var session = await start([changed, deleted, survivor]);
    for (final item in session.items) {
      session = await repo.edit(session, item.id, textAnswer('2'));
    }
    session = await repo.freeze(session);
    await db.update('questions', {'standard_answer': 'different'},
        where: 'id=?', whereArgs: ['changed']);
    session = (await repo.load('Bank', -1))!;
    expect(session.items[0].invalid, isTrue);
    await db.update('questions', {'standard_answer': '2'},
        where: 'id=?', whereArgs: ['changed']);
    // No intermediate reload for the second invalidation. Confirmation itself
    // must detect the missing identity inside the formal write transaction.
    await db.delete('questions', where: 'id=?', whereArgs: ['deleted']);
    final result = await repo.confirm(session);
    expect(result.phase, BatchPracticePhase.completed);
    expect(result.items.map((i) => i.questionId),
        ['changed', 'deleted', 'survivor']);
    expect(result.items.map((i) => i.invalid), [true, true, false]);
    expect(result.items.map((i) => i.payload), everyElement(textAnswer('2')));
    expect(result.items.take(2).map((i) => i.view), everyElement(isNull));
    expect(
        (await db.query('answer_attempts')).single['question_id'], 'survivor');
    expect((await db.query('review_logs')).single['question_id'], 'survivor');
    expect(await db.query('practice_confirmations'), hasLength(1));
  });

  test(
      'a source change preserves the settled receipt and invalidates its repeat',
      () async {
    final question = await seed('repeat', content: 'Original stem');
    var round = await startImmediate([question]);
    final firstId = round.items.single.id;
    final answer = textAnswer('wrong');
    round = await repo.edit(round, firstId, answer);
    round = await repo.revealItem(
        round, firstId, (verdict: PracticeVerdict.incorrect, feedback: ''));
    round = await repo.confirmItem(round, firstId, false, 1);
    expect(round.phase, BatchPracticePhase.answering);
    expect(round.items.map((item) => item.view?.stemText),
        ['Original stem', 'Original stem']);
    final repeatId = round.items.last.id;
    expect(repeatId, isNot(firstId));
    final receipt = (await db.query('practice_confirmations')).single;

    await db.update('questions', {'content': 'Changed stem'},
        where: 'id=?', whereArgs: [question.storageId]);
    final changed = (await repo.loadById(round.id))!;
    expect(changed.revision, round.revision + 1);
    final settled = changed.items.first;
    expect((settled.id, settled.settled, settled.invalid, settled.view),
        (firstId, true, false, null));
    expect((settled.payload, settled.finalCorrect), (answer, false));
    final repeat = changed.items.last;
    expect((repeat.id, repeat.settled, repeat.invalid, repeat.view),
        (repeatId, false, true, null));

    await db.update('questions', {'content': 'Original stem'},
        where: 'id=?', whereArgs: [question.storageId]);
    final restored = (await repo.loadById(round.id))!;
    expect(restored.revision, changed.revision);
    expect(restored.items.first.view?.stemText, 'Original stem');
    expect(restored.items.last.invalid, isTrue);
    expect(restored.items.last.view, isNull);
    expect((await db.query('practice_confirmations')).single, receipt);
  });

  test(
      'manual decisions, stale edits and malformed choices are bounded by stored state',
      () async {
    final question = await seed('choice', type: 0, answer: 'A');
    var session =
        await start([question], strategy: PracticeStrategy.self, manual: true);
    final id = session.items.single.id;
    for (final payload in [
      AnswerAttemptPayload.choice(optionIds: ['A']),
      AnswerAttemptPayload.legacyChoice(labels: ['C', 'A']),
      AnswerAttemptPayload.legacyChoice(labels: ['A', 'A']),
      AnswerAttemptPayload.legacyChoice(labels: ['X']),
      textAnswer('A'),
    ]) {
      await expectLater(
          repo.edit(session, id, payload), throwsA(isA<FormatException>()));
    }
    final old = session;
    session = await repo.edit(
        session, id, AnswerAttemptPayload.legacyChoice(labels: ['A']));
    await expectLater(repo.edit(old, id, null), throwsStateError);
    await expectLater(
        repo.start('Bank', -1, batchPracticeCandidates([question]),
            (strategy: PracticeStrategy.self, manualRating: true),
            replacing: session.id),
        throwsStateError);
    session = await repo.freeze(session);
    expect(session.items.single.original, PracticeVerdict.none);
    session = await repo.decide(session, id, false);
    expect(session.readyToConfirm, isFalse);
    await expectLater(repo.confirm(session), throwsStateError);
    await expectLater(
        repo.decide(session, id, true, manualGrade: 5), throwsArgumentError);
    await expectNoWrites();
    session = await repo.decide(session, id, true, manualGrade: 2);
    await repo.confirm(session);
    expect((await db.query('review_logs')).single['grade'], 2);
    expect((await db.query('answer_attempts')).single['correctness'], 1);
    expect(
        (await db.query('practice_confirmations')).single['original'], 'none');
  });

  test(
      'completed card keeps its settled counts and revision after original sources change',
      () async {
    final one = await seed('settled-one');
    final two = await seed('settled-two');
    var current = await start([one, two]);
    for (final item in current.items) {
      current = await repo.edit(current, item.id, textAnswer('2'));
    }
    final submitted = await repo.freeze(current);
    final completed = await repo.confirm(submitted);
    await db.update('questions', {'content': 'updated after settlement'},
        where: 'id=?', whereArgs: ['settled-one']);
    await db.delete('questions', where: 'id=?', whereArgs: ['settled-two']);
    final reopened = (await repo.load('Bank', -1))!;
    final replayed = await repo.confirm(submitted);
    for (final result in [reopened, replayed]) {
      expect(result.phase, BatchPracticePhase.completed);
      expect(result.revision, completed.revision);
      expect(result.items.map((item) => item.invalid), [false, false]);
      expect(result.items.map((item) => item.finalCorrect), [true, true]);
      expect(result.items.map((item) => item.payload),
          everyElement(textAnswer('2')));
    }
    expect(await db.query('practice_confirmations'), hasLength(2));
  });

  test('recap uses final outcomes and only materializes a matching source',
      () async {
    final questions = [
      for (final id in ['corrected', 'wrong', 'blank', 'invalid'])
        await seed(id, content: id)
    ];
    var round = await start(questions);
    final ids = [for (final item in round.items) item.id];
    expect(await repo.readRecap(round.id, position: 0), isNull);
    round = await repo.edit(round, ids[0], textAnswer('different'));
    round = await repo.edit(round, ids[1], textAnswer('2'));
    round = await repo.edit(round, ids[3], textAnswer('preserved'));
    round = await repo.freeze(round);
    expect(await repo.readRecap(round.id, position: 0), isNull);
    round = await repo.decide(round, ids[0], true);
    round = await repo.decide(round, ids[1], false);
    await db.update('questions', {'content': 'edited before confirm'},
        where: 'id=?', whereArgs: ['invalid']);
    final settled = await repo.confirm(round);
    await db.update('questions', {'standard_answer': 'changed key'},
        where: 'id=?', whereArgs: ['corrected']);
    await db.delete('questions', where: 'id=?', whereArgs: ['wrong']);

    await db.close();
    db = await helper.openPathForTesting(p.join(temp.path, 'batch.db'));
    repo = BatchPracticeRepository(Future.value(db));
    final before = await db.rawQuery('SELECT total_changes()');
    final summary = (await repo.readRecap(settled.id))!.session;
    expect(
        summary.items.map(summary.settledOutcome), BatchPracticeOutcome.values);
    expect(summary.revision, settled.revision);
    expect(summary.items[0].original, PracticeVerdict.incorrect);
    expect(summary.items[1].original, PracticeVerdict.correct);
    expect(summary.items[3].payload, textAnswer('preserved'));
    for (final (index, issue) in [
      BatchRecapSourceIssue.modified,
      BatchRecapSourceIssue.deleted,
      null,
      BatchRecapSourceIssue.modified,
    ].indexed) {
      final recap = (await repo.readRecap(settled.id, position: index))!;
      expect(recap.sourceIssue, issue);
      expect(recap.source?.stemText, index == 2 ? 'blank' : null);
    }
    expect(await db.rawQuery('SELECT total_changes()'), before);
    await repo.start('Bank', -1, batchPracticeCandidates([questions[2]]),
        (strategy: PracticeStrategy.self, manualRating: false),
        replacing: settled.id);
    expect(await repo.readRecap(settled.id, position: 0), isNull);
  });

  test(
      'unreadable legacy integer fields leave each settled response accessible',
      () async {
    final questions = [await seed('bad-type'), await seed('bad-time')];
    var round = await start(questions);
    for (final item in round.items) {
      round = await repo.edit(round, item.id, textAnswer('saved'));
    }
    round = await repo.freeze(round);
    round = await repo.decide(round, round.items.first.id, true);
    final completed = await repo.confirm(round);

    await db.update('questions', {'type': 'corrupt'},
        where: 'id=?', whereArgs: ['bad-type']);
    await db.update('questions', {'created_at': 'corrupt'},
        where: 'id=?', whereArgs: ['bad-time']);
    final before = await db.rawQuery('SELECT total_changes()');
    for (var i = 0; i < completed.items.length; i++) {
      final recap = (await repo.readRecap(completed.id, position: i))!;
      final item = recap.session.items[i];
      expect(recap.sourceIssue, BatchRecapSourceIssue.unreadable);
      expect(recap.source, isNull);
      expect(item.payload, textAnswer('saved'));
      expect(item.original, PracticeVerdict.incorrect);
      expect(item.finalCorrect, i == 0);
      expect(item.invalid, isFalse);
    }
    expect(await db.rawQuery('SELECT total_changes()'), before);
  });

  test(
      'forged review projections cannot conclude unsettled database work or switch target',
      () async {
    final q = await seed('short', type: 3);
    var current = await start([q], strategy: PracticeStrategy.self);
    current =
        await repo.edit(current, current.items.single.id, textAnswer('answer'));
    current = await repo.freeze(current);
    BatchPracticeSession forged({required String bank}) => BatchPracticeSession(
        id: current.id,
        bank: bank,
        filterType: current.filterType,
        revision: current.revision,
        phase: BatchPracticePhase.review,
        currentIndex: 0,
        strategy: PracticeStrategy.mixed,
        manualRating: false,
        items: const []);
    expect(forged(bank: 'Bank').readyToConfirm, isTrue);
    await expectLater(repo.confirm(forged(bank: 'Bank')), throwsStateError);
    await expectLater(
        repo.confirm(forged(bank: 'Wrong bank')), throwsStateError);
    await expectNoWrites();
    expect((await repo.load('Bank', -1))!.revision, current.revision);
  });

  test(
      'typed choice requires the persisted option ID and follows sidecar authority',
      () async {
    const storageId = 'f0521bec-6330-49ca-9a69-33d480321aa5';
    RichContent text(String value) => RichContent(nodes: [TextNode(value)]);
    final frozen = const QuestionV2PersistenceMapper().freezeForWrite(
        storageId: storageId,
        bankName: 'Bank',
        createdAt: 100,
        draft: QuestionDraftV2(
            questionId: 'typed-choice',
            kind: QuestionKind.singleChoice,
            stem: text('Choose'),
            options: [
              QuestionOption(
                  optionId: 'one-id', label: 'A', content: text('One')),
              QuestionOption(
                  optionId: 'two-id', label: 'B', content: text('Two')),
            ],
            answer: ChoiceAnswer(optionIds: ['two-id'])));
    await db
        .insert('questions', {...frozen.questionRow, 'standard_answer': 'A'});
    await db.insert('question_v2_payloads', frozen.payloadRow);
    final questions =
        await materializeExactQuestions(db, [storageId], maxIds: 1);
    var session = await start(questions);
    final id = session.items.single.id;
    await db.update('question_v2_payloads', {'payload_json': 'broken'},
        where: 'question_id=?', whereArgs: [storageId]);
    await expectRollback(() => repo.move(session, 0),
        throwsA(isA<QuestionV2PayloadException>()));
    await db.update('question_v2_payloads',
        {'payload_json': frozen.payloadRow['payload_json']},
        where: 'question_id=?', whereArgs: [storageId]);
    await expectLater(
        repo.edit(
            session, id, AnswerAttemptPayload.legacyChoice(labels: ['B'])),
        throwsA(isA<FormatException>()));
    await expectLater(
        repo.edit(session, id, AnswerAttemptPayload.choice(optionIds: ['B'])),
        throwsA(isA<FormatException>()));
    session = await repo.edit(
        session, id, AnswerAttemptPayload.choice(optionIds: ['two-id']));
    session = await repo.freeze(session);
    expect(session.items.single.original, PracticeVerdict.correct);
    final completed = await repo.confirm(session);
    expect((await db.query('answer_attempts')).single['correctness'], 1);
    // The typed source remains readable when its legacy type projection is bad.
    await db.update('questions', {'type': 'corrupt'},
        where: 'id=?', whereArgs: [storageId]);
    final matched = (await repo.readRecap(completed.id, position: 0))!;
    expect(matched.source?.answerText, 'B');
    expect(matched.source?.isTyped, true);
    await db.update('question_v2_payloads', {'payload_json': 'broken'},
        where: 'question_id=?', whereArgs: [storageId]);
    final corrupt = (await repo.readRecap(completed.id, position: 0))!;
    expect(corrupt.sourceIssue, BatchRecapSourceIssue.unreadable);
    expect(corrupt.source, isNull);
    expect(corrupt.session.items.single.finalCorrect, true);
  });

  test(
      'ticket ownership survives reopen, manual override, invalidation and partial retry',
      () async {
    final questions = [
      for (final id in ['one', 'two', 'three', 'four']) await seed(id, type: 3)
    ];
    var session = await start(questions);
    for (final item in session.items) {
      session = await repo.edit(session, item.id, textAnswer('answer'));
    }
    session = await repo.freeze(session);
    final ids = session.items.map((i) => i.id).toList();
    expect(session.items.map((i) => i.aiState),
        everyElement(BatchAiState.pending));
    const originalTicket = 'ec263f24-ddff-4e7b-b208-b8d0c182eb65';
    const retryTicket = 'cb27f995-75b8-47a3-8658-85f348082ca1';
    session = await repo.claim(session, ids, originalTicket, retry: false);
    session =
        (await BatchPracticeRepository(Future.value(db)).load('Bank', -1))!;
    expect(session.items.map((i) => i.ticket), everyElement(originalTicket));
    session = await repo.decide(session, ids[0], false);
    expect(session.items.first.aiState, BatchAiState.none);
    expect(session.items.first.ticket, isNull);
    await expectMatchesReload(session);
    session = await repo.claim(session, [ids[1]], retryTicket, retry: true);
    await db.delete('questions', where: 'id=?', whereArgs: ['three']);
    session = await repo.finish(session.id, originalTicket, {
      for (final id in ids.take(3))
        id: (verdict: PracticeVerdict.correct, feedback: 'old')
    });
    expect(session.items[0].finalCorrect, isFalse);
    expect(session.items[0].original, PracticeVerdict.none);
    expect(session.items[1].ticket, retryTicket);
    expect(session.items[2].invalid, isTrue);
    expect(session.items[2].ticket, isNull);
    expect(session.items[3].aiState, BatchAiState.failed);
    session = await repo.finish(session.id, retryTicket,
        {ids[1]: (verdict: PracticeVerdict.partial, feedback: '部分')});
    expect(session.items[1].finalCorrect, isNull);
    expect(session.items[1].feedback, '部分');
    session = await repo.decide(session, ids[1], true);
    expect(session.items[1].aiState, BatchAiState.done);
    expect(session.items[1].feedback, '部分');
    await expectMatchesReload(session);
    session = await repo.decide(session, ids[3], true);
    expect(session.items[3].aiState, BatchAiState.failed);
    expect(session.items[3].original, PracticeVerdict.failed);
    await expectMatchesReload(session);
    await repo.confirm(session);
    final receipts = {
      for (final r in await db.query('practice_confirmations'))
        r['attempt_id']: r['original']
    };
    expect(receipts, {ids[0]: 'none', ids[1]: 'partial', ids[3]: 'failed'});
  });

  test('draft save reads the fixed list once and retains sibling invalidation',
      () async {
    var materializations = 0;
    final editor = await observeSql((event) {
      if (event.sql.contains('JOIN question_v2_payloads')) materializations++;
    });
    final questions = [for (var i = 0; i < 40; i++) await seed('draft-$i')];
    var caller = await start(questions);
    final editedId = caller.items.first.id;
    final sibling = caller.items.last;
    caller = await editor.edit(
        caller, sibling.id, textAnswer('saved before change'));
    // Change the source through a separate connection after the caller read it.
    await db.update('questions', {'content': 'Changed stem'},
        where: 'id=?', whereArgs: [sibling.questionId]);
    materializations = 0;
    final saved = await editor.edit(caller, editedId, textAnswer('latest'));
    expect(materializations, 1);
    expect(saved.revision, caller.revision + 2);
    expect(saved.items.first.payload, textAnswer('latest'));
    expect(saved.items.last.invalid, isTrue);
    expect(saved.items.last.view, isNull);
    expect(saved.items.last.payload, textAnswer('saved before change'));
    expect(saved.items.map((i) => i.id), caller.items.map((i) => i.id));
    final durable = (await repo.load('Bank', -1))!;
    expect(durable.revision, saved.revision);
    List<Object?> drafts(BatchPracticeSession state) => [
          for (final item in state.items)
            (item.id, item.payload, item.invalid, item.view?.stemText)
        ];
    expect(drafts(saved), drafts(durable));
    await expectLater(editor.edit(caller, editedId, null), throwsStateError);
    final cleared = await editor.edit(saved, editedId, null);
    expect(cleared.revision, saved.revision + 1);
    expect(cleared.items.first.payload, isNull);
    expect((await repo.load('Bank', -1))!.items.first.payload, isNull);

    await db.delete('questions',
        where: 'id=?', whereArgs: [questions.first.storageId]);
    final invalid =
        await editor.edit(cleared, editedId, textAnswer('too late'));
    expect(invalid.revision, cleared.revision + 1);
    expect(invalid.items.first.invalid, isTrue);
    expect(invalid.items.first.payload, isNull);
    await expectNoWrites();
  });

  for (final (count, expectedChunks) in [
    (8, [8]),
    (65, [64, 1]),
    (129, [64, 64, 1]),
  ]) {
    test('move, decide and immediate reveal read the $count-item round once',
        () async {
      var itemReads = 0;
      final chunks = <int>[];
      final observed = await observeSql((event) {
        if (event.sql.contains('FROM batch_practice_items ') &&
            event.sql.contains('ORDER BY position')) {
          itemReads++;
        }
        if (event.sql.contains('JOIN question_v2_payloads')) {
          chunks.add((event.arguments as List).length);
        }
      });
      void expectOneRead() {
        expect(itemReads, 1, reason: 'Source JOIN chunks: $chunks');
        expect(chunks, expectedChunks);
        itemReads = 0;
        chunks.clear();
      }

      final questions = [
        for (var i = 0; i < count; i++)
          await seed('source-$i', content: 'Stem $i')
      ];
      var round = await start(questions, manual: true);
      final target = round.items.first.id;
      round = await repo.edit(round, target, textAnswer('wrong'));
      final moved = await observed.move(round, count - 1);
      expectOneRead();
      expect(moved.revision, round.revision + 1);
      expect(moved.currentIndex, count - 1);
      await expectMatchesReload(moved);

      final review = await repo.freeze(moved);
      final decided =
          await observed.decide(review, target, true, manualGrade: 4);
      expectOneRead();
      expect(decided.revision, review.revision + 1);
      final item = decided.items.first;
      expect((item.original, item.finalCorrect, item.manualGrade),
          (PracticeVerdict.incorrect, true, 4));
      await expectMatchesReload(decided);
      final revised = await observed.decide(decided, target, false);
      expectOneRead();
      expect(revised.items.first.manualGrade, 4);
      await expectMatchesReload(revised);

      var immediate = await startImmediate(questions);
      final id = immediate.items.last.id;
      immediate = await repo.edit(immediate, id, textAnswer('2'));
      final revealed = await observed.revealItem(
          immediate, id, (verdict: PracticeVerdict.correct, feedback: ''),
          durationMs: -1);
      expectOneRead();
      expect(revealed.revision, immediate.revision + 1);
      expect(revealed.items.last.revealed, isTrue);
      expect(revealed.items.last.finalCorrect, isTrue);
      expect(await savedDuration(id), 0);
      await expectMatchesReload(revealed);
      await expectNoWrites();
    });
  }

  test('move and decide reconcile siblings atomically and reject stale callers',
      () async {
    var caller = await start([
      for (final id in ['target', 'changed', 'deleted', 'blank'])
        await seed(id, type: 3)
    ], manual: true);
    for (final item in caller.items.take(3)) {
      caller = await repo.edit(caller, item.id, textAnswer('saved'));
    }
    await db.update('questions', {'content': 'New stem'},
        where: 'id=?', whereArgs: ['changed']);
    await expectRollback(() => repo.move(caller, 4), throwsRangeError);
    final moved = await repo.move(caller, 2);
    expect(moved.revision, caller.revision + 2);
    expect(moved.currentIndex, 2);
    expect(moved.items[1].invalid, isTrue);
    expect(moved.items[1].view, isNull);
    expect(moved.items[1].payload, textAnswer('saved'));
    await expectMatchesReload(moved);
    await expectLater(
        repo.move(caller, 0), throwsA(isA<BatchPracticeConflict>()));

    final target = moved.items.first.id;
    final sibling = moved.items[2].id;
    final review = await repo.freeze(moved);
    final claimed = await repo.claim(
        review, [sibling], '656c8b40-c51c-42ff-b84b-b44c1a4612c5',
        retry: false);
    expect(claimed.items.first.aiState, BatchAiState.pending);
    await db.delete('questions', where: 'id=?', whereArgs: ['deleted']);
    // Fail the action's advance after the invalidation and item update.
    await db.execute('CREATE TRIGGER abort_decision BEFORE UPDATE OF revision '
        'ON batch_practice_sessions WHEN NEW.revision=${claimed.revision + 2} '
        "BEGIN SELECT RAISE(ABORT, 'synthetic decision failure'); END");
    await expectRollback(
        () => repo.decide(claimed, target, true, manualGrade: 2),
        throwsA(isA<DatabaseException>()));
    await db.execute('DROP TRIGGER abort_decision');
    await db.execute('CREATE TRIGGER ignore_decision BEFORE UPDATE OF '
        'final_correct ON batch_practice_items BEGIN SELECT RAISE(IGNORE); END');
    await expectRollback(() => repo.decide(claimed, target, true),
        throwsA(isA<BatchPracticeConflict>()));
    await db.execute('DROP TRIGGER ignore_decision');

    final decided = await repo.decide(claimed, target, true, manualGrade: 2);
    expect(decided.revision, claimed.revision + 2);
    expect(decided.items.first.aiState, BatchAiState.none);
    final deleted = decided.items[2];
    expect(deleted.invalid, isTrue);
    expect(deleted.view, isNull);
    expect(deleted.aiState, BatchAiState.none);
    expect(deleted.ticket, isNull);
    expect(deleted.payload, textAnswer('saved'));
    await expectMatchesReload(decided);
    await expectLater(repo.decide(claimed, target, false),
        throwsA(isA<BatchPracticeConflict>()));
    await expectLater(repo.decide(decided, decided.items.last.id, false),
        throwsA(isA<BatchPracticeConflict>()));
    final noOp = await repo.decide(decided, sibling, false);
    expect(noOp.revision, decided.revision);
    await expectMatchesReload(noOp);
    await db.delete('questions', where: 'id=?', whereArgs: ['target']);
    final invalid = await repo.decide(noOp, target, false, manualGrade: 1);
    expect(invalid.revision, noOp.revision + 1);
    final saved = invalid.items.first;
    expect((saved.invalid, saved.finalCorrect, saved.manualGrade),
        (true, true, 2));
    await expectMatchesReload(invalid);
    await expectNoWrites();
  });

  test('immediate reveal rolls back failures and reconciles siblings once',
      () async {
    var caller = await startImmediate([
      await seed('short', type: 3),
      await seed('changed'),
      await seed('blank'),
    ]);
    final id = caller.items.first.id;
    final sibling = caller.items[1].id;
    caller = await repo.edit(caller, id, textAnswer('student text'));
    caller = await repo.edit(caller, sibling, textAnswer('saved sibling'));
    // The stored item may already carry a decision. First reveal overwrites
    // it even when the new judgement has no binary result.
    await db.update('batch_practice_items', {'final_correct': 1},
        where: 'id=?', whereArgs: [id]);
    await db.update('questions', {'content': 'Changed source'},
        where: 'id=?', whereArgs: ['changed']);
    final reviewStates =
        await db.query('review_states', orderBy: 'question_id');
    final boundedFeedback = '${'🟢' * 2047}𠀋';
    final failed =
        (verdict: PracticeVerdict.failed, feedback: '${boundedFeedback}extra');
    final conflict = throwsA(isA<BatchPracticeConflict>());
    await db.update('questions', {'type': 'unreadable'},
        where: 'id=?', whereArgs: ['blank']);
    await expectRollback(
        () => repo.revealItem(caller, id, failed), throwsFormatException);
    await db.update('questions', {'type': 2},
        where: 'id=?', whereArgs: ['blank']);
    await expectRollback(
        () => repo.revealItem(caller, caller.items.last.id, failed), conflict);
    await expectRollback(
        () => repo.revealItem(caller, sibling, failed), conflict);
    await db.execute('CREATE TRIGGER abort_reveal BEFORE UPDATE OF revision '
        'ON batch_practice_sessions WHEN NEW.revision=${caller.revision + 2} '
        "BEGIN SELECT RAISE(ABORT, 'synthetic reveal failure'); END");
    await expectRollback(() => repo.revealItem(caller, id, failed),
        throwsA(isA<DatabaseException>()));
    await db.execute('DROP TRIGGER abort_reveal');
    await db.execute('CREATE TRIGGER ignore_reveal BEFORE UPDATE OF revealed '
        'ON batch_practice_items BEGIN SELECT RAISE(IGNORE); END');
    await expectRollback(() => repo.revealItem(caller, id, failed), conflict);
    await db.execute('DROP TRIGGER ignore_reveal');

    final revealed =
        await repo.revealItem(caller, id, failed, durationMs: 86400001);
    expect(revealed.revision, caller.revision + 2);
    final answer = revealed.items.first;
    expect(
        (answer.revealed, answer.settled, answer.original, answer.finalCorrect),
        (true, false, PracticeVerdict.failed, null));
    expect(answer.feedback, boundedFeedback);
    final changed = revealed.items[1];
    expect((changed.invalid, changed.view, changed.payload),
        (true, null, textAnswer('saved sibling')));
    await expectMatchesReload(revealed);
    await expectRollback(() => repo.revealItem(caller, id, failed), conflict);

    expect(await savedDuration(id), 86400000);
    final retried = await repo.revealItem(
        revealed, id, (verdict: PracticeVerdict.partial, feedback: 'partial'),
        durationMs: 42);
    expect(retried.revision, revealed.revision + 1);
    expect(retried.items.first.original, PracticeVerdict.partial);
    expect(retried.items.first.finalCorrect, isNull);
    expect(await savedDuration(id), 86400000);
    await expectMatchesReload(retried);
    await expectRollback(() => repo.revealItem(retried, id, failed), conflict);
    expect(
        await db.query('review_states', orderBy: 'question_id'), reviewStates);
    await expectNoWrites();
  });

  test('immediate text AI checks the saved revision before sending', () async {
    var caller = await startImmediate([await seed('short', type: 3)]);
    final id = caller.items.single.id;
    caller = await repo.edit(caller, id, textAnswer('first input'));
    final latest = await repo.edit(caller, id, textAnswer('latest input'));
    final inputs = <String>[];
    final command = BatchPracticeCommand(
      store: repo,
      preferences: () async =>
          (strategy: PracticeStrategy.smart, manualRating: false),
      ticketFactory: () => throw UnimplementedError(),
      selectQuestions: (_, __) => throw UnimplementedError(),
      judgeBatch: (_) => throw UnimplementedError(),
      judgeText: (_, __, input) async {
        inputs.add(input);
        return (verdict: PracticeVerdict.incorrect, feedback: 'feedback\uD800');
      },
    );
    await expectRollback(() => command.revealItem(caller, id, requestAi: true),
        throwsA(isA<BatchPracticeConflict>()));
    expect(inputs, isEmpty);
    final reference = await command.revealItem(latest, id);
    expect(reference.items.single.original, PracticeVerdict.none);
    expect(inputs, isEmpty);
    final saved = await command.revealItem(reference, id,
        requestAi: true, durationMs: 42);
    expect(inputs, ['latest input']);
    expect(saved.items.single.finalCorrect, isFalse);
    expect(await savedDuration(id), isNull);
    await expectMatchesReload(saved);
    await expectRollback(() => command.revealItem(saved, id, requestAi: true),
        throwsA(isA<BatchPracticeConflict>()));
    expect(inputs, ['latest input']);
    await expectNoWrites();
  });
}
