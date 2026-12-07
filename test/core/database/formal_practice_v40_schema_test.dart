import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shiroha_quiz/application/practice/batch_practice.dart';
import 'package:shiroha_quiz/application/practice/practice_origin.dart';
import 'package:shiroha_quiz/core/database/batch_practice_v38_schema.dart';
import 'package:shiroha_quiz/core/database/database_helper.dart';
import 'package:shiroha_quiz/core/database/formal_practice_v40_schema.dart';
import 'package:shiroha_quiz/data/models/persisted_question.dart';
import 'package:shiroha_quiz/data/repositories/batch_practice_backup_validator.dart';
import 'package:shiroha_quiz/data/repositories/batch_practice_repository.dart';
import 'package:shiroha_quiz/data/repositories/exact_question_materializer.dart';
import 'package:shiroha_quiz/domain/attempt/answer_attempt.dart';
import 'package:shiroha_quiz/domain/backup/backup_values.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temp;
  final helper = DatabaseHelper.instance;
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfiNoIsolate;
  });
  setUp(() async {
    await DatabaseHelper.resetRuntimeProfileForTesting();
    temp = await Directory.systemTemp.createTemp('formal-v40-migration-');
  });
  tearDown(() async {
    await DatabaseHelper.resetRuntimeProfileForTesting();
    await temp.delete(recursive: true);
  });

  test('v39 with missing round tables fails before upgrading', () async {
    final path = p.join(temp.path, 'missing.db');
    final db = await helper.openPathForTesting(path);
    await db.execute('DROP TABLE batch_practice_items');
    await db.execute('DROP TABLE batch_practice_sessions');
    await db.setVersion(39);
    await db.close();
    await expectLater(
        helper.openPathForTesting(path), throwsA(isA<FormatException>()));
    final unchanged = await databaseFactory.openDatabase(path);
    try {
      expect(await unchanged.getVersion(), 39);
      expect(
          await unchanged.query('sqlite_master',
              where: 'name = ?', whereArgs: ['batch_practice_sessions']),
          isEmpty);
    } finally {
      await unchanged.close();
    }
  });

  test(
      'v39 upgrades both legacy modes preserving original identities and state',
      () async {
    final path = p.join(temp.path, 'legacy.db');
    var db = await helper.openPathForTesting(path);
    await db.insert('questions', {
      'id': 'legacy-q',
      'bank_name': 'Bank',
      'type': 3,
      'content': 'Synthetic question',
      'standard_answer': 'Synthetic answer',
      'created_at': 100,
    });
    final fingerprint =
        (await materializeExactQuestions(db, ['legacy-q'], maxIds: 1))
            .single
            .practiceFingerprint;
    await db.execute('DROP TABLE batch_practice_items');
    await db.execute('DROP TABLE batch_practice_sessions');
    await createBatchPracticeSchema(db);
    await db.insert('batch_practice_sessions', {
      'id': 'legacy-batch',
      'bank': 'Bank',
      'filter_type': -1,
      'strategy': 'smart',
      'manual_rating': 0,
      'phase': 'review',
      'revision': 5,
    });
    const ticket = '11111111-1111-1111-1111-111111111111';
    final payload = AnswerAttemptPayload.text(text: 'Synthetic entered text');
    await db.insert('batch_practice_items', {
      'id': 'batch-presentation',
      'session_id': 'legacy-batch',
      'position': 0,
      'question_id': 'legacy-q',
      'fingerprint': fingerprint,
      'modality': 'text',
      'payload': payload,
      'answered_at': 101,
      'ai_state': 'sending',
      'ticket': ticket,
    });
    await db.insert('practice_pending', {
      'id': 'immediate-presentation',
      'bank': 'Bank',
      'filter_type': -1,
      'question_id': 'legacy-q',
      'fingerprint': fingerprint,
      'revision': 7,
      'payload': payload,
      'modality': 'text',
      'strategy': 'mixed',
      'revealed': 1,
      'original': 'none',
      'feedback': 'Synthetic feedback',
      'final_correct': 0,
      'answered_at': 102,
      'duration_ms': 1234,
    });
    await db.insert('app_settings', {
      'key': 'practice_preferences_v1',
      'value': '{"strategy":"smart","manual_rating":true}'
    });
    await db.execute('DROP INDEX idx_questions_bank_page');
    await db.setVersion(39);
    await db.close();
    db = await helper.openPathForTesting(path);
    try {
      expect(await db.getVersion(), formalPracticeSchemaVersion);
      expect(
          (await db.rawQuery('PRAGMA index_list(questions)'))
              .map((r) => r['name']),
          contains('idx_questions_bank_page'));
      expect(BackupValues.currentSchemaVersion, formalPracticeSchemaVersion);
      final repo = BatchPracticeRepository(Future.value(db));
      final origin = PracticeOrigin.bank('Bank', null);
      final batch = (await repo.findUnfinished(origin, PracticeMode.batch))!;
      expect(batch.id, 'legacy-batch');
      expect(batch.revision, 5);
      expect(batch.phase, BatchPracticePhase.review);
      expect(batch.items.single.id, 'batch-presentation');
      expect(batch.items.single.ticket, ticket);
      expect(batch.items.single.aiState, BatchAiState.sending);
      final immediate =
          (await repo.findUnfinished(origin, PracticeMode.immediate))!;
      expect(immediate.id, isNot(batch.id));
      expect(immediate.revision, 7);
      expect(immediate.manualRating, isTrue);
      expect(immediate.items.single.id, 'immediate-presentation');
      expect(immediate.items.single.modality, AnswerAttemptModality.text);
      expect(immediate.items.single.payload, payload);
      expect(immediate.items.single.revealed, isTrue);
      expect(immediate.items.single.finalCorrect, isFalse);
      expect(immediate.items.single.feedback, 'Synthetic feedback');
      final stored = (await db.query('batch_practice_items',
              where: 'id=?', whereArgs: ['immediate-presentation']))
          .single;
      expect(stored['answered_at'], 102);
      expect(stored['duration_ms'], 1234);
      expect(
          (await repo.findUnfinished(origin, PracticeMode.batch,
                  id: immediate.id))!
              .id,
          immediate.id);
      expect(await db.query('practice_pending'), isEmpty);
      expect(await db.query('answer_attempts'), isEmpty);
      expect(await db.query('review_logs'), isEmpty);
      await validateFormalPracticeSchema(db);
      await validateBatchPracticeData(db);
    } finally {
      await db.close();
    }
  });
}
