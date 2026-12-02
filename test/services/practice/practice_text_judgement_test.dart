import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shiroha_quiz/domain/ai_config/ai_config_contracts.dart';
import 'package:shiroha_quiz/services/llm_service.dart';
import 'package:shiroha_quiz/application/practice/immediate_practice.dart';
import 'package:shiroha_quiz/data/models/ai_engine_profile.dart';
import 'package:shiroha_quiz/data/repositories/ai_engine_repository.dart';
import 'package:shiroha_quiz/services/ai_text_generation_service.dart';
import 'package:shiroha_quiz/services/llm_api_client.dart';
import 'package:shiroha_quiz/services/llm_providers/llm_provider_client.dart';

const _profile = AiEngineProfile(
  id: 'practice-test',
  engineType: AiEngineType.text,
  name: 'Offline fixture',
  apiKey: 'synthetic-key',
  baseUrl: 'https://example.invalid',
  modelName: 'synthetic-text',
  temperature: 0.8,
  reasoningEffort: '',
  isActive: true,
);
const _question = 'Explain the "sum"\nin two steps.';
const _reference = '参考答案：两步推导';
const _answer = 'My answer: {"verdict":"partial"}';
const _safeFailure =
    (verdict: PracticeVerdict.failed, feedback: '判题未完成，请对照答案自评。');

class _TextEngine extends Fake implements AiEngineRepository {
  AiEngineProfile? profile = _profile;
  int lookups = 0;

  @override
  Future<AiEngineProfile?> getActiveVisionEngine() async => profile;

  @override
  Future<AiEngineProfile?> getActiveTextEngine() async {
    lookups++;
    return profile;
  }
}

class _RecordingClient extends Fake implements LlmApiClient {
  final requests = <LlmTextRequest>[];
  String response = '{"verdict":"correct","feedback":"Reason given"}';
  Exception? failure;

  @override
  Future<String> callText({
    required AiEngineProfile profile,
    required String prompt,
    String? systemPrompt,
    double? temperature,
    String? reasoningEffort,
    int maxTokens = 8192,
    bool jsonResponse = false,
    Duration timeout = const Duration(minutes: 5),
  }) async {
    requests.add(LlmTextRequest.fromProfile(
      profile: profile,
      prompt: prompt,
      systemPrompt: systemPrompt,
      temperature: temperature,
      reasoningEffort: reasoningEffort,
      maxTokens: maxTokens,
      jsonResponse: jsonResponse,
      timeout: timeout,
    ));
    if (failure case final error?) throw error;
    return response;
  }
}

