import '../../data/models/ai_engine_profile.dart';
import '../../domain/ai_config/ai_config_contracts.dart';
import 'gemini_provider_client.dart';
import 'llm_provider_client.dart';
import 'openai_compatible_provider_client.dart';
import 'zhipu_provider_client.dart';

enum LlmProviderKind { gemini, zhipu, openAiCompatible }

class LlmProviderRegistry {
  const LlmProviderRegistry._();

  static LlmProviderKind kindForProfile(AiEngineProfile profile) =>
      switch (profile.providerKind) {
        AiProviderKind.gemini => LlmProviderKind.gemini,
        AiProviderKind.zhipu => LlmProviderKind.zhipu,
        AiProviderKind.openAiCompatible ||
        AiProviderKind.deepseek =>
          LlmProviderKind.openAiCompatible,
        null => kindForBaseUrl(profile.baseUrl),
      };

  /// Legacy endpoint classification for callers without a registry projection.
  static LlmProviderKind kindForBaseUrl(String baseUrl) {
    if (baseUrl.contains('generativelanguage.googleapis.com')) {
      return LlmProviderKind.gemini;
    }
    if (baseUrl.contains('bigmodel.cn') || baseUrl.contains('z.ai')) {
      return LlmProviderKind.zhipu;
    }
    return LlmProviderKind.openAiCompatible;
  }

  static LlmProviderClient clientForProfile(AiEngineProfile profile) {
    return switch (kindForProfile(profile)) {
      LlmProviderKind.gemini => const GeminiProviderClient(),
      LlmProviderKind.zhipu => const ZhipuProviderClient(),
      LlmProviderKind.openAiCompatible =>
        OpenAiCompatibleProviderClient(providerKind: profile.providerKind),
    };
  }
}
