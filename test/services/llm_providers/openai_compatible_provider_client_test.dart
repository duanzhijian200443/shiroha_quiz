import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shiroha_quiz/data/models/ai_engine_profile.dart';
import 'package:shiroha_quiz/domain/ai_config/ai_config_contracts.dart';
import 'package:shiroha_quiz/services/llm_api_client.dart';
import 'package:shiroha_quiz/services/llm_providers/llm_provider_client.dart';
import 'package:shiroha_quiz/services/llm_providers/openai_compatible_provider_client.dart';

Map<String, Object?> _envelope({
  Object? content = '{"ok":true}',
  Object? reasoningContent,
  String? finishReason = 'stop',
}) {
  return <String, Object?>{
    'choices': <Object?>[
      <String, Object?>{
        'finish_reason': finishReason,
        'message': <String, Object?>{
          'content': content,
          if (reasoningContent != null) 'reasoning_content': reasoningContent,
        },
      },
    ],
  };
}

void main() {
  test('explicit compatible profile sends the exact model ID on a Google host',
      () async {
    const profile = AiEngineProfile(
      id: 'fixture',
      engineType: AiEngineType.text,
      name: 'fixture',
      apiKey: 'fixture-key',
      baseUrl: 'https://generativelanguage.googleapis.com/v1',
      providerKind: AiProviderKind.openAiCompatible,
      modelName: 'models/Gemini-X',
      temperature: 0.7,
      reasoningEffort: '',
      isActive: true,
    );
    final requests = <http.Request>[];
    await http.runWithClient(() async {
      const llm = LlmApiClient();
      expect(await llm.callText(profile: profile, prompt: 'text'), 'ok');
      expect(
          await llm.callVision(profile: profile, prompt: 'vision', assets: [
            LlmVisionAsset.inline(mimeType: 'image/png', base64Data: 'AA=='),
          ]),
          'ok');
    },
        () => MockClient((request) async {
              requests.add(request);
              return http.Response(jsonEncode(_envelope(content: 'ok')), 200);
            }));
    expect(requests, hasLength(2));
    for (final request in requests) {
      expect(request.url.toString(), '${profile.baseUrl}/chat/completions');
      expect(request.headers['Authorization'], 'Bearer ${profile.apiKey}');
      final body = jsonDecode(request.body) as Map<String, dynamic>;
      expect(body['model'], profile.modelName);
      expect(body, contains('messages'));
    }
  });

  group('OpenAI-compatible response inspection', () {
    test('preserves normal JSON content and reports bounded shape', () {
      const content = '{"question_number":21}';
      final inspection = OpenAiCompatibleProviderClient.inspectResponse(
        jsonEncode(_envelope(content: content)),
      );

      expect(inspection.content, content);
      expect(inspection.envelopeDecodeSucceeded, isTrue);
      expect(inspection.choicesCount, 1);
      expect(inspection.messagePresent, isTrue);
      expect(inspection.finishReason, 'stop');
      expect(inspection.contentNull, isFalse);
      expect(inspection.contentEmpty, isFalse);
      expect(inspection.contentCharacterLength, content.length);
      expect(
        inspection.classification,
        OpenAiCompatibleResponseClassification.contentPresent,
      );
    });

    test('classifies null and empty content without exposing text', () {
      final inspection = OpenAiCompatibleProviderClient.inspectResponse(
        jsonEncode(_envelope(content: null, finishReason: 'stop')),
      );

      expect(inspection.content, isEmpty);
      expect(inspection.contentNull, isTrue);
      expect(inspection.contentEmpty, isTrue);
      expect(inspection.contentCharacterLength, 0);
      expect(
        inspection.classification,
        OpenAiCompatibleResponseClassification.emptyContent,
      );
    });

    test('preserves the existing reasoning-only fallback and classifies it',
        () {
      const reasoning = 'PRIVATE_REASONING_BODY';
      final responseBody = jsonEncode(
        _envelope(content: '', reasoningContent: reasoning),
      );
      final inspection =
          OpenAiCompatibleProviderClient.inspectResponse(responseBody);

      expect(inspection.content, reasoning);
      expect(
        OpenAiCompatibleProviderClient.extractContent(responseBody),
        reasoning,
      );
      expect(inspection.reasoningContentNull, isFalse);
      expect(inspection.reasoningContentEmpty, isFalse);
      expect(inspection.reasoningContentCharacterLength, reasoning.length);
      expect(
        inspection.classification,
        OpenAiCompatibleResponseClassification.reasoningOnly,
      );
      expect(
        jsonEncode(inspection.diagnosticData),
        isNot(contains(reasoning)),
      );
    });

    test('classifies malformed provider envelopes without throwing', () {
      final wrongShape = OpenAiCompatibleProviderClient.inspectResponse(
        jsonEncode(<String, Object?>{'choices': 'not-a-list'}),
      );
      final malformedJson =
          OpenAiCompatibleProviderClient.inspectResponse('{not-json');

      for (final inspection in <OpenAiCompatibleResponseInspection>[
        wrongShape,
        malformedJson,
      ]) {
        expect(inspection.content, isEmpty);
        expect(inspection.messagePresent, isFalse);
        expect(
          inspection.classification,
          OpenAiCompatibleResponseClassification.invalidEnvelope,
        );
      }
      expect(wrongShape.envelopeDecodeSucceeded, isTrue);
      expect(malformedJson.envelopeDecodeSucceeded, isFalse);
    });

    test('finish_reason length takes diagnostic precedence', () {
      final inspection = OpenAiCompatibleProviderClient.inspectResponse(
        jsonEncode(
          _envelope(
            content: '{"partial":true}',
            reasoningContent: 'PRIVATE_REASONING_BODY',
            finishReason: 'length',
          ),
        ),
      );

      expect(inspection.finishReason, 'length');
      expect(
        inspection.classification,
        OpenAiCompatibleResponseClassification.finishLength,
      );
      expect(inspection.content, '{"partial":true}');
    });

    test('diagnostic shape excludes provider body fields', () {
      const content = 'PRIVATE_RESPONSE_CONTENT';
      const reasoning = 'PRIVATE_REASONING_CONTENT';
      final inspection = OpenAiCompatibleProviderClient.inspectResponse(
        jsonEncode(
          _envelope(content: content, reasoningContent: reasoning),
        ),
      );
      final encoded = jsonEncode(inspection.diagnosticData);

      expect(encoded, isNot(contains(content)));
      expect(encoded, isNot(contains(reasoning)));
      expect(encoded, isNot(contains('choices":[')));
      expect(inspection.toString(), isNot(contains(content)));
    });
  });
}
