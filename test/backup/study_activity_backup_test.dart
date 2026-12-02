import 'package:shiroha_quiz/data/repositories/answer_attempt_repository.dart';
import 'package:shiroha_quiz/core/database/formal_practice_v40_schema.dart';
import 'package:shiroha_quiz/application/practice/practice_origin.dart';
import 'package:shiroha_quiz/application/practice/immediate_practice.dart';
import 'package:shiroha_quiz/application/practice/batch_practice.dart';
import 'package:shiroha_quiz/data/repositories/batch_practice_repository.dart';
import 'package:shiroha_quiz/data/repositories/practice_confirmation_repository.dart';
import 'package:shiroha_quiz/data/repositories/exact_question_materializer.dart';
import 'package:shiroha_quiz/domain/attempt/answer_attempt.dart';
import 'package:shiroha_quiz/data/models/persisted_question.dart';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:shiroha_quiz/core/database/database_helper.dart';
import 'package:shiroha_quiz/core/database/study_activity_v30_schema.dart';
import 'package:shiroha_quiz/data/repositories/backup_database_authority.dart';
import 'package:shiroha_quiz/data/repositories/backup_snapshot_repository.dart';
import 'package:shiroha_quiz/domain/backup/backup_failure.dart';
import 'package:shiroha_quiz/domain/backup/backup_manifest.dart';
import 'package:shiroha_quiz/domain/backup/backup_values.dart';
import 'package:shiroha_quiz/services/backup/backup_archive_io.dart';
import 'package:shiroha_quiz/services/backup/backup_disk_space.dart';
import 'package:shiroha_quiz/services/backup/backup_filesystem.dart';
import 'package:shiroha_quiz/services/backup/backup_restore_runtime.dart';
import 'package:shiroha_quiz/services/file_library/managed_file_storage_adapter.dart';

final class _Disk implements BackupDiskSpaceProbe {
  const _Disk();
  @override
  Future<int?> availableBytes(String path) async => 1 << 40;
}

final _invalid = throwsA(isA<BackupException>()
    .having((e) => e.failure, 'safe code', BackupFailure.databaseInvalid));

