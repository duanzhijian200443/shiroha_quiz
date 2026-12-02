/// Text-model compatibility value for an explicitly requested variant preview.
/// The caller supplies the existing typed-aware seed projection. Empty content
/// is intentional and is never replaced with compatibility-row content here.
final class PracticeVariantQuestion {
  const PracticeVariantQuestion({
    this.id,
    required this.type,
    required this.content,
    this.options,
    required this.answer,
    required this.createdAt,
    required this.bankName,
    this.explanation,
    this.rawExplanation,
  });

  final String? id;
  final int type;
  final String content;
  final String? options;
  final String answer;
  final int createdAt;
  final String bankName;
  final String? explanation;
  final String? rawExplanation;
}

abstract interface class PracticeVariantGeneratorPort {
  Future<PracticeVariantQuestion?> generate(PracticeVariantQuestion source);
}

/// Read-only generation: no persistence, grading or practice-session authority.
final class PracticeVariantPreviewService {
  const PracticeVariantPreviewService(this._generator);
  final PracticeVariantGeneratorPort _generator;

  Future<PracticeVariantQuestion> generate(
      PracticeVariantQuestion source) async {
    final PracticeVariantQuestion? result;
    try {
      result = await _generator.generate(source);
    } catch (_) {
      // Provider exceptions can contain request bodies or private settings.
      throw const PracticeVariantPreviewException('变种题生成失败，请稍后重试');
    }
    if (result == null || !(result.id?.startsWith('preview_') ?? false)) {
      throw const PracticeVariantPreviewException('未取得可预览的变种题');
    }
    return PracticeVariantQuestion(
      id: result.id,
      type: result.type,
      content: result.content,
      options: result.options,
      answer: result.answer,
      createdAt: result.createdAt,
      bankName: source.bankName,
      explanation: result.explanation,
      rawExplanation: result.rawExplanation,
    );
  }
}

final class PracticeVariantPreviewException implements Exception {
  const PracticeVariantPreviewException(this.message);
  final String message;

  @override
  String toString() => message;
}
