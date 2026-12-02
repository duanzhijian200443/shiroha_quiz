part of 'agent_runtime_test.dart';

enum _RetrievalHistoryCase {
  authorized,
  detachedAfterPruning,
  laterUserMessage,
  providerChanged,
  checkFailed,
  cancelledDuringCheck,
  deadlineDuringCheck,
  noPassages,
  deniedBeforeFirstSend,
}

void _retrievalContinuationTests() {
  for (final scenario in _RetrievalHistoryCase.values) {
    test('same-provider retrieval at the HTTP boundary: ${scenario.name}',
        () async {
      const passage = 'synthetic approved passage';
      final sentRetrieval = <List<String>>[];
      final harness = _Harness(
        wireRetrieval: true,
        fallbackProfileId: 'profile-b',
        limits: AgentRuntimeLimits(
            turnTimeout: scenario == _RetrievalHistoryCase.deadlineDuringCheck
                ? const Duration(seconds: 1)
                : const Duration(seconds: 120),
            maxHistoryMessages:
                scenario == _RetrievalHistoryCase.detachedAfterPruning
                    ? 2
                    : 40),
        primaryProviderFactory: (config) => DeepSeekResponsesProvider(
            profile: config.profile,
            clientFactory: () => MockClient((request) async {
                  final input = jsonDecode(request.body)['input'] as List;
                  sentRetrieval.add([
                    for (final item in input.whereType<Map>())
                      if (item['type'] == 'function_call_output' &&
                          item['call_id'] == 'retrieve')
                        item['output'] as String,
                  ]);
                  final events = switch (sentRetrieval.length) {
                    1 => _toolEvent(
                            'retrieve',
                            AgentRetrievalToolCatalog.toolName,
                            '{"query":"function","file_ids":["file-1"]}') +
                        (scenario == _RetrievalHistoryCase.deniedBeforeFirstSend
                            ? _toolEvent(
                                'same-batch', 'get_study_overview', '{}')
                            : ''),
                    2 => _toolEvent('study', 'list_question_banks', '{}'),
                    _ =>
                      _sseEvent('response.output_text.delta', {'delta': 'OK'}),
                  };
                  return http.Response(
                      events +
                          _sseEvent('response.completed', {
                            'response': {
                              'id': 'response-${sentRetrieval.length}'
                            }
                          }),
                      200);
                })),
      );
      final (cid, mid) = await harness.seedUser('fixture',
          scope: ConversationScope.learningSpace('project-a'),
          fileIds: const ['file-1']);
      if (scenario != _RetrievalHistoryCase.noPassages) {
        harness.retrievalIndex.hits = [_runtimeHit(passage)];
      }
      harness.retrievalIndex.buildEffect = RetrievalBuildEffect.derivedCache;
      harness.dispatcher.onDispatch = (_) async {
        switch (scenario) {
          case _RetrievalHistoryCase.detachedAfterPruning:
          case _RetrievalHistoryCase.noPassages:
          case _RetrievalHistoryCase.deniedBeforeFirstSend:
            harness.repository._filesByConversation[cid]!.clear();
          case _RetrievalHistoryCase.laterUserMessage:
            await harness.appendUser(cid, 'next request');
          case _RetrievalHistoryCase.providerChanged:
            harness.configStore.encoded = AgentConfigCodec().encode(AgentConfig(
                mainProfileId: 'profile-b',
                providerKind: AgentProviderKind.deepSeekResponses));
          case _RetrievalHistoryCase.checkFailed:
            harness.repository.loadFailure =
                ConversationFailure.temporarilyUnavailable;
          case _RetrievalHistoryCase.cancelledDuringCheck:
          case _RetrievalHistoryCase.deadlineDuringCheck:
            harness.retrievalScope.stallOnCall =
                harness.retrievalScope.calls + 1;
          case _RetrievalHistoryCase.authorized:
            break;
        }
      };

      final session = harness.runtime.startTurnWithRetrieval(
          conversationId: cid,
          userMessageId: mid,
          approval: RetrievalEgressApproval(const ['file-1']));
      if (scenario == _RetrievalHistoryCase.cancelledDuringCheck) {
        await harness.retrievalScope.stalled.future
            .timeout(const Duration(seconds: 5));
        session.cancel();
      }
      final result = await session.result.timeout(const Duration(seconds: 5));
      expect(harness.retrievalIndex.searchCalls, 1);
      expect(harness.dispatcher.calls, [
        if (scenario == _RetrievalHistoryCase.deniedBeforeFirstSend)
          ('get_study_overview', '{}'),
        ('list_question_banks', '{}')
      ]);
      expect(harness.fallbackProvider.callCount, 0);
      expect(session.transcript!.completedEffects.single.knownEffect,
          CapabilityEffect.derivedCache);
      expect(sentRetrieval.first, isEmpty);
      final firstOutput = sentRetrieval[1].single;
      switch (scenario) {
        case _RetrievalHistoryCase.authorized:
        case _RetrievalHistoryCase.noPassages:
        case _RetrievalHistoryCase.deniedBeforeFirstSend:
          expect(result, isA<AgentTurnSuccess>());
          expect(sentRetrieval, hasLength(3));
          expect(sentRetrieval.last, [firstOutput]);
          expect(
              firstOutput,
              scenario == _RetrievalHistoryCase.authorized
                  ? contains(passage)
                  : isNot(contains(passage)));
          if (scenario == _RetrievalHistoryCase.deniedBeforeFirstSend) {
            expect(jsonDecode(firstOutput)['error']['code'], 'access_denied');
          }
        case _RetrievalHistoryCase.cancelledDuringCheck:
        case _RetrievalHistoryCase.deadlineDuringCheck:
          expect(harness.retrievalScope.stalled.isCompleted, isTrue);
          expect(
              _failureOf(result),
              scenario == _RetrievalHistoryCase.cancelledDuringCheck
                  ? AgentTurnFailure.cancelled
                  : AgentTurnFailure.timeout);
          expect(sentRetrieval, hasLength(2));
          expect(session.transcript!.finalAssistant, isNull);
        default:
          expect(_failureOf(result), AgentTurnFailure.scopeUnavailable);
          expect(sentRetrieval, hasLength(2));
          expect(firstOutput, contains(passage));
          expect(
              (await harness.messagesOf(cid))
                  .where((m) => m.role == ConversationMessageRole.assistant),
              isEmpty);
          final retained = session.transcript!.toolGroups
              .where((g) => g.call.callId == 'retrieve');
          if (scenario == _RetrievalHistoryCase.detachedAfterPruning) {
            expect(retained, isEmpty);
          } else {
            expect(retained.single.receipt.failure,
                CapabilityFailure.accessDenied);
            expect(jsonDecode(retained.single.result.output)['error']['code'],
                'access_denied');
          }
      }
    });
  }
}

String _toolEvent(String id, String name, String args) =>
    _sseEvent('response.output_item.done', {
      'item': {
        'type': 'function_call',
        'id': id,
        'call_id': id,
        'name': name,
        'arguments': args
      }
    });

String _sseEvent(String type, Map<String, Object?> payload) =>
    'event: $type\ndata: ${jsonEncode(payload)}\n\n';
