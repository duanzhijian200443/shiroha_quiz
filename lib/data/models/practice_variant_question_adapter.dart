import '../../application/practice/practice_variant_preview.dart';
import 'question.dart';

/// Lossless bridge for the existing text-model seed and preview question.
abstract final class PracticeVariantQuestionAdapter {
  static PracticeVariantQuestion fromQuestion(Question question) =>
      PracticeVariantQuestion(
        id: question.id,
        type: question.type,
        content: question.content,
        options: question.options,
        answer: question.answer,
        createdAt: question.createdAt,
        bankName: question.bankName,
        explanation: question.explanation,
        rawExplanation: question.rawExplanation,
      );

  static Question toQuestion(PracticeVariantQuestion question) => Question(
        id: question.id,
        type: question.type,
        content: question.content,
        options: question.options,
        answer: question.answer,
        createdAt: question.createdAt,
        bankName: question.bankName,
        explanation: question.explanation,
        rawExplanation: question.rawExplanation,
      );
}