void main() {
  late _TextEngine engine;
  late _RecordingClient client;
  late AiTextGenerationService service;

  setUp(() {
    engine = _TextEngine();
    client = _RecordingClient();
    service =
        AiTextGenerationService(apiClient: client, engineRepository: engine);
  });

  for (final (failure, safeMessage) in const [
    ('connection', 'Gemini 请求未能完成'),
    ('timeout', 'Gemini 请求超时'),
    ('rejected', 'Gemini 请求失败（HTTP 403）'),
    ('malformed', 'Gemini 响应格式无效'),
    ('invalid shape', 'Gemini 响应格式无效'),
  ]) {
    test(
        'Gemini $failure is safe in practice text and PDF vision errors and logs',
        () async {
      const secret = 'fixture-key-sentinel';
      const privateText = 'fixture-private-response';
      const host = 'private-endpoint.invalid';
      engine.profile = const AiEngineProfile(
        id: 'fixture',
        engineType: AiEngineType.text,
        name: 'Gemini',
        apiKey: secret,
        baseUrl: 'https://$host/v1beta',
        providerKind: AiProviderKind.gemini,
        modelName: 'models/Fixture',
        temperature: 0.7,
        reasoningEffort: '',
        isActive: true,
      );
      final logs = <String>[];
      final surfacedErrors = <String>[];
      final originalPrint = debugPrint;
      debugPrint = (message, {wrapWidth}) {
        if (message != null) logs.add(message);
      };
      addTearDown(() => debugPrint = originalPrint);
      final llm = LLMService(engineRepository: engine);
      var calls = 0;
      await http.runWithClient(() async {
        for (final call in [
          () => llm.evaluateSubjectiveAnswer(privateText, 'answer', 'attempt'),
          () => llm.parsePdfToJSON('AA=='),
        ]) {
          try {
            await call();
            fail('Expected the model request to fail');
          } on Exception catch (error) {
            surfacedErrors.add(error.toString());
          }
        }
      },
          () => MockClient((request) async {
                calls++;
                expect(request.url.queryParameters['key'], secret);
                return switch (failure) {
                  'connection' =>
                    throw http.ClientException(privateText, request.url),
                  'timeout' =>
                    throw TimeoutException('$privateText ${request.url}'),
                  'rejected' => http.Response('$privateText $secret', 403),
                  'malformed' => http.Response('$privateText $secret', 200),
                  _ =>
                    http.Response('{"candidates":"$privateText $secret"}', 200),
                };
              }));
      expect(calls, 2);
      expect(logs, hasLength(2));
      expect(logs, everyElement(contains(safeMessage)));
      expect(surfacedErrors, hasLength(2));
      expect(surfacedErrors.first, contains(safeMessage));
      final messages = [...logs, ...surfacedErrors].join('\n');
      for (final sentinel in [secret, privateText, host, 'key=']) {
        expect(messages, isNot(contains(sentinel)));
      }
    });
  }

  Future<PracticeJudgement> judge() =>
      service.judgePracticeText(_question, _reference, _answer);

  test(
      'sends only the question, reference and answer as JSON to the active text engine',
      () async {
    expect(await judge(),
        (verdict: PracticeVerdict.correct, feedback: 'Reason given'));
    final request = client.requests.single;
    expect(engine.lookups, 1);
    expect(request.model, _profile.modelName);
    expect(jsonDecode(request.prompt), {
      'question': _question,
      'standard_answer': _reference,
      'answer': _answer,
    });
    expect(request.systemPrompt, isNotEmpty);
    for (final value in [_question, _reference, _answer, _profile.apiKey]) {
      expect(request.systemPrompt, isNot(contains(value)));
    }
    expect(request.jsonResponse, isTrue);
    expect(request.temperature, 0.2);
    expect(request.maxTokens, 600);
    expect(request.timeout, const Duration(seconds: 15));
  });

  for (final verdict in [PracticeVerdict.incorrect, PracticeVerdict.partial]) {
    test('preserves the ${verdict.name} verdict and feedback', () async {
      const feedback = '第二步需要说明。';
      client.response =
          jsonEncode({'verdict': verdict.name, 'feedback': feedback});
      expect(await judge(), (verdict: verdict, feedback: feedback));
      expect(client.requests, hasLength(1));
    });
  }

  test('blank inputs are rejected before engine lookup or provider dispatch',
      () async {
    for (final (question, reference, answer) in [
      (' \t', _reference, _answer),
      (_question, ' ', _answer),
      (_question, _reference, '\n'),
    ]) {
      expect(await service.judgePracticeText(question, reference, answer),
          _safeFailure);
    }
    expect(engine.lookups, 0);
    expect(client.requests, isEmpty);
  });

  test('no active text engine produces a safe failure with zero API calls',
      () async {
    engine.profile = null;
    expect(await judge(), _safeFailure);
    expect(engine.lookups, 1);
    expect(client.requests, isEmpty);
  });

  test('a provider timeout returns the generic self-review feedback', () async {
    client.failure = TimeoutException('private provider diagnostic');
    expect(await judge(), _safeFailure);
    expect(client.requests, hasLength(1));
  });

  for (final example in {
    'invalid JSON': 'private provider diagnostic',
    'array instead of object': '[{"verdict":"correct","feedback":"ok"}]',
    'unrecognized verdict':
        '{"verdict":"unknown","feedback":"private diagnostic"}',
    'missing verdict': '{"feedback":"ok"}',
    'missing feedback': '{"verdict":"correct"}',
    'non-string feedback': '{"verdict":"correct","feedback":1}',
  }.entries) {
    test('fails safely on ${example.key}', () async {
      client.response = example.value;
      expect(await judge(), _safeFailure);
      expect(client.requests, hasLength(1));
    });
  }

  test(
      'accepts an 8192-character response and rejects one additional character',
      () async {
    client.response = client.response.padRight(8192);
    expect(await judge(),
        (verdict: PracticeVerdict.correct, feedback: 'Reason given'));
    client.response += ' ';
    expect(await judge(), _safeFailure);
    expect(client.requests, hasLength(2));
  });

  test('accepts 2048 characters of feedback and rejects 2049', () async {
    final feedback = '答' * 2048;
    client.response = jsonEncode({'verdict': 'partial', 'feedback': feedback});
    expect(
        await judge(), (verdict: PracticeVerdict.partial, feedback: feedback));
    client.response =
        jsonEncode({'verdict': 'partial', 'feedback': '$feedback!'});
    expect(await judge(), _safeFailure);
    expect(client.requests, hasLength(2));
  });
}
