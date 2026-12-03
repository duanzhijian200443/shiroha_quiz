import '../../data/models/ai_engine_profile.dart';
import '../llm_providers/llm_provider_kind.dart';
import 'ocr_document.dart';

abstract interface class OcrDocumentClient {
  static const layoutParsingModel = 'glm-ocr';

  static bool supportsLayoutParsing(AiEngineProfile profile) =>
      profile.modelName == layoutParsingModel &&
      LlmProviderKind.forProfile(profile) == LlmProviderKind.zhipu;

  String get modelId;

  Future<OcrDocument> parseFile({
    required AiEngineProfile profile,
    required String filePath,
    required String sourceName,
    Duration timeout = const Duration(minutes: 8),
  });
}
