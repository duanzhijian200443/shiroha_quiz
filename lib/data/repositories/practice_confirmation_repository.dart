import 'dart:convert';

import '../../application/practice/immediate_practice.dart';
import '../../application/practice/practice_origin.dart';
import '../../core/database/sqflite_runtime.dart';
import '../../domain/attempt/answer_attempt.dart';
import '../../domain/review/practice_rating.dart';
import '../models/persisted_question.dart';
import '../persistence/practice_confirmation_codec.dart';
import 'exact_question_materializer.dart';

final class PracticeConfirmationRepository
    implements PracticeConfirmationStore, GlobalPracticeSettingsStore {
  PracticeConfirmationRepository(this._database);
  // Bound to this composition. A pre-restore callback cannot acquire the replacement DB.
  final Future<Database> _database;
  static final _conflict = StateError('作答已变化，请重新进入练习');

  @override
  Future<GlobalPracticePreferences> globalPreferences() async {
    final rows = await (await _database).query('app_settings',
        columns: ['key', 'value'],
        where: 'key IN (?,?)',
        whereArgs: [practicePreferencesKey, 'practice_mode_v1']);
    final settings = {for (final row in rows) row['key']: row['value']};
    final prefs = settings.containsKey(practicePreferencesKey)
        ? decodePracticePreferences(settings[practicePreferencesKey])
        : (strategy: PracticeStrategy.smart, manualRating: false);
    final mode = settings.containsKey('practice_mode_v1')
        ? PracticeMode.values.byName(settings['practice_mode_v1'] as String)
        : PracticeMode.immediate;
    return (
      mode: mode,
      strategy: prefs.strategy,
      manualRating: prefs.manualRating
    );
  }

  @override
  Future<void> setGlobalPreferences(GlobalPracticePreferences value) async {
    await (await _database).transaction((txn) async {
      await txn.insert(
          'app_settings', {'key': 'practice_mode_v1', 'value': value.mode.name},
          conflictAlgorithm: ConflictAlgorithm.replace);
      await txn.insert(
          'app_settings',
          {
            'key': practicePreferencesKey,
            'value': jsonEncode({
              'strategy': value.strategy.name,
              'manual_rating': value.manualRating
            })
          },
          conflictAlgorithm: ConflictAlgorithm.replace);
    });
  }

  @override
  Future<PracticePreferences> preferences() async {
    final db = await _database;
    final rows = await db.query('app_settings',
        where: 'key=?', whereArgs: [practicePreferencesKey]);
    if (rows.isEmpty) {
      return (strategy: PracticeStrategy.smart, manualRating: false);
    }
    return decodePracticePreferences(rows.single['value']);
  }

  @override
  Future<void> setPreferences(PracticePreferences value) async {
    final db = await _database;
    await db.insert(
        'app_settings',
        {
          'key': practicePreferencesKey,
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
    return rows.isEmpty ? null : decodePendingPracticeAnswer(rows.single);
  }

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
        if ((await txn.query('answer_attempts',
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

  Future<PendingPracticeAnswer> _currentAnswer(
      Transaction txn, String id, int revision) async {
    final rows = await txn.query('practice_pending',
        where: 'id=? AND revision=?', whereArgs: [id, revision]);
    if (rows.isEmpty) throw _conflict;
    final answer = decodePendingPracticeAnswer(rows.single);
    final question =
        (await materializeExactQuestions(txn, [answer.questionId], maxIds: 1))
            .single;
    if (question.practiceFingerprint != answer.fingerprint) throw _conflict;
    return answer;
  }

  @override
  Future<void> replaceDraftWithPhoto(AnswerAttempt photo, int revision) async {
    final db = await _database;
    await db.transaction((txn) async {
      final draft = await _currentAnswer(txn, photo.attemptId, revision);
      if (draft.revealed ||
          draft.modality != AnswerAttemptModality.text ||
          draft.questionId != photo.questionId) {
        throw _conflict;
      }
      await txn.insert('answer_attempts', photo.toMap());
      await txn
          .delete('practice_pending', where: 'id=?', whereArgs: [draft.id]);
    });
  }

  @override
  Future<bool> settle(String id, int revision, int grade, bool correct) async {
    final db = await _database;
    return db.transaction((txn) async {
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
        return false;
      }
      final answer = await _currentAnswer(txn, id, revision);
      if (!answer.revealed ||
          answer.finalCorrect != correct ||
          answer.payload == null) {
        throw _conflict;
      }
      final attempt = AnswerAttempt(
          attemptId: id,
          questionId: answer.questionId,
          sessionKind: AnswerAttemptSessionKind.normal,
          modality: answer.modality,
          answerPayloadJson: answer.payload!,
          correctness: correct,
          answeredAt: answer.answeredAt,
          durationMs: answer.durationMs);
      await writePracticeConfirmation(txn, attempt,
          revision: revision,
          grade: grade,
          strategy: answer.strategy,
          original: answer.original,
          feedback: answer.feedback);
      await txn.delete('practice_pending', where: 'id=?', whereArgs: [id]);
      return true;
    });
  }
}

/// Records one formal practice result inside its owning session transaction.
Future<void> writePracticeConfirmation(Transaction txn, AnswerAttempt attempt,
    {required int revision,
    required int grade,
    required PracticeStrategy strategy,
    required PracticeVerdict original,
    required String feedback,
    bool attemptExists = false}) async {
  final questionId = attempt.questionId;
  final state = await txn
      .query('review_states', where: 'question_id=?', whereArgs: [questionId]);
  final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
  final next =
      calculatePracticeReviewState(state.singleOrNull ?? {}, grade, now);
  if (attemptExists) {
    final prior = (await txn.query('answer_attempts',
            where: 'attempt_id=?', whereArgs: [attempt.attemptId]))
        .singleOrNull;
    final expected = attempt.toMap();
    if (prior == null ||
        expected.entries.any((entry) => prior[entry.key] != entry.value)) {
      throw StateError('作答已变化，请重新进入练习');
    }
  } else {
    await txn.insert('answer_attempts', attempt.toMap());
  }
  if (state.isEmpty) {
    // Legacy wrong-book entries may have only an incorrect attempt.
    await txn.insert('review_states', {'question_id': questionId, ...next});
  } else {
    await txn.update('review_states', next,
        where: 'question_id=?', whereArgs: [questionId]);
  }
  await txn.insert('review_logs', {
    'id': attempt.attemptId,
    'question_id': questionId,
    'grade': grade,
    'llm_score': 0.0,
    'review_time': now,
    'duration_ms': 0
  });
  await txn.insert('practice_confirmations', {
    'attempt_id': attempt.attemptId,
    'revision': revision,
    'grade': grade,
    'strategy': strategy.name,
    'original': original.name,
    'feedback': feedback
  });
}
