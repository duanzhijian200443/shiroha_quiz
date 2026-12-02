import '../../application/practice/practice_variant_preview.dart';
import '../../data/models/practice_variant_question_adapter.dart';
import '../llm_service.dart';

/// Compatibility adapter; the existing generator owns its prompt and ID rules.
final class LlmPracticeVariantGenerator
    implements PracticeVariantGeneratorPort {
  const LlmPracticeVariantGenerator(this._llm);
  final LLMService _llm;

  @override
  Future<PracticeVariantQuestion?> generate(
      PracticeVariantQuestion source) async {
    final result = await _llm.generateVariantQuestion(
      PracticeVariantQuestionAdapter.toQuestion(source),
    );
    return result == null
        ? null
        : PracticeVariantQuestionAdapter.fromQuestion(result);
  }
}
