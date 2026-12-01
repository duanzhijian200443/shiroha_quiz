import 'dart:convert';

import '../../application/practice/immediate_practice.dart';
import '../../domain/attempt/answer_attempt.dart';

const practicePreferencesKey = 'practice_preferences_v1';

PracticePreferences decodePracticePreferences(Object? encoded) {
  if (encoded is! String) {
    throw const FormatException('Invalid practice preferences');
  }
  final json = jsonDecode(encoded);
  if (json is! Map<String, dynamic> ||
      json.length != 2 ||
      json['strategy'] is! String ||
      json['manual_rating'] is! bool) {
    throw const FormatException('Invalid practice preferences');
  }
  return (
    strategy: PracticeStrategy.values.byName(json['strategy'] as String),
    manualRating: json['manual_rating'] as bool
  );
}

PendingPracticeAnswer decodePendingPracticeAnswer(Map<String, Object?> row) {
  final modality = AnswerAttemptModality.fromDbValue(row['modality'] as String);
  final payload = row['payload'] as String?;
  if (payload != null) {
    AnswerAttemptPayload.validateForModality(modality, payload);
  }
  return PendingPracticeAnswer(
      id: row['id'] as String,
      bank: row['bank'] as String,
      filterType: row['filter_type'] as int,
      questionId: row['question_id'] as String,
      fingerprint: row['fingerprint'] as String,
      revision: row['revision'] as int,
      modality: modality,
      payload: payload,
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
}
