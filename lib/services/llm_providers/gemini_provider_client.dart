import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'gemini_generate_content_uri.dart';
import 'llm_provider_client.dart';

class GeminiProviderClient extends LlmProviderClient {
  const GeminiProviderClient();

  @override
  Future<String> callText(LlmTextRequest request) => _generateContent(
        baseUrl: request.baseUrl,
        model: request.model,
        apiKey: request.apiKey,
        timeout: request.timeout,
        parts: [
          {'text': request.combinedPrompt}
        ],
        generationConfig: {
          'temperature': request.temperature,
          'maxOutputTokens': request.maxTokens,
          if (request.jsonResponse) 'responseMimeType': 'application/json',
        },
      );

  @override
  Future<String> callVision(LlmVisionRequest request) async => _generateContent(
        baseUrl: request.baseUrl,
        model: request.model,
        apiKey: request.apiKey,
        timeout: request.timeout,
        parts: [
          {'text': request.prompt},
          ...request.assets.map(_assetToPart),
        ],
        generationConfig: {'temperature': request.temperature},
      );

  Future<String> _generateContent({
    required String baseUrl,
    required String model,
    required String apiKey,
    required Duration timeout,
    required List<Map<String, dynamic>> parts,
    required Map<String, dynamic> generationConfig,
  }) async {
    final http.Response response;
    try {
      final uri = buildGeminiGenerateContentUri(
          baseUrl: baseUrl, model: model, apiKey: apiKey);
      response = await http
          .post(
            uri,
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode({
              'contents': [
                {'parts': parts}
              ],
              'generationConfig': generationConfig,
            }),
          )
          .timeout(timeout);
    } on TimeoutException {
      throw Exception('Gemini 请求超时');
    } catch (_) {
      // IOClient errors may contain the entire credential-bearing URI.
      throw Exception('Gemini 请求未能完成');
    }
    if (response.statusCode != 200) {
      throw Exception('Gemini 请求失败（HTTP ${response.statusCode}）');
    }
    try {
      final text = jsonDecode(response.body)['candidates'][0]['content']
          ['parts'][0]['text'] as String?;
      return text ?? '';
    } catch (_) {
      throw Exception('Gemini 响应格式无效');
    }
  }

  Map<String, dynamic> _assetToPart(LlmVisionAsset asset) {
    if (asset.uploadAsFile || !asset.hasInlineData) {
      throw ArgumentError('Gemini vision requires inline base64 assets.');
    }
    return {
      'inline_data': {
        'mime_type': asset.mimeType,
        'data': asset.base64Data,
      },
    };
  }
}
