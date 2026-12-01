import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:shiroha_quiz/application/practice/batch_practice_judgement.dart';
import 'package:shiroha_quiz/application/practice/immediate_practice.dart';
import 'package:shiroha_quiz/data/models/ai_engine_profile.dart';
import 'package:shiroha_quiz/data/repositories/ai_engine_repository.dart';
import 'package:shiroha_quiz/services/ai_text_generation_service.dart';
import 'package:shiroha_quiz/services/llm_api_client.dart';
import 'package:shiroha_quiz/services/llm_providers/llm_provider_client.dart';

const _profile = AiEngineProfile(
    id: 'batch',
    engineType: AiEngineType.text,
    name: 'Offline fixture',
    apiKey: 'synthetic-key',
    baseUrl: 'https://example.invalid',
    modelName: 'synthetic',
    temperature: 0.8,
    reasoningEffort: '',
    isActive: true);

BatchPracticeInput _item(String id, {String answer = 'student answer'}) => (
      itemId: id,
      question: 'Read the "sum"\ncarefully',
      standardAnswer: '参考答案',
      answer: answer
    );

class _Engine extends Fake implements AiEngineRepository {
  AiEngineProfile? profile = _profile;
  int lookups = 0;

  @override
  Future<AiEngineProfile?> getActiveTextEngine() async {
    lookups++;
    return profile;
  }
}

class _Client extends Fake implements LlmApiClient {
  final requests = <LlmTextRequest>[];
  String response = '';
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
      maxTokens: maxTokens,
      jsonResponse: jsonResponse,
      reasoningEffort: reasoningEffort,
      timeout: timeout,
    ));
    if (failure case final error?) throw error;
    return response;
  }
}

void main() {
  late _Engine engine;
  late _Client client;
  late AiTextGenerationService service;

  setUp(() {
    engine = _Engine();
    client = _Client();
    service =
        AiTextGenerationService(engineRepository: engine, apiClient: client);
  });

  test('planner keeps original order and reserves output for each item', () {
    final inputs = List.generate(30, (i) => _item('item-$i'));
    final plan = planPracticeBatches(inputs);
    expect(plan.unbatchableIds, isEmpty);
    expect(plan.batches.length, greaterThan(1));
    expect(plan.batches.first.length, greaterThan(1));
    expect(plan.batches.expand((batch) => batch), orderedEquals(inputs));
    for (final batch in plan.batches) {
      expect(practiceBatchOutputTokens(batch), lessThanOrEqualTo(2048));
    }
  });

  test('planner budgets UTF-8 and escaped JSON, keeping whole answers', () {
    for (final answer in ['汉' * 1400, '"\n' * 1080]) {
      final items = [_item('a', answer: answer), _item('b', answer: answer)];
      final plan = planPracticeBatches(items);
      expect(plan.unbatchableIds, isEmpty);
      expect(plan.batches, [
        [items.first],
        [items.last]
      ]);
    }
  });

  test('planner isolates unrepresentable, blank and duplicate items', () async {
    final input = [
      _item('dup'),
      _item('ok'),
      _item('large', answer: '汉' * 3000),
      _item('blank', answer: '  '),
      _item('dup'),
      _item('also-ok'),
    ];
    final plan = planPracticeBatches(input);
    expect(plan.batches, [
      [input[1], input[5]]
    ]);
    expect(plan.unbatchableIds, {'large', 'blank', 'dup'});
    expect(await service.judgePracticeBatch(input), isEmpty);
    expect(await service.judgePracticeBatch([]), isEmpty);
    expect(
        await service.judgePracticeBatch(List.generate(30, (i) => _item('$i'))),
        isEmpty);
    expect(engine.lookups, 0);
    expect(client.requests, isEmpty);
  });

  test('one JSON request correlates reversed results with frozen input IDs',
      () async {
    final items = [_item('X', answer: 'q "答"'), _item('Y')];
    final sent = List.of(items);
    client.response = jsonEncode({
      'results': [
        {'id': 'Y', 'verdict': 'partial', 'feedback': '需说明'},
        {'id': 'X', 'verdict': 'incorrect', 'feedback': '复查'},
      ]
    });
    final work = service.judgePracticeBatch(items);
    items.clear();
    expect(await work, {
      'X': (verdict: PracticeVerdict.incorrect, feedback: '复查'),
      'Y': (verdict: PracticeVerdict.partial, feedback: '需说明'),
    });
    final request = client.requests.single;
    expect(request.model, _profile.modelName);
    expect(jsonDecode(request.prompt), {
      'items': [
        for (final item in sent)
          {
            'id': item.itemId,
            'question': item.question,
            'standard_answer': item.standardAnswer,
            'answer': item.answer
          }
      ]
    });
    expect(request.systemPrompt, isNot(contains(sent.first.answer)));
    expect(request.jsonResponse, isTrue);
    expect(request.maxTokens, practiceBatchOutputTokens(sent));
    expect(request.timeout, const Duration(seconds: 30));
  });

  test(
      'retains unique valid IDs while excluding duplicates, missing and invalid rows',
      () async {
    final items = ['ok', 'double', 'bad-first', 'missing', 'too-long']
        .map((id) => _item(id))
        .toList();
    final valid = {'verdict': 'correct', 'feedback': 'ok'};
    client.response = jsonEncode({
      'results': [
        {'id': 'unknown', ...valid},
        'junk',
        {'id': 'double', ...valid},
        {'id': 'bad-first', 'verdict': 'maybe'},
        {'id': 'ok', ...valid},
        {'id': 'bad-first', ...valid},
        {'id': 'double', ...valid},
        {'id': 'double', ...valid},
        {'id': 'too-long', 'verdict': 'correct', 'feedback': 'x' * 2049},
      ]
    });
    expect(await service.judgePracticeBatch(items),
        {'ok': (verdict: PracticeVerdict.correct, feedback: 'ok')});
    expect(client.requests, hasLength(1));
  });

  test('unavailable engine sends nothing, timeout makes one attempt', () async {
    final items = [_item('only')];
    engine.profile = null;
    expect(await service.judgePracticeBatch(items), isEmpty);
    expect(client.requests, isEmpty);
    engine.profile = _profile;
    client.failure = TimeoutException('private diagnostic');
    expect(await service.judgePracticeBatch(items), isEmpty);
    expect(client.requests, hasLength(1));
  });

  test('rejects unreadable, wrongly shaped or oversized whole responses',
      () async {
    final raw =
        '{"results":[{"id":"only","verdict":"correct","feedback":"ok"}]}';
    final items = [_item('only')];
    for (final response in [
      'private diagnostic',
      '[]',
      '{"results":{}}',
      raw.padRight(8193)
    ]) {
      client.response = response;
      expect(await service.judgePracticeBatch(items), isEmpty);
    }
    expect(client.requests, hasLength(4));
  });
}