Future<void> _facts(Database db, String id, {String status = 'active'}) async {
  await db.insert(studyActivitySessionsTable, {
    'session_id': id,
    'scene': 'mockExam',
    'lifecycle_status': status,
    'started_at_utc_ms': 1000,
    'last_checkpoint_at_utc_ms': 100,
    'checkpoint_sequence': 1,
    'revision': 2,
    'ended_at_utc_ms': status == 'ended' ? 100 : null,
    'end_reason': status == 'ended' ? 'submitted' : null,
    'category_key': '["folder","Exact 数学"]',
    'content_id': 'deleted',
    'bank_name': 'deleted',
    'plan_id': 'stopped',
    'paper_id': 'deleted',
  });
  await db.insert(studyActivitySegmentsTable, {
    'segment_id': '$id-segment',
    'session_id': id,
    'sequence': 3,
    'local_date': '2026-10-05',
    'utc_offset_minutes': 330,
    'start_utc_ms': 90,
    'end_utc_ms': 99,
    'duration_ms': 59999,
  });
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temp;
  late Directory managed;
  late Directory restore;
  final helper = DatabaseHelper.instance;
  late BackupSnapshotRepository snapshots;
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfiNoIsolate;
  });
  setUp(() async {
    await DatabaseHelper.resetRuntimeProfileForTesting();
    temp = await Directory.systemTemp.createTemp('activity_b0_');
    final live = Directory(p.join(temp.path, 'live'))..createSync();
    managed = Directory(p.join(temp.path, 'managed'))..createSync();
    restore = Directory(p.join(temp.path, 'restore'))..createSync();
    DatabaseHelper.configureRuntimeProfile(DatabaseRuntimeProfile.explicitFile,
        databasePath: live.path);
    snapshots = BackupSnapshotRepository(databaseHelper: helper);
  });
  tearDown(() async {
    await DatabaseHelper.resetRuntimeProfileForTesting();
    await temp.delete(recursive: true);
  });
  BackupRestoreRuntime runtime() => BackupRestoreRuntime(
      databaseAuthority: SqliteBackupDatabaseAuthority(
          databaseHelper: helper, snapshotRepository: snapshots),
      snapshotRepository: snapshots,
      managedFileStorage: ManagedFileStorageAdapter(managedRoot: managed),
      restoreRoot: restore,
      managedFilesRoot: managed,
      diskSpaceProbe: const _Disk());
  Future<String> package(String path, int version, String name) async {
    final manifest = BackupManifest(
        packageVersion: 2,
        schemaVersion: version,
        createdAtUtc: DateTime.utc(2026),
        database: BackupDatabaseEntry(
            archivePath: BackupValues.databaseArchivePath,
            sizeBytes: File(path).lengthSync(),
            sha256: BackupFilesystem.sha256File(path)),
        managedFiles: const []);
    final json = p.join(temp.path, '$name.json');
    await File(json).writeAsString(manifest.encode());
    final result = p.join(temp.path, '$name.shiroha');
    await BackupArchiveIo.writeStoredPackage(
        packagePath: result,
        manifestPath: json,
        databasePath: path,
        files: const []);
    return result;
  }

  Future<void> seedBatchReview(Database db) async {
    await db.insert('questions', {
      'id': 'live-choice',
      'bank_name': 'B',
      'type': 0,
      'content': 'Synthetic choice',
      'options': '["One","Two"]',
      'standard_answer': 'A',
      'created_at': 100,
    });
    final choice =
        (await materializeExactQuestions(db, ['live-choice'], maxIds: 1))
            .single;
    await db.insert('batch_practice_sessions', {
      'id': 'session',
      'origin_key': PracticeOrigin.bank('B', null).key,
      'bank': 'B',
      'filter_type': -1,
      'strategy': 'smart',
      'manual_rating': 0,
      'phase': 'review',
      'current_index': 1,
      'revision': 5,
    });
    // A soft question reference also survives deletion of its source question.
    for (final item in [
      {
        'id': 'one',
        'position': 0,
        'original': 'correct',
        'ai_state': 'done',
        'feedback': 'Synthetic',
        'final_correct': 0
      },
      {
        'id': 'two',
        'position': 1,
        'ai_state': 'sending',
        'ticket': '5bf032ef-b1cb-47a6-a00f-cd4a1b809734'
      },
      {
        'id': 'three',
        'position': 2,
        'original': 'failed',
        'ai_state': 'failed',
        'feedback': 'Synthetic failure'
      },
      {'id': 'four', 'position': 3, 'invalid': 1}
    ]) {
      await db.insert('batch_practice_items', {
        ...item,
        'session_id': 'session',
        'question_id': 'source-${item['id']}',
        'fingerprint': 'a' * 64,
        'modality': 'text',
        'answered_at': 123,
        'payload': AnswerAttemptPayload.text(
            text: 'Synthetic draft ${item['position']}'),
      });
    }
    await db.insert('batch_practice_items', {
      'id': 'five',
      'session_id': 'session',
      'position': 4,
      'question_id': choice.storageId,
      'fingerprint': choice.practiceFingerprint,
      'modality': 'choice',
      'answered_at': 123,
      'payload': AnswerAttemptPayload.legacyChoice(labels: ['A']),
      'original': 'correct',
      'final_correct': 1,
    });
  }

  test(
      'v40 portable roundtrip retains immediate and batch settlement attribution',
      () async {
    final db = await helper.database;
    for (final id in ['formal-one', 'formal-two']) {
      await db.insert('questions', {
        'id': id,
        'bank_name': id == 'formal-one' ? 'B' : 'C',
        'type': 2,
        'content': 'Synthetic',
        'standard_answer': '2',
        'created_at': 100,
      });
      await db.insert('review_states', {'question_id': id});
    }
    final candidates = batchPracticeCandidates(await materializeExactQuestions(
        db, ['formal-two', 'formal-one'],
        maxIds: 2));
    const prefs = (strategy: PracticeStrategy.smart, manualRating: false);
    final repo = BatchPracticeRepository(helper.database);
    var batch = await repo.startFormal(
        PracticeOrigin.trainingNew('["uncategorized"]', 'source-content'),
        'Category',
        candidates,
        prefs,
        PracticeMode.batch);
    batch = await repo.edit(batch, batch.items.last.id,
        AnswerAttemptPayload.text(text: 'saved draft'));
    batch = await repo.move(batch, 1);
    var immediate = await repo.startFormal(
        PracticeOrigin.plan('B', 'source-plan'),
        'B',
        candidates,
        prefs,
        PracticeMode.immediate);
    final answered = immediate.items.first.id;
    immediate = await repo.edit(
        immediate, answered, AnswerAttemptPayload.text(text: '2'));
    immediate = await repo.revealItem(immediate, answered,
        (verdict: PracticeVerdict.correct, feedback: 'local'));
    immediate = await repo.confirmItem(immediate, answered, true, 3);
    final attributions = {answered: 'focused'};
    for (final (origin, kind) in [
      (PracticeOrigin.plan('B', 'batch-plan'), 'focused'),
      (PracticeOrigin.bank('B', 2), 'normal'),
    ]) {
      var completed = await repo.startFormal(
          origin, 'B', [candidates.last], prefs, PracticeMode.batch);
      final itemId = completed.items.single.id;
      completed = await repo.edit(
          completed, itemId, AnswerAttemptPayload.text(text: '2'));
      completed = await repo.freeze(completed);
      completed = (await repo.loadById(completed.id))!;
      completed = await repo.confirm(completed);
      expect(completed.phase, BatchPracticePhase.completed);
      attributions[itemId] = kind;
    }
    await db
        .insert('app_settings', {'key': 'practice_mode_v1', 'value': 'batch'});
    final before = {
      for (final table in [
        'batch_practice_sessions',
        'batch_practice_items',
        'answer_attempts',
        'practice_confirmations',
        'review_logs',
        'review_states',
      ])
        table: await db.query(table,
            orderBy:
                table == 'answer_attempts' || table == 'practice_confirmations'
                    ? 'attempt_id'
                    : table == 'review_states'
                        ? 'question_id'
                        : 'id'),
    };
    final archive = p.join(temp.path, 'formal-v40.shiroha');
    await runtime().exportTo(archive);
    await db.delete('batch_practice_sessions');
    await db.delete('answer_attempts');
    await db.delete('review_logs');
    await db.delete('review_states');
    final restoring = runtime();
    await restoring.prepareRestore(archive);
    expect(await db.query('batch_practice_sessions'), isEmpty);
    expect(await db.query('answer_attempts'), isEmpty);
    await restoring.commitPreparedRestore();
    final restored = await helper.database;
    for (final entry in before.entries) {
      expect(
          await restored.query(entry.key,
              orderBy: entry.key == 'answer_attempts' ||
                      entry.key == 'practice_confirmations'
                  ? 'attempt_id'
                  : entry.key == 'review_states'
                      ? 'question_id'
                      : 'id'),
          entry.value,
          reason: entry.key);
    }
    final resumed = (await BatchPracticeRepository(helper.database)
        .loadById(immediate.id))!;
    expect(resumed.origin!.key, immediate.origin!.key);
    expect(resumed.currentIndex, 1);
    expect(resumed.items.first.settled, isTrue);
    expect({
      for (final row in await restored.query('answer_attempts'))
        row['attempt_id'] as String: row['session_kind'] as String,
    }, attributions);
    expect(
        (await restored.query('app_settings',
                where: 'key=?', whereArgs: ['practice_mode_v1']))
            .single['value'],
        'batch');
  });

  test(
      'v38 portable restore preserves batch drafts, review progress and outstanding requests',
      () async {
    final db = await helper.database;
    await seedBatchReview(db);
    for (final (index, previousFailure) in [false, true].indexed) {
      final id = 'oversize-$index';
      await db.insert('questions', {
        'id': id,
        'type': 3,
        'content': 'Question',
        'standard_answer': 'Reference',
        'created_at': 100,
        'bank_name': 'B'
      });
      final question =
          (await materializeExactQuestions(db, [id], maxIds: 1)).single;
      await db.insert('batch_practice_items', {
        'id': id,
        'session_id': 'session',
        'position': 5 + index,
        'question_id': id,
        'fingerprint': question.practiceFingerprint,
        'modality': 'text',
        'payload': AnswerAttemptPayload.text(text: '汉' * 3000),
        'answered_at': 123,
        if (previousFailure) ...{'original': 'failed', 'ai_state': 'failed'}
      });
    }
    await db.insert('batch_practice_sessions', {
      'id': 'editing',
      'origin_key': PracticeOrigin.bank('drafts', 2).key,
      'bank': 'drafts',
      'filter_type': 2,
      'strategy': 'mixed',
      'manual_rating': 1,
    });
    await db.insert('batch_practice_items', {
      'id': 'draft',
      'session_id': 'editing',
      'position': 0,
      'question_id': 'edited-source',
      'fingerprint': 'b' * 64,
      'modality': 'text',
      'payload': AnswerAttemptPayload.text(text: 'Edited'),
      'answered_at': 456
    });
    final beforeSessions =
        await db.query('batch_practice_sessions', orderBy: 'id');
    final beforeItems = await db.query('batch_practice_items', orderBy: 'id');
    final archive = p.join(temp.path, 'batch.shiroha');
    await runtime().exportTo(archive);
    final manifest = await BackupArchiveIo.readManifestOnly(archive);
    expect(manifest.packageVersion, 2);
    expect(manifest.schemaVersion, formalPracticeSchemaVersion);
    await db.delete('batch_practice_sessions');
    expect(await db.query('batch_practice_items'), isEmpty);
    final restoring = runtime();
    await restoring.prepareRestore(archive);
    expect(await db.query('batch_practice_sessions'), isEmpty);
    await restoring.commitPreparedRestore();
    final restored = await helper.database;
    expect(await restored.query('batch_practice_sessions', orderBy: 'id'),
        beforeSessions);
    expect(await restored.query('batch_practice_items', orderBy: 'id'),
        beforeItems);
    expect(await restored.query('answer_attempts'), isEmpty);
    expect(await restored.query('review_logs'), isEmpty);
    expect(await restored.query('practice_confirmations'), isEmpty);
    final saved =
        (await BatchPracticeRepository(helper.database).load('B', -1))!;
    for (final item in saved.items.where((i) => i.id.startsWith('oversize-'))) {
      expect(item.exceedsAiBudget, isTrue);
      expect(item.pendingAi, isFalse);
      expect(item.retryableAi, isFalse);
      expect(item.finalCorrect, isNull);
    }
  });

  test(
      'v37 archive migrates in staging and retains immediate answers and receipts',
      () async {
    final db = await helper.database;
    await db.insert('questions', {
      'id': 'q',
      'bank_name': 'ordinary',
      'type': 2,
      'content': 'Synthetic',
      'options': '[]',
      'standard_answer': 'One',
      'created_at': 100
    });
    final question =
        (await materializeExactQuestions(db, ['q'], maxIds: 1)).single;
    PendingPracticeAnswer answer(String id) => PendingPracticeAnswer(
        id: id,
        bank: 'ordinary',
        filterType: 2,
        questionId: 'q',
        fingerprint: question.practiceFingerprint,
        revision: 1,
        modality: AnswerAttemptModality.text,
        payload: AnswerAttemptPayload.text(text: 'One'),
        strategy: PracticeStrategy.mixed,
        revealed: true,
        original: PracticeVerdict.correct,
        feedback: '',
        finalCorrect: true,
        answeredAt: 100);
    final immediate = ImmediatePracticeCommand(
        PracticeConfirmationRepository(helper.database));
    final settled = answer('settled');
    await immediate.save(settled);
    await immediate.confirm(settled);
    final waiting = answer('waiting');
    await immediate.save(waiting);
    final path = p.join(temp.path, 'real-v37.db');
    await snapshots.createSanitizedSnapshot(path);
    final legacy = await databaseFactory.openDatabase(path);
    await legacy.execute('DROP TABLE batch_practice_items');
    await legacy.execute('DROP TABLE batch_practice_sessions');
    await legacy.setVersion(37);
    await legacy.close();
    final archive = await package(path, 37, 'pre-batch');
    await immediate.discard(waiting.id, 1);
    await seedBatchReview(db);
    final restoring = runtime();
    await restoring.prepareRestore(archive);
    expect(await immediate.pending(waiting.bank, waiting.filterType), isNull);
    expect(await db.query('batch_practice_sessions'), hasLength(1));
    await restoring.commitPreparedRestore();
    final restored = await helper.database;
    expect(await restored.getVersion(), formalPracticeSchemaVersion);
    expect(await restored.query('batch_practice_sessions'), hasLength(1));
    expect(await restored.query('batch_practice_items'), hasLength(1));
    final migrated = await BatchPracticeRepository(helper.database)
        .findUnfinished(PracticeOrigin.bank(waiting.bank, waiting.filterType),
            PracticeMode.immediate);
    expect(migrated!.items.single.id, waiting.id);
    expect(migrated.items.single.payload, waiting.payload);
    final resumed = ImmediatePracticeCommand(
        PracticeConfirmationRepository(helper.database));
    expect(await resumed.pending(waiting.bank, waiting.filterType), isNull);
    expect(await resumed.confirm(settled), (grade: 3, newlySettled: false));
    expect(await restored.query('answer_attempts'), hasLength(1));
    expect(await restored.query('review_logs'), hasLength(1));
  });

  test('staged pre-v38 database cannot supply pre-existing batch answers',
      () async {
    final live = await helper.database;
    await seedBatchReview(live);
    final path = p.join(temp.path, 'mismatched-version.db');
    await snapshots.createSanitizedSnapshot(path);
    final candidate = await databaseFactory.openDatabase(path);
    await candidate.setVersion(37);
    await candidate.close();
    final archive = await package(path, 37, 'mismatched-version');
    await expectLater(runtime().prepareRestore(archive), _invalid);
    expect(await live.getVersion(), formalPracticeSchemaVersion);
    expect(await live.query('batch_practice_items'), hasLength(5));
  });

  for (final corrupt in {
    'order': "DELETE FROM batch_practice_items WHERE position=1",
    'cursor': "UPDATE batch_practice_sessions SET current_index=10",
    'unexpected schema object':
        "CREATE INDEX unexpected_batch_feedback ON batch_practice_items(feedback)",
    'payload': "UPDATE batch_practice_items SET payload='{}' WHERE position=0",
    'unknown choice':
        '''UPDATE batch_practice_items SET payload='{"version":1,"kind":"legacy_choice","labels":["Z"]}' WHERE position=4''',
    'extra payload field':
        '''UPDATE batch_practice_items SET payload='{"version":1,"kind":"text","text":"answer","extra":"x"}' WHERE position=3''',
    'repeated choice':
        '''UPDATE batch_practice_items SET payload='{"version":1,"kind":"legacy_choice","labels":["A","A"]}' WHERE position=4''',
    'strategy': "UPDATE batch_practice_sessions SET strategy='mixed'",
    'phase': "UPDATE batch_practice_sessions SET phase='completed'"
  }.entries) {
    test('v38 refuses invalid batch ${corrupt.key} before live swap', () async {
      final live = await helper.database;
      await seedBatchReview(live);
      final path = p.join(temp.path, 'rejected.db');
      await snapshots.createSanitizedSnapshot(path);
      final candidate = await databaseFactory.openDatabase(path);
      await candidate.execute(corrupt.value);
      await candidate.close();
      final archive =
          await package(path, formalPracticeSchemaVersion, 'corrupt-batch');
      final before =
          await live.query('batch_practice_items', orderBy: 'position');
      await expectLater(runtime().prepareRestore(archive), _invalid);
      expect(await live.query('batch_practice_items', orderBy: 'position'),
          before);
      expect(await live.query('answer_attempts'), isEmpty);
    });
  }

  test('completed batch restore replays once and rejects a mismatched receipt',
      () async {
    final db = await helper.database;
    await db.insert('questions', {
      'id': 'fill',
      'bank_name': 'B',
      'type': 2,
      'content': 'Synthetic fill',
      'options': '[]',
      'standard_answer': 'One',
      'created_at': 100,
    });
    final repo = BatchPracticeRepository(helper.database);
    var session = await repo.start(
        'B',
        2,
        batchPracticeCandidates(
            await materializeExactQuestions(db, ['fill'], maxIds: 1)),
        (strategy: PracticeStrategy.mixed, manualRating: false));
    final itemId = session.items.single.id;
    session = await repo.edit(
        session, itemId, AnswerAttemptPayload.text(text: 'Two'));
    session = await repo.freeze(session);
    expect(session.items.single.original, PracticeVerdict.incorrect);
    session = await repo.decide(session, itemId, true);
    session = await repo.confirm(session);
    expect(session.phase, BatchPracticePhase.completed);

    // Removing the source preserves formal history and its completed card.
    await db.delete('questions', where: 'id=?', whereArgs: ['fill']);
    final good = p.join(temp.path, 'completed.shiroha');
    await runtime().exportTo(good);
    final badPath = p.join(temp.path, 'bad-receipt.db');
    await snapshots.createSanitizedSnapshot(badPath);
    final badDb = await databaseFactory.openDatabase(badPath);
    await badDb.update('practice_confirmations', {'grade': 1},
        where: 'attempt_id=?', whereArgs: [itemId]);
    await badDb.close();
    final bad =
        await package(badPath, formalPracticeSchemaVersion, 'bad-receipt');
    await expectLater(runtime().prepareRestore(bad), _invalid);
    expect((await db.query('practice_confirmations')).single['grade'], 3);

    final missing = await databaseFactory.openDatabase(badPath);
    await missing.delete('practice_confirmations');
    await missing.delete('answer_attempts');
    await missing.close();
    final missingAttempt =
        await package(badPath, formalPracticeSchemaVersion, 'missing-attempt');
    await expectLater(runtime().prepareRestore(missingAttempt), _invalid);
    expect((await db.query('answer_attempts')).single['attempt_id'], itemId);

    final restoring = runtime();
    await restoring.prepareRestore(good);
    await restoring.commitPreparedRestore();
    final reopened = BatchPracticeRepository(helper.database);
    final loaded = (await reopened.load('B', 2))!;
    expect(
        (await reopened.confirm(loaded)).phase, BatchPracticePhase.completed);
    final restored = await helper.database;
    expect(
        (await restored.query('answer_attempts')).single['attempt_id'], itemId);
    final receipt = (await restored.query('practice_confirmations')).single;
    expect(receipt['attempt_id'], itemId);
    expect(receipt['grade'], 3);
    expect(receipt['original'], 'incorrect');

    await seedBatchReview(restored);
    await AnswerAttemptRepository(databaseHelper: helper).clearAllData();
    expect(await reopened.load('B', 2), isNull);
    expect((await reopened.load('B', -1))!.phase, BatchPracticePhase.review);
    expect(await restored.query('answer_attempts'), isEmpty);
    expect(await restored.query('practice_confirmations'), isEmpty);
  });

  test('P1 v36 migration, rollback, archive restore and duplicate confirmation',
      () async {
    var db = await helper.database;
    await db.insert('questions', {
      'id': 'synthetic-p1',
      'bank_name': 'P1',
      'type': 2,
      'content': '1+1',
      'options': '[]',
      'standard_answer': '2',
      'created_at': 100
    });
    await db.insert('review_states', {'question_id': 'synthetic-p1'});
    await db.execute('DROP TABLE batch_practice_items');
    await db.execute('DROP TABLE batch_practice_sessions');
    await db.execute('DROP TABLE practice_confirmations');
    await db.execute('DROP TABLE practice_pending');
    await db.setVersion(36);
    await helper.close();
    db = await helper.database;
    expect(await db.getVersion(), formalPracticeSchemaVersion);
    expect(await db.query('practice_pending'), isEmpty);
    var command = ImmediatePracticeCommand(
        PracticeConfirmationRepository(helper.database));
    final question =
        (await materializeExactQuestions(db, ['synthetic-p1'], maxIds: 1))
            .single;
    PendingPracticeAnswer draft(String id) => PendingPracticeAnswer(
        id: id,
        bank: 'P1',
        filterType: 2,
        questionId: question.storageId,
        fingerprint: question.practiceFingerprint,
        revision: 1,
        modality: AnswerAttemptModality.text,
        payload: AnswerAttemptPayload.text(text: '2'),
        strategy: PracticeStrategy.mixed,
        revealed: true,
        original: PracticeVerdict.incorrect,
        feedback: 'Synthetic judgement',
        finalCorrect: true,
        answeredAt: 123,
        durationMs: 50);
    final first = draft('presentation-one');
    await command.save(first);
    // Fault after the Attempt, FSRS state and ReviewLog writes.
    await db.execute(
        """CREATE TRIGGER stop_receipt BEFORE INSERT ON practice_confirmations
        BEGIN SELECT RAISE(ABORT,'synthetic interruption'); END""");
    await expectLater(
        command.confirm(first), throwsA(isA<DatabaseException>()));
    for (final table in [
      'answer_attempts',
      'review_logs',
      'practice_confirmations'
    ]) {
      expect(await db.query(table), isEmpty, reason: table);
    }
    expect((await db.query('review_states')).single['reps'], 0);
    expect((await command.pending('P1', 2))?.id, first.id);
    await db.execute('DROP TRIGGER stop_receipt');
    final concurrent =
        await Future.wait([command.confirm(first), command.confirm(first)]);
    expect(
        concurrent,
        unorderedEquals(
            [(grade: 3, newlySettled: true), (grade: 3, newlySettled: false)]));
    final second = draft('presentation-two');
    await command.save(second);
    await command
        .setPreferences((strategy: PracticeStrategy.mixed, manualRating: true));
    final archive = p.join(temp.path, 'immediate.shiroha');
    await runtime().exportTo(archive);
    await command.discard(second.id, 1);
    final restoring = runtime();
    await restoring.prepareRestore(archive);
    await restoring.commitPreparedRestore();
    db = await helper.database;
    await expectLater(
        command.discard(second.id, 1), throwsA(isA<DatabaseException>()));
    command = ImmediatePracticeCommand(
        PracticeConfirmationRepository(helper.database));
    final resumed = (await command.pending('P1', 2))!;
    expect(resumed.payload, second.payload);
    expect(resumed.finalCorrect, true);
    expect(resumed.original, PracticeVerdict.incorrect);
    expect((await command.preferences()).manualRating, true);
    expect(await command.confirm(first), (grade: 3, newlySettled: false));
    await expectLater(command.confirm(first, manualGrade: 2), throwsStateError);
    expect(await command.confirm(resumed, manualGrade: 4),
        (grade: 4, newlySettled: true));
    expect((await db.query('review_states')).single['reps'], 2);
    expect(
        (await db.query('review_logs', orderBy: 'grade'))
            .map((r) => r['grade']),
        [3, 4]);
    expect(await db.query('answer_attempts'), hasLength(2));
    expect(await db.query('practice_confirmations'), hasLength(2));
    expect(await command.pending('P1', 2), isNull);
  });
  for (final corruptSettings in [true, false]) {
    test(
        'P1 rejects unreadable ${corruptSettings ? 'preferences' : 'draft payload'} before B0 swap',
        () async {
      final live = await helper.database;
      await live.insert('questions', {
        'id': 'kept',
        'bank_name': 'P1',
        'type': 2,
        'content': '1+1',
        'options': '[]',
        'standard_answer': '2',
        'created_at': 1,
      });
      final command = ImmediatePracticeCommand(
          PracticeConfirmationRepository(helper.database));
      final question =
          (await materializeExactQuestions(live, ['kept'], maxIds: 1)).single;
      await command.setPreferences(
          (strategy: PracticeStrategy.self, manualRating: false));
      await command.save(PendingPracticeAnswer(
          id: 'pending',
          bank: 'P1',
          filterType: -1,
          questionId: question.storageId,
          fingerprint: question.practiceFingerprint,
          revision: 1,
          modality: AnswerAttemptModality.text,
          payload: AnswerAttemptPayload.text(text: '2'),
          strategy: PracticeStrategy.self,
          revealed: false,
          original: PracticeVerdict.none,
          feedback: '',
          finalCorrect: null,
          answeredAt: 123));
      final path = p.join(temp.path, 'candidate.db');
      await snapshots.createSanitizedSnapshot(path);
      final candidate = await databaseFactory.openDatabase(path);
      if (corruptSettings) {
        await candidate.update('app_settings',
            {'value': '{"strategy":"self","manual_rating":"false"}'},
            where: 'key=?', whereArgs: ['practice_preferences_v1']);
      } else {
        await candidate.update('practice_pending', {
          'payload': AnswerAttemptPayload.choice(optionIds: ['a'])
        });
      }
      await candidate.close();
      final archive =
          await package(path, DatabaseHelper.databaseVersion, 'malformed');
      await expectLater(runtime().prepareRestore(archive), _invalid);
      expect((await command.preferences()).strategy, PracticeStrategy.self);
      expect((await command.pending('P1', null))!.payload,
          AnswerAttemptPayload.text(text: '2'));
      expect(await live.query('answer_attempts'), isEmpty);
    });
  }

  test(
      'snapshot closes active/paused only in copy, keeping segments and live facts',
      () async {
    final live = await helper.database;
    await _facts(live, 'active');
    await _facts(live, 'paused', status: 'paused');
    await _facts(live, 'ended', status: 'ended');
    final before =
        await live.query(studyActivitySessionsTable, orderBy: 'session_id');
    final segments =
        await live.query(studyActivitySegmentsTable, orderBy: 'session_id');
    final path = p.join(temp.path, 'snapshot.db');
    final snap = await snapshots.createSanitizedSnapshot(path);
    expect(snap.schemaVersion, DatabaseHelper.databaseVersion);
    final copy = await databaseFactory.openDatabase(path);
    try {
      for (final row in await copy.query(studyActivitySessionsTable)) {
        expect(row['ended_at_utc_ms'], 100);
        expect(row['checkpoint_sequence'], 1);
        expect(row['revision'], row['session_id'] == 'ended' ? 2 : 3);
        expect(row['end_reason'],
            row['session_id'] == 'ended' ? 'submitted' : 'snapshotInterrupted');
      }
      expect(
          await copy.query(studyActivitySegmentsTable, orderBy: 'session_id'),
          segments);
      await snapshots.validateScrubInvariantsOn(copy);
    } finally {
      await copy.close();
    }
    expect(await live.query(studyActivitySessionsTable, orderBy: 'session_id'),
        before);
    expect(await live.query(studyActivitySegmentsTable, orderBy: 'session_id'),
        segments);
  });

  test(
      'v30 package2 roundtrip preserves soft context and duration/offset facts',
      () async {
    final live = await helper.database;
    await _facts(live, 's');
    final segment = (await live.query(studyActivitySegmentsTable)).single;
    final file = p.join(temp.path, 'roundtrip.shiroha');
    await runtime().exportTo(file);
    final manifest = await BackupArchiveIo.readManifestOnly(file);
    expect(manifest.packageVersion, 2);
    expect(manifest.schemaVersion, DatabaseHelper.databaseVersion);
    await live.delete(studyActivitySessionsTable);
    final restoring = runtime();
    await restoring.prepareRestore(file);
    await restoring.commitPreparedRestore();
    final restored = await helper.database;
    expect(
        (await restored.query(studyActivitySessionsTable)).single['end_reason'],
        'snapshotInterrupted');
    expect(
        (await restored.query(studyActivitySessionsTable)).single['content_id'],
        'deleted');
    expect((await restored.query(studyActivitySegmentsTable)).single, segment);
    expect(await restored.query('questions'), isEmpty);
    await validateStudyActivityV30Data(restored);
  });

  for (final corruption in [
    'active-owner',
    'matrix',
    'category',
    'date',
    'negative-duration',
    'orphan',
    'index',
    'fifth-scene'
  ]) {
    test('portable $corruption rejected before swap; source/live unchanged',
        () async {
      final live = await helper.database;
      await _facts(live, 'keep', status: 'ended');
      final path = p.join(temp.path, '$corruption.db');
      await snapshots.createSanitizedSnapshot(path);
      final candidate = await databaseFactory.openDatabase(path);
      await candidate.execute('PRAGMA foreign_keys=OFF');
      await candidate.execute('PRAGMA ignore_check_constraints=ON');
      switch (corruption) {
        case 'active-owner':
          await candidate.update(studyActivitySessionsTable, {
            'lifecycle_status': 'active',
            'end_reason': null,
            'ended_at_utc_ms': null
          });
        case 'matrix':
          await candidate.update(studyActivitySessionsTable,
              {'lifecycle_status': 'interrupted', 'end_reason': 'submitted'});
        case 'category':
          await candidate.update(studyActivitySessionsTable,
              {'category_key': '[ "uncategorized" ]'});
        case 'date':
          await candidate
              .update(studyActivitySegmentsTable, {'local_date': '2026-02-30'});
        case 'negative-duration':
          await candidate
              .update(studyActivitySegmentsTable, {'duration_ms': -1});
        case 'orphan':
          await candidate
              .update(studyActivitySegmentsTable, {'session_id': 'missing'});
        case 'index':
          await candidate.execute('DROP INDEX idx_study_activity_local_date');
        case 'fifth-scene':
          await candidate.update(
              studyActivitySessionsTable, {'scene': 'singleQuestionStudy'});
      }
      final sourceRows = [
        await candidate.query(studyActivitySessionsTable),
        await candidate.query(studyActivitySegmentsTable)
      ];
      await candidate.close();
      final file = await package(path, 30, corruption);
      await expectLater(runtime().prepareRestore(file), _invalid);
      final original = await helper.database;
      expect(
          (await original.query(studyActivitySessionsTable))
              .single['session_id'],
          'keep');
      final probe = await databaseFactory.openDatabase(path);
      expect([
        await probe.query(studyActivitySessionsTable),
        await probe.query(studyActivitySegmentsTable)
      ], sourceRows);
      await probe.close();
    });
  }

  test(
      'invalid live active matrix fails export rather than being sanitized into valid state',
      () async {
    final db = await helper.database;
    await _facts(db, 'bad');
    await db.execute('PRAGMA ignore_check_constraints=ON');
    await db.update(studyActivitySessionsTable, {'end_reason': 'exited'});
    final before = await db.query(studyActivitySessionsTable);
    final path = p.join(temp.path, 'rejected.db');
    await expectLater(snapshots.createSanitizedSnapshot(path), _invalid);
    expect(await File(path).exists(), isFalse);
    expect(await db.query(studyActivitySessionsTable), before);
  });

  test(
      'old v29 staged migration empty Activity, source stays v29 until copy swap',
      () async {
    final live = await helper.database;
    await _facts(live, 'keep', status: 'ended');
    final path = p.join(temp.path, 'v29.db');
    await snapshots.createSanitizedSnapshot(path);
    final old = await databaseFactory.openDatabase(path);
    await old.delete(studyActivitySessionsTable);
    await old.execute('DROP TABLE study_activity_segments');
    await old.execute('DROP TABLE study_activity_sessions');
    await old.setVersion(29);
    await old.close();
    final file = await package(path, 29, 'legacy');
    final restoring = runtime();
    await restoring.prepareRestore(file);
    expect((await live.query(studyActivitySessionsTable)).single['session_id'],
        'keep');
    final source = await databaseFactory.openDatabase(path);
    expect(await source.getVersion(), 29);
    await source.close();
    await restoring.commitPreparedRestore();
    final restored = await helper.database;
    expect(await restored.getVersion(), DatabaseHelper.databaseVersion);
    expect(await restored.query(studyActivitySessionsTable), isEmpty);
    expect(await restored.query(studyActivitySegmentsTable), isEmpty);
  });
}
