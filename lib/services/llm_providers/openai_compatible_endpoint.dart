import '../../domain/ai_config/ai_config_contracts.dart';

/// Only explicit OpenAI-compatible providers treat every configured path as
/// their chat API root. DeepSeek and unprojected legacy engines append v1.
Uri openAiCompatibleChatEndpoint(Uri base, AiProviderKind? providerKind) {
  final path = base.path.replaceFirst(RegExp(r'/+$'), '');
  final isApiRoot = providerKind == AiProviderKind.openAiCompatible
      ? path.isNotEmpty
      : path.endsWith('/v1');
  final root = isApiRoot ? path : '$path/v1';
  return base.replace(path: '$root/chat/completions');
}
