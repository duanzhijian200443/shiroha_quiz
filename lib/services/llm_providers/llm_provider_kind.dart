import '../../data/models/ai_engine_profile.dart';
import '../../domain/ai_config/ai_config_contracts.dart';

enum LlmProviderKind {
  gemini,
  zhipu,
  openAiCompatible;

  static LlmProviderKind forProfile(AiEngineProfile profile) =>
      switch (profile.providerKind) {
        AiProviderKind.gemini => LlmProviderKind.gemini,
        AiProviderKind.zhipu => LlmProviderKind.zhipu,
        AiProviderKind.openAiCompatible ||
        AiProviderKind.deepseek =>
          LlmProviderKind.openAiCompatible,
        null => forLegacyBaseUrl(profile.baseUrl),
      };

  /// Legacy endpoint classification for callers without a registry projection.
  static LlmProviderKind forLegacyBaseUrl(String baseUrl) {
    if (baseUrl.contains('generativelanguage.googleapis.com')) {
      return LlmProviderKind.gemini;
    }
    if (baseUrl.contains('bigmodel.cn') || baseUrl.contains('z.ai')) {
      return LlmProviderKind.zhipu;
    }
    return LlmProviderKind.openAiCompatible;
  }
}
