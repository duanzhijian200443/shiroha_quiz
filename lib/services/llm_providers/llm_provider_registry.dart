import '../../data/models/ai_engine_profile.dart';
import 'gemini_provider_client.dart';
import 'llm_provider_client.dart';
import 'llm_provider_kind.dart';
import 'openai_compatible_provider_client.dart';
import 'zhipu_provider_client.dart';

export 'llm_provider_kind.dart' show LlmProviderKind;

class LlmProviderRegistry {
  const LlmProviderRegistry._();

  static LlmProviderKind kindForProfile(AiEngineProfile profile) =>
      LlmProviderKind.forProfile(profile);

  static LlmProviderKind kindForBaseUrl(String baseUrl) =>
      LlmProviderKind.forLegacyBaseUrl(baseUrl);

  static LlmProviderClient clientForProfile(AiEngineProfile profile) {
    return switch (kindForProfile(profile)) {
      LlmProviderKind.gemini => const GeminiProviderClient(),
      LlmProviderKind.zhipu => const ZhipuProviderClient(),
      LlmProviderKind.openAiCompatible =>
        OpenAiCompatibleProviderClient(providerKind: profile.providerKind),
    };
  }
}
