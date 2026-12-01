import 'dart:convert';

import '../../application/practice/practice_question_view.dart';
import '../../domain/attempt/answer_attempt.dart';

/// Live editing and portable restore admit the same text and choice payloads.
/// A missing or changed question can still be checked structurally.
Map<String, dynamic> decodeBatchPracticePayload(
    AnswerAttemptModality modality, String payload,
    {PracticeQuestionContent? view}) {
  AnswerAttemptPayload.validateForModality(modality, payload);
  final data = jsonDecode(payload) as Map<String, dynamic>;
  if (modality == AnswerAttemptModality.image || data.length != 3) {
    throw const FormatException('作答格式无效');
  }
  if (modality == AnswerAttemptModality.text) return data;
  final typed = data['kind'] == 'choice';
  final selected =
      (data[typed ? 'option_ids' : 'labels'] as List).cast<String>();
  if (selected.toSet().length != selected.length) {
    throw const FormatException('重复的作答选项');
  }
  if (view != null) {
    final available = {
      for (final option in view.displayOptions) option.optionId ?? option.label
    };
    if (view.isTyped != typed ||
        !available.containsAll(selected) ||
        (!view.allowsMultipleChoices && selected.length != 1)) {
      throw const FormatException('所选选项与当前题目不符');
    }
  }
  return data;
}
