import 'dart:convert';

import '../../application/practice/immediate_practice.dart';
import '../../core/database/sqflite_runtime.dart';
import '../../domain/attempt/answer_attempt.dart';
import '../../domain/review/practice_rating.dart';
import '../models/persisted_question.dart';
import 'exact_question_materializer.dart';

final class PracticeConfirmationRepository
    implements PracticeConfirmationStore {
  PracticeConfirmationRepository(this._database);
  // Bound to this composition. A pre-restore callback cannot acquire the replacement DB.
  final Future<Database> _database;
  static const _settingsKey = 'practice_preferences_v1';
  static final _conflict = StateError('作答已变化，请重新进入练习');

  @override
  Future<PracticePreferences> preferences() async {
    final db = await _database;
    final rows = await db
        .query('app_settings', where: 'key=?', whereArgs: [_settingsKey]);
    if (rows.isEmpty) {
      return (strategy: PracticeStrategy.smart, manualRating: false);
    }
    final value = jsonDecode(rows.single['value'] as String) as Map;
    return (
      strategy: PracticeStrategy.values.byName(value['strategy'] as String),
      manualRating: value['manual_rating'] as bool
    );
  }

  @override
  Future<void> setPreferences(PracticePreferences value) async {
    final db = await _database;
    await db.insert(
        'app_settings',
        {
          'key': _settingsKey,
          'value': jsonEncode({
            'strategy': value.strategy.name,
            'manual_rating': value.manualRating
          })
        },
        conflictAlgorithm: ConflictAlgorithm.replace);
  }

  @override
  Future<PendingPracticeAnswer?> pending(String bank, int filterType) async {
    final db = await _database;
    final rows = await db.query('practice_pending',
        where: 'bank=? AND filter_type=?', whereArgs: [bank, filterType]);
    return rows.isEmpty ? null : _decode(rows.single);
  }

  PendingPracticeAnswer _decode(Map<String, Object?> row) =>
      PendingPracticeAnswer(
          id: row['id'] as String,
          bank: row['bank'] as String,
          filterType: row['filter_type'] as int,
          questionId: row['question_id'] as String,
          fingerprint: row['fingerprint'] as String,
          revision: row['revision'] as int,
          modality:
              AnswerAttemptModality.fromDbValue(row['modality'] as String),
          payload: row['payload'] as String?,
          strategy: PracticeStrategy.values.byName(row['strategy'] as String),
          revealed: row['revealed'] == 1,
          original: PracticeVerdict.values.byName(row['original'] as String),
          feedback: row['feedback'] as String,
          finalCorrect: switch (row['final_correct']) {
            1 => true,
            0 => false,
            _ => null
          },
          answeredAt: row['answered_at'] as int,
          durationMs: row['duration_ms'] as int?);

  @override
  Future<void> save(PendingPracticeAnswer answer) async {
    final db = await _database;
    final data = {
      'revision': answer.revision,
      'payload': answer.payload,
      'modality': answer.modality.name,
      'strategy': answer.strategy.name,
      'revealed': answer.revealed ? 1 : 0,
      'original': answer.original.name,
      'feedback': answer.feedback,
      'final_correct':
          answer.finalCorrect == null ? null : (answer.finalCorrect! ? 1 : 0),
      'answered_at': answer.answeredAt,
      'duration_ms': answer.durationMs,
    };
    if (answer.revision == 1) {
      await db.transaction((txn) async {
        if ((await txn.query('practice_confirmations',
                where: 'attempt_id=?', whereArgs: [answer.id]))
            .isNotEmpty) {
          throw _conflict;
        }
        await txn.insert('practice_pending', {
          ...data,
          'id': answer.id,
          'bank': answer.bank,
          'filter_type': answer.filterType,
          'question_id': answer.questionId,
          'fingerprint': answer.fingerprint
        });
      });
    } else if (await db.update('practice_pending', data,
            where: 'id=? AND revision=?',
            whereArgs: [answer.id, answer.revision - 1]) !=
        1) {
      throw _conflict;
    }
  }

  @override
  Future<void> discard(String id, int revision) async {
    final db = await _database;
    if (await db.delete('practice_pending',
            where: 'id=? AND revision=?', whereArgs: [id, revision]) !=
        1) {
      throw _conflict;
    }
  }

  @override
  Future<void> settle(String id, int revision, int grade, bool correct) async {
    final db = await _database;
    await db.transaction((txn) async {
      final receipts =
          await txn.rawQuery('''SELECT c.revision,c.grade,a.correctness
        FROM practice_confirmations c JOIN answer_attempts a ON a.attempt_id=c.attempt_id
        WHERE c.attempt_id=?''', [id]);
      if (receipts.isNotEmpty) {
        final prior = receipts.single;
        if (prior['revision'] != revision ||
            prior['grade'] != grade ||
            prior['correctness'] != (correct ? 1 : 0)) {
          throw _conflict;
        }
        return;
      }
      final rows = await txn.query('practice_pending',
          where: 'id=? AND revision=?', whereArgs: [id, revision]);
      if (rows.isEmpty) throw _conflict;
      final answer = _decode(rows.single);
      if (!answer.revealed ||
          answer.finalCorrect != correct ||
          answer.payload == null) {
        throw _conflict;
      }
      final question =
          (await materializeExactQuestions(txn, [answer.questionId], maxIds: 1))
              .single;
      if (question.practiceFingerprint != answer.fingerprint) throw _conflict;
      AnswerAttemptPayload.validateForModality(
          answer.modality, answer.payload!);
      final state = await txn.query('review_states',
          where: 'question_id=?', whereArgs: [answer.questionId]);
      if (state.length != 1) throw _conflict;
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final attempt = AnswerAttempt(
          attemptId: id,
          questionId: answer.questionId,
          sessionKind: AnswerAttemptSessionKind.normal,
          modality: answer.modality,
          answerPayloadJson: answer.payload!,
          correctness: correct,
          answeredAt: answer.answeredAt,
          durationMs: answer.durationMs);
      await txn.insert('answer_attempts', attempt.toMap());
      await txn.update('review_states',
          calculatePracticeReviewState(state.single, grade, now),
          where: 'question_id=?', whereArgs: [answer.questionId]);
      await txn.insert('review_logs', {
        'id': id,
        'question_id': answer.questionId,
        'grade': grade,
        'llm_score': 0.0,
        'review_time': now,
        'duration_ms': 0
      });
      await txn.insert('practice_confirmations', {
        'attempt_id': id,
        'revision': revision,
        'grade': grade,
        'strategy': answer.strategy.name,
        'original': answer.original.name,
        'feedback': answer.feedback
      });
      await txn.delete('practice_pending', where: 'id=?', whereArgs: [id]);
    });
  }
}
