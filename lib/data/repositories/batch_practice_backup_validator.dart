import '../models/practice_question_view.dart';
import '../../core/database/batch_practice_v38_schema.dart';
import '../../core/database/sqflite_runtime.dart';
import '../../domain/attempt/answer_attempt.dart';
import '../models/persisted_question.dart';
import '../persistence/batch_practice_payload.dart';
import 'exact_question_materializer.dart';

/// Removed or changed questions still have a place in the saved session.
Future<void> validateBatchPracticeData(DatabaseExecutor db) async {
  final badOrder = await db.rawQuery('''
    SELECT 1 FROM batch_practice_sessions s
    LEFT JOIN batch_practice_items i ON i.session_id = s.id
    GROUP BY s.id
    HAVING COUNT(i.id) NOT BETWEEN 1 AND $batchPracticeQuestionLimit
       OR MIN(i.position) != 0 OR MAX(i.position) != COUNT(i.id) - 1
       OR s.current_index >= COUNT(i.id)
    LIMIT 1''');
  if (badOrder.isNotEmpty) {
    throw const FormatException('Invalid batch practice question order');
  }
  final badState = await db.rawQuery('''
    SELECT 1 FROM batch_practice_items i
    JOIN batch_practice_sessions s ON s.id = i.session_id
    WHERE (s.phase = 'answering' AND (i.original != 'none' OR i.feedback != ''
             OR i.final_correct IS NOT NULL OR i.manual_grade IS NOT NULL OR i.ai_state != 'none'))
       OR (s.manual_rating = 0 AND i.manual_grade IS NOT NULL)
       OR (s.strategy = 'self' AND i.original != 'none')
       OR (i.ai_state != 'none' AND (s.strategy != 'smart' OR i.modality != 'text'
             OR s.filter_type NOT IN (-1,3)))
       OR (i.ai_state = 'done' AND i.original NOT IN ('correct','incorrect','partial'))
       OR (i.ai_state = 'failed' AND i.original != 'failed')
       OR (i.ai_state IN ('pending','sending') AND
             (s.phase != 'review' OR i.invalid != 0 OR i.final_correct IS NOT NULL))
       OR (s.phase = 'completed' AND i.invalid = 0 AND i.payload IS NOT NULL
             AND (i.final_correct IS NULL OR (s.manual_rating = 1 AND i.manual_grade IS NULL)))
    LIMIT 1''');
  if (badState.isNotEmpty) {
    throw const FormatException('Invalid batch practice judging state');
  }
  // Completed answers and their formal records commit together, including
  // when the source question is later deleted.
  final badSettlement = await db.rawQuery('''
    SELECT 1 FROM batch_practice_items i
    JOIN batch_practice_sessions s ON s.id = i.session_id
    LEFT JOIN answer_attempts a ON a.attempt_id = i.id
    LEFT JOIN practice_confirmations r ON r.attempt_id = a.attempt_id
    WHERE (s.phase = 'completed' AND i.invalid = 0 AND i.payload IS NOT NULL AND a.attempt_id IS NULL)
       OR (a.attempt_id IS NOT NULL AND (s.phase != 'completed' OR i.invalid != 0 OR r.attempt_id IS NULL
       OR a.question_id != i.question_id OR a.modality != i.modality
       OR a.answered_at != i.answered_at OR a.session_kind != 'normal' OR a.answer_payload_json IS NOT i.payload
       OR i.final_correct IS NULL OR a.correctness IS NOT i.final_correct
       OR r.strategy != s.strategy OR r.original != i.original OR r.feedback != i.feedback
       OR r.grade IS NOT (CASE WHEN s.manual_rating = 1 THEN i.manual_grade
                               WHEN i.final_correct = 1 THEN 3 ELSE 1 END)))
    LIMIT 1''');
  if (badSettlement.isNotEmpty) {
    throw const FormatException('Invalid batch practice confirmation');
  }
  String? lastId;
  while (true) {
    final rows = await db.rawQuery('''
      SELECT i.id, i.fingerprint, i.modality, i.payload, i.ai_state, q.id AS live_id
      FROM batch_practice_items i
      LEFT JOIN questions q ON i.invalid = 0 AND q.id = i.question_id
      ${lastId == null ? '' : 'WHERE i.id > ?'}
      ORDER BY i.id LIMIT 64''', lastId == null ? null : [lastId]);
    final ids =
        rows.map((r) => r['live_id']).whereType<String>().toSet().toList();
    final byId = <String, PersistedQuestion>{
      if (ids.isNotEmpty)
        for (final q in await materializeExactQuestions(db, ids, maxIds: 64))
          q.storageId: q,
    };
    for (final row in rows) {
      final modality =
          AnswerAttemptModality.fromDbValue(row['modality'] as String);
      final q = byId[row['live_id']];
      final view = q != null && q.practiceFingerprint == row['fingerprint']
          ? PracticeQuestionViewAdapter.fromPersisted(q)
          : null;
      if (view != null) {
        final choice = view.kind == PracticeQuestionKind.singleChoice ||
            view.kind == PracticeQuestionKind.multipleChoice;
        if (choice != (modality == AnswerAttemptModality.choice) ||
            (row['ai_state'] != 'none' && !view.canJudgeShortAnswerAsText)) {
          throw const FormatException('Invalid batch practice modality');
        }
      }
      final payload = row['payload'] as String?;
      if (payload != null) {
        decodeBatchPracticePayload(modality, payload, view: view);
      }
      lastId = row['id'] as String;
    }
    if (rows.length < 64) return;
  }
}
