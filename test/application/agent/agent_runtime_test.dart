import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:shiroha_quiz/application/agent/agent_surface.dart';
import 'package:shiroha_quiz/application/modules/module_composition.dart';
import 'package:shiroha_quiz/application/modules/production_modules.dart';
import '../modules/module_test_support.dart';
import '../modules/module_service_fakes.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shiroha_quiz/application/backup/backup_restore_gate.dart';
import 'package:path/path.dart' as p;
import 'package:shiroha_quiz/application/capabilities/capability.dart';
import 'package:shiroha_quiz/application/study_query/study_capabilities.dart';
import 'package:shiroha_quiz/application/study_query/study_query_dtos.dart';
import 'package:shiroha_quiz/application/study_query/study_query_service.dart';
import '../capabilities/capability_test_support.dart';
import 'package:shiroha_quiz/application/agent/agent_config.dart';
import 'package:shiroha_quiz/core/observability/app_logger.dart';
import 'package:shiroha_quiz/core/observability/log_record.dart';
import 'package:shiroha_quiz/core/observability/trace_context.dart';
import 'package:shiroha_quiz/application/agent/agent_config_service.dart';
import 'package:shiroha_quiz/application/projects/project_service.dart';
import 'package:shiroha_quiz/data/repositories/agent_config_repository.dart';
import 'package:shiroha_quiz/data/repositories/conversation_repository.dart';
import 'package:shiroha_quiz/data/repositories/project_repository.dart';
import 'package:shiroha_quiz/application/agent/agent_provider.dart';
import 'package:shiroha_quiz/services/agent/deepseek_responses_provider.dart';
import 'package:shiroha_quiz/services/agent/deepseek_responses_sse_parser.dart';
import 'package:shiroha_quiz/application/agent/agent_retrieval_tool.dart';
import 'package:shiroha_quiz/application/agent/retrieval_egress_grant.dart';
import 'package:shiroha_quiz/application/agent/agent_runtime.dart';
import 'package:shiroha_quiz/application/agent/agent_runtime_limits.dart';
import 'package:shiroha_quiz/application/agent/agent_study_plan_tool_catalog.dart';
import 'package:shiroha_quiz/application/agent/agent_study_plan_tool_dispatcher.dart';
import 'package:shiroha_quiz/application/agent/agent_study_tool_catalog.dart';
import 'package:shiroha_quiz/application/agent/agent_study_tool_dispatcher.dart';
import 'package:shiroha_quiz/application/agent/agent_turn.dart';
import 'package:shiroha_quiz/application/agent/agent_turn_transcript.dart';
import 'package:shiroha_quiz/application/agent/agent_tool_projection.dart';
import 'package:shiroha_quiz/application/agent/agent_write_proposal_tool_catalog.dart';
import 'package:shiroha_quiz/application/agent/agent_write_proposal_tool_dispatcher.dart';
import 'package:shiroha_quiz/application/conversations/conversation_repository.dart';
import 'package:shiroha_quiz/application/conversations/conversation_service.dart';
import 'package:shiroha_quiz/application/retrieval/retrieval.dart';
import 'package:shiroha_quiz/application/retrieval/retrieval_ports.dart';
import 'package:shiroha_quiz/application/retrieval/retrieval_service.dart';
import 'package:shiroha_quiz/application/safe_write/agent_write_persistence.dart';
import 'package:shiroha_quiz/application/safe_write/agent_write_proposal_service.dart';
import 'package:shiroha_quiz/application/study_plan/study_plan_draft_service.dart';
import 'package:shiroha_quiz/application/study_plan/study_plan_ports.dart';
import 'package:shiroha_quiz/core/database/database_helper.dart';
import 'package:shiroha_quiz/data/repositories/library_file_repository.dart';
import 'package:shiroha_quiz/data/repositories/parsed_artifact_repository.dart';
import 'package:shiroha_quiz/data/repositories/retrieval_index_repository.dart';
import 'package:shiroha_quiz/domain/content/content_node.dart';
import 'package:shiroha_quiz/domain/content/rich_content.dart';
import 'package:shiroha_quiz/domain/conversations/conversation.dart';
import 'package:shiroha_quiz/domain/conversations/conversation_message.dart';
import 'package:shiroha_quiz/domain/assets/library_file.dart';
import 'package:shiroha_quiz/domain/question/question_draft_v2.dart';
import 'package:shiroha_quiz/domain/retrieval/retrieval_chunk.dart';
import 'package:shiroha_quiz/domain/source/source_document.dart';
import 'package:shiroha_quiz/domain/study_plan/study_plan_values.dart';
import 'package:shiroha_quiz/domain/source/source_part.dart';
import 'package:shiroha_quiz/domain/source/source_ref.dart';
import 'package:shiroha_quiz/services/file_library/managed_artifact_storage_adapter.dart';
import 'package:shiroha_quiz/services/file_library/managed_file_storage_adapter.dart';
import 'package:shiroha_quiz/services/parsed_artifacts/deterministic_parsed_artifact_generation_adapter.dart';
import 'package:shiroha_quiz/services/parsed_artifacts/parsed_artifact_lifecycle_service.dart';
import 'package:shiroha_quiz/services/retrieval/deterministic_source_chunker.dart';
import 'package:shiroha_quiz/services/retrieval/parsed_artifact_retrieval_source.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'controlled_timer.dart';

part 'agent_read_continuation_cases.dart';
part 'agent_retrieval_continuation_cases.dart';

typedef _Script = Stream<AgentProviderEvent> Function(
  AgentProviderRequest request,
  AgentCancellationToken token,
);

enum _TimeoutSource { roundDeadline, turnDeadline, providerTimeout }

void main() {
  setUp(BackupRestoreMutationGate.resetForTesting);
  tearDown(BackupRestoreMutationGate.resetForTesting);
  _readContinuationTests();
  _retrievalContinuationTests();

  group('AR-R4 source contribution integration', () {
    for (final enabled in [true, false]) {
      test(
          'fixture executes through unchanged generic turn protocol: enabled=$enabled',
          () async {
        final writes = ModuleWritePort();
        final defaults = buildDefaultModules(
            study: StudyQueryService(
                questionQuery: CapabilityQuestionPort(),
                metricsQuery: CapabilityMetricsPort(),
                clock: const CapabilityClock()),
            retrieval: RetrievalService(
                scopeResolver: ModuleScope(),
                artifactSource: ModuleSource(),
                index: ModuleIndex(RetrievalBuildEffect.unchanged),
                chunker: const DeterministicSourceChunker()),
            missingAnswerPersistence: writes,
            missingAnswerProposals: AgentWriteProposalService(writes),
            studyPlan: StudyPlanDraftService(
                planningPort: ModulePlanningPort(),
                draftIdFactory: () => 'fixture-draft',
                clock: () => DateTime.utc(2026, 8, 10)));
        final composition = const ModuleComposer()
            .compose([...defaults, if (enabled) fixtureModule()]);
        final harness =
            _Harness(agentSurface: composition.agentSurface, scripts: [
          _toolRound([_call('fixture-call', name: 'fixture_tool')],
              const _TestContinuationState('fixture-private')),
          _finalAnswer('fixture final'),
        ]);
        final (cid, mid) = await harness.seedUser('synthetic User');
        final session =
            harness.runtime.startTurn(conversationId: cid, userMessageId: mid);
        expect(await session.result, isA<AgentTurnSuccess>());
        final requests = harness.provider.requests;
        expect(requests.first.tools.map((d) => d.name), [
          if (enabled) 'fixture_tool',
          ...AgentStudyToolCatalog.toolNames,
          AgentWriteProposalToolCatalog.toolName,
          AgentStudyPlanToolCatalog.toolName
        ]);
        expect(
            requests.first.systemPrompt.contains('Synthetic fixture guidance'),
            enabled);
        final group = session.transcript!.toolGroups.single;
        expect(
            group.receipt.status,
            enabled
                ? CapabilityExecutionStatus.completed
                : CapabilityExecutionStatus.notStarted);
        expect(group.receipt.knownEffect, CapabilityEffect.none);
        if (enabled) {
          expect(group.receipt.capabilityId, fixtureId);
          expect(jsonDecode(group.result.output)['result'], 'fixture result');
        } else {
          expect(
              group.result.output,
              await AgentStudyToolDispatcher(
                      service: StudyQueryService(
                          questionQuery: CapabilityQuestionPort(),
                          metricsQuery: CapabilityMetricsPort()))
                  .dispatch('fixture_tool', '{}'));
        }
        expect(harness.dispatcher.calls, isEmpty);
        expect(
            (await harness.messagesOf(cid))
                .where((m) => m.role == ConversationMessageRole.assistant),
            hasLength(1));
        expect(session.transcript!.finalAssistant!.content, 'fixture final');
      });
    }

    test('Runtime rejects Agent surfaces exposing COMMIT/DESTRUCTIVE uniformly',
        () {
      for (final permission in [
        CapabilityPermission.commit,
        CapabilityPermission.destructive
      ]) {
        final surface = AgentSurface([
          RegisteredAgentProjection(
              capabilityId: fixtureId,
              permission: permission,
              definition: AgentFunctionToolDefinition(
                  name: 'privileged_tool',
                  description: 'Synthetic privileged fixture.',
                  inputSchema: const <String, Object?>{
                    'type': 'object',
                    'properties': <String, Object?>{}
                  }),
              dispatch: (_) async => throw StateError('must never dispatch'))
        ]);
        expect(() => _Harness(agentSurface: surface), throwsArgumentError);
      }
    });
  });

  group('AR-R3 transcript / receipt integration', () {
    for (final batchSize in [1, 2]) {
      test(
          'default byte bounds reject an indivisible READ batch after execution: $batchSize',
          () async {
        final harness = _Harness(fallbackProfileId: 'fallback', scripts: [
          _toolRound([for (var n = 0; n < batchSize; n++) _call('read-$n')],
              const _TestContinuationState('private')),
          _finalAnswer('forbidden'),
        ]);
        final output = jsonEncode({
          'ok': true,
          'result': {'text': 'x' * (batchSize == 1 ? 65500 : 40000)}
        });
        expect(utf8.encode(output).length, lessThanOrEqualTo(65536));
        harness.dispatcher.output = output;
        final (cid, mid) = await harness.seedUser('current User target');
        final session =
            harness.runtime.startTurn(conversationId: cid, userMessageId: mid);
        expect(_failureOf(await session.result),
            AgentTurnFailure.historyLimitExceeded);
        expect(harness.dispatcher.calls, hasLength(batchSize));
        expect(harness.provider.callCount, 1);
        expect(harness.fallbackProvider.callCount, 0);
        expect(session.transcript!.toolGroups, isEmpty);
        expect(
            (await harness.messagesOf(cid))
                .where((m) => m.role == ConversationMessageRole.assistant),
            isEmpty);
      });
    }

    for (final w0 in [false, true]) {
      test(
          'default byte failure after STAGE retains reconciliation without repeat: W0=$w0',
          () async {
        final harness =
            _Harness(wireProposal: w0, wireStudyPlan: !w0, scripts: [
          _toolRound([w0 ? _proposalCall('stage') : _studyPlanCall('stage')],
              const _TestContinuationState('stage-private')),
          _toolRound([_call('large-read')],
              const _TestContinuationState('read-private')),
          _finalAnswer('forbidden'),
        ]);
        harness.dispatcher.output = jsonEncode({
          'ok': true,
          'result': {'text': 'x' * 65500}
        });
        final (cid, mid) = await harness.seedUser('current User target');
        final session =
            harness.runtime.startTurn(conversationId: cid, userMessageId: mid);
        expect(_failureOf(await session.result),
            AgentTurnFailure.historyLimitExceeded);
        final receipt = session.transcript!.completedEffects.single;
        expect(receipt.status, CapabilityExecutionStatus.completed);
        expect(receipt.knownEffect, CapabilityEffect.proposalStaged);
        expect(receipt.reconciliation, isNotNull);
        expect(session.transcript!.toolGroups.single.receipt, same(receipt));
        expect(harness.dispatcher.calls, hasLength(1));
        expect(harness.provider.callCount, 2);
        expect(harness.proposalPersistence.commitCalls, isEmpty);
        // W0 has one projection admission and one owning service admission;
        // a repeated STAGE would add another pair and another receipt.
        if (w0) {
          expect(harness.proposalPersistence.admissionRequests, hasLength(2));
        }
        expect(
            (await harness.messagesOf(cid))
                .where((m) => m.role == ConversationMessageRole.assistant),
            isEmpty);
      });
    }

    for (final fullTarget in [false, true]) {
      test(
          'default RAG result preserves whole output or fails closed: fullTarget=$fullTarget',
          () async {
        final harness = _Harness(wireRetrieval: true, scripts: [
          _toolRound([
            _call('rag',
                name: AgentRetrievalToolCatalog.toolName,
                arguments: '{"query":"function","file_ids":["file-1"]}')
          ], const _TestContinuationState('rag-private')),
          (request, token) async* {
            final output = request.toolOutputs.single.output;
            expect(utf8.encode(output).length, lessThanOrEqualTo(65536));
            final hits = (jsonDecode(output) as Map)['result']['hits'] as List;
            expect(hits, hasLength(4));
            for (final hit in hits) {
              expect(hit['content'], 'x' * RetrievalService.maxHitBytes);
            }
            yield AgentProviderTextDelta('OK');
            yield AgentProviderCompleted('final');
          },
        ]);
        harness.retrievalIndex.hits = [
          for (var n = 0; n < 4; n++)
            _runtimeHit('x' * RetrievalService.maxHitBytes)
        ];
        harness.retrievalIndex.buildEffect = RetrievalBuildEffect.derivedCache;
        final (cid, mid) = await harness
            .seedUser(fullTarget ? 'u' * 42000 : 'User', fileIds: ['file-1']);
        final session = harness.runtime.startTurnWithRetrieval(
            conversationId: cid,
            userMessageId: mid,
            approval: RetrievalEgressApproval(const ['file-1']));
        final result = await session.result;
        expect(harness.retrievalIndex.searchCalls, 1);
        if (fullTarget) {
          expect(_failureOf(result), AgentTurnFailure.historyLimitExceeded);
          expect(harness.provider.callCount, 1);
          expect(session.transcript!.toolGroups, isEmpty);
        } else {
          expect(result, isA<AgentTurnSuccess>());
          expect(harness.provider.callCount, 2);
          expect(session.transcript!.toolGroups, hasLength(1));
        }
        expect(session.transcript!.completedEffects.single.knownEffect,
            CapabilityEffect.derivedCache);
        expect(
            (await harness.messagesOf(cid))
                .where((m) => m.role == ConversationMessageRole.assistant),
            fullTarget ? isEmpty : hasLength(1));
      });
    }

    for (final limits in [
      const AgentRuntimeLimits(maxHistoryUtf8Bytes: 12),
      const AgentRuntimeLimits(maxHistoryMessages: 1),
    ]) {
      test(
          'final answer survives a full history budget: '
          '${limits.maxHistoryMessages}/${limits.maxHistoryUtf8Bytes}',
          () async {
        final harness = _Harness(limits: limits, scripts: [_finalAnswer('OK')]);
        final (cid, mid) = await harness.seedUser('你你你你');
        final session =
            harness.runtime.startTurn(conversationId: cid, userMessageId: mid);
        expect(await session.result, isA<AgentTurnSuccess>());
        expect((await harness.messagesOf(cid)).map((m) => m.content),
            ['你你你你', 'OK']);
        expect(harness.repository.appendCalls, 1);
        expect(session.transcript!.finalAssistant!.content, 'OK');
        expect(session.transcript!.entries, hasLength(1));
      });
    }

    for (final bytePressure in [false, true]) {
      test(
          'Provider history stays fixed across two pruned tool rounds: bytes=$bytePressure',
          () async {
        final contents = bytePressure
            ? ['a' * (64 * 1024 - 4), 'User']
            : [for (var i = 0; i < 39; i++) 'old-$i', 'User'];
        const first = _TestContinuationState('first-private');
        const second = _TestContinuationState('second-private');
        late AgentTurnSession session;
        final harness = _Harness(scripts: [
          (request, token) async* {
            expect(request.messages.map((m) => m.content), contents);
            yield _call('one');
            yield AgentProviderCompleted('one', continuationState: first);
          },
          (request, token) async* {
            expect(request.messages.map((m) => m.content), contents);
            expect(request.continuationState, same(first));
            expect(request.toolOutputs.single.callId, 'one');
            expect(
                session.transcript!.entries
                    .whereType<AgentTranscriptVisibleMessage>()
                    .length,
                lessThan(contents.length));
            yield _call('two');
            yield AgentProviderCompleted('two', continuationState: second);
          },
          (request, token) async* {
            expect(request.messages.map((m) => m.content), contents);
            expect(request.continuationState, same(second));
            expect(request.toolOutputs.single.callId, 'two');
            expect(session.transcript!.toolGroups.map((g) => g.call.callId),
                ['one', 'two']);
            yield AgentProviderTextDelta('OK');
            yield AgentProviderCompleted('final');
          },
        ]);
        final (cid, mid) = await harness.seedThread(contents);
        session =
            harness.runtime.startTurn(conversationId: cid, userMessageId: mid);
        expect(await session.result, isA<AgentTurnSuccess>());
        expect(harness.provider.callCount, 3);
        expect(harness.dispatcher.calls, hasLength(2));
      });
    }

    test(
        'READ, W0, SPL and RAG form complete ordered groups; private state stays isolated',
        () async {
      final sink = _MemoryLogSink();
      AppLogger.setSink(sink);
      addTearDown(() => AppLogger.setSink(null));
      const private =
          _TestContinuationState('PRIVATE_REASONING provider-private-state');
      late AgentTurnSession session;
      AgentTurnTranscriptSnapshot? observed;
      final harness = _Harness(
          wireProposal: true,
          wireStudyPlan: true,
          wireRetrieval: true,
          scripts: [
            _toolRound([
              _call('read', arguments: '{"marker":"PRIVATE_TOOL_ARGUMENT"}'),
              _proposalCall('w0'),
              _studyPlanCall('spl'),
              _call('rag',
                  name: AgentRetrievalToolCatalog.toolName,
                  arguments: '{"query":"function","file_ids":["file-1"]}')
            ], private),
            (request, token) async* {
              expect(request.continuationState, same(private));
              observed = session.transcript;
              final groups = observed!.toolGroups;
              expect(groups.map((g) => g.call.callId),
                  ['read', 'w0', 'spl', 'rag']);
              for (final group in groups) {
                expect(group.result.callId, group.call.callId);
                expect(
                    group.receipt.status, CapabilityExecutionStatus.completed);
                expect(group.receipt.executionId, isNotEmpty);
              }
              expect(groups[0].receipt.knownEffect, CapabilityEffect.none);
              for (final group in [groups[1], groups[2]]) {
                expect(
                    group.receipt.knownEffect, CapabilityEffect.proposalStaged);
                expect(group.receipt.reconciliation, isNotNull);
              }
              expect(groups[3].receipt.knownEffect, CapabilityEffect.none);
              expect(groups[3].egress!.providerProfileId, 'profile-a');
              expect(groups[3].egress!.grant.sourceUserMessageId, isNotEmpty);
              expect(groups[3].result.output, contains('PRIVATE_RAG'));
              final visible =
                  observed!.entries.whereType<AgentTranscriptVisibleMessage>();
              expect(visible.single.content, 'PRIVATE_USER');
              expect(visible.single.isCurrentUser, isTrue);
              yield AgentProviderTextDelta('final visible answer');
              yield AgentProviderCompleted('final');
            },
          ]);
      harness.dispatcher.output =
          '{"ok":true,"result":{"marker":"PRIVATE_TOOL_RESULT"}}';
      harness.retrievalIndex.hits = [_runtimeHit('PRIVATE_RAG')];
      final (cid, mid) =
          await harness.seedUser('PRIVATE_USER', fileIds: ['file-1']);
      session = harness.runtime.startTurnWithRetrieval(
          conversationId: cid,
          userMessageId: mid,
          approval: RetrievalEgressApproval(['file-1']));
      expect(await session.result, isA<AgentTurnSuccess>());
      await Future<void>.delayed(Duration.zero);
      expect(
          session.transcript!.toolGroups,
          hasLength(
              4)); // Immutable terminal evidence belongs to this session only.
      final messages = await harness.messagesOf(cid);
      expect(
          messages
              .where((m) => m.role == ConversationMessageRole.assistant)
              .single
              .content,
          'final visible answer');
      expect(messages.map((m) => m.content).join(),
          isNot(contains('provider-private-state')));
      await AppLogger.flush();
      final logs = sink.records.map((r) => r.toJson()).join();
      for (final marker in [
        'PRIVATE_USER',
        'PRIVATE_TOOL_ARGUMENT',
        'PRIVATE_TOOL_RESULT',
        'PRIVATE_RAG',
        'PRIVATE_REASONING',
        'provider-private-state'
      ]) {
        expect(logs, isNot(contains(marker)));
      }
      expect(
          observed!.entries
              .whereType<AgentTranscriptVisibleMessage>()
              .map((m) => m.content)
              .join(),
          isNot(contains('PRIVATE_REASONING')));
    });

    for (final incomplete in [false, true]) {
      test(
          'failed/incomplete round calls and visible fragments never become canonical: incomplete=$incomplete',
          () async {
        late AgentTurnSession session;
        AgentTurnTranscriptSnapshot? observed;
        final harness = _Harness(scripts: [
          (request, token) async* {
            yield AgentProviderTextDelta('failed fragment');
            yield _call('never-dispatch');
            if (!incomplete) {
              throw const AgentProviderException(
                  AgentProviderFailure.temporarilyUnavailable);
            }
            yield const AgentProviderFailureTerminal(
                AgentProviderException.detailed(
                    ProviderFailureCode.incompleteUnknown,
                    legacyFailure: AgentProviderFailure.incompleteResponse));
          }
        ]);
        final (cid, mid) = await harness.seedUser('User');
        session =
            harness.runtime.startTurn(conversationId: cid, userMessageId: mid);
        final subscription = session.events.listen((event) {
          if (event is AgentTurnFailedEvent) observed = session.transcript;
        });
        expect(await session.result, isA<AgentTurnFailed>());
        await Future<void>.delayed(Duration.zero);
        expect(observed!.toolGroups, isEmpty);
        expect(
            observed!.entries
                .whereType<AgentTranscriptVisibleMessage>()
                .single
                .content,
            'User');
        expect(harness.dispatcher.calls, isEmpty);
        expect(
            (await harness.messagesOf(cid))
                .where((m) => m.role == ConversationMessageRole.assistant),
            isEmpty);
        await subscription.cancel();
      });
    }

    test(
        'unclassified projection failure records unknown outcome and ends turn without retry or fallback',
        () async {
      late AgentTurnSession session;
      AgentTurnTranscriptSnapshot? observed;
      final harness = _Harness(fallbackProfileId: 'fallback', fallbackScripts: [
        _finalAnswer('forbidden')
      ], scripts: [
        _toolRound(
            [_call('uncertain')], const _TestContinuationState('private')),
        _finalAnswer('must not receive a claimed resolved tool result'),
      ]);
      harness.dispatcher.projectionThrowable =
          StateError('PRIVATE_TOOL_RESULT');
      final (cid, mid) = await harness.seedUser('User');
      session =
          harness.runtime.startTurn(conversationId: cid, userMessageId: mid);
      final subscription = session.events.listen((event) {
        if (event is AgentTurnFailedEvent) observed = session.transcript;
      });
      expect(_failureOf(await session.result), AgentTurnFailure.internalError);
      await Future<void>.delayed(Duration.zero);
      expect(harness.provider.callCount, 1);
      expect(harness.fallbackProvider.callCount, 0);
      expect(observed!.toolGroups, isEmpty);
      expect(observed!.unresolved.single.callId, 'uncertain');
      expect(observed!.unresolved.single.receipt.status,
          CapabilityExecutionStatus.outcomeUnknown);
      expect(observed!.unresolved.single.receipt.knownEffect, isNull);
      expect(session.transcript!.unresolved, hasLength(1));
      await subscription.cancel();
    });

    test(
        'completed visible text is canonical without duplicating the existing Provider history envelope',
        () async {
      const state = _TestContinuationState('same-provider-private');
      late AgentTurnSession session;
      final harness = _Harness(scripts: [
        (request, token) async* {
          yield AgentProviderTextDelta('intermediate ');
          yield _call('read');
          yield AgentProviderCompleted('tools', continuationState: state);
        },
        (request, token) async* {
          expect(request.messages.map((m) => m.content), ['User']);
          expect(request.continuationState, same(state));
          expect(
              session.transcript!.entries
                  .whereType<AgentTranscriptVisibleMessage>()
                  .map((m) => m.content),
              ['User', 'intermediate ']);
          yield AgentProviderTextDelta('final');
          yield AgentProviderCompleted('final');
        },
      ]);
      final (cid, mid) = await harness.seedUser('User');
      session =
          harness.runtime.startTurn(conversationId: cid, userMessageId: mid);
      final result = await session.result;
      expect(result, isA<AgentTurnSuccess>());
      expect((result as AgentTurnSuccess).assistantMessage.content,
          'intermediate final');
      expect(session.transcript!.toolGroups.single.receipt.knownEffect,
          CapabilityEffect.none);
    });

    for (final timeout in [false, true]) {
      test(
          'interruption during typed handler produces unresolved evidence without another dispatch: timeout=$timeout',
          () async {
        final entered = Completer<void>();
        final pending = Completer<void>();
        final harness = _Harness(
            limits: const AgentRuntimeLimits(
                turnTimeout: Duration(milliseconds: 200)),
            scripts: [
              _toolRound(
                  [_call('pending')], const _TestContinuationState('private')),
              _finalAnswer('forbidden'),
            ]);
        harness.dispatcher.onDispatch = (_) async {
          entered.complete();
          await pending.future;
        };
        final (cid, mid) = await harness.seedUser('User');
        final session =
            harness.runtime.startTurn(conversationId: cid, userMessageId: mid);
        await entered.future;
        if (!timeout) session.cancel();
        expect(_failureOf(await session.result),
            timeout ? AgentTurnFailure.timeout : AgentTurnFailure.cancelled);
        final snapshot = session.transcript!;
        expect(snapshot.toolGroups, isEmpty);
        expect(snapshot.unresolved.single.receipt.status,
            CapabilityExecutionStatus.outcomeUnknown);
        expect(harness.dispatcher.calls, hasLength(1));
        expect(harness.provider.callCount, 1);
        pending.complete();
        await Future<void>.delayed(Duration.zero);
        expect(
            (await harness.messagesOf(cid))
                .where((m) => m.role == ConversationMessageRole.assistant),
            isEmpty);
      });
    }

    test('cancel before config dispatches no Provider or tool', () async {
      final harness = _Harness(scripts: [_finalAnswer('forbidden')]);
      final (cid, mid) = await harness.seedUser('User');
      final session =
          harness.runtime.startTurn(conversationId: cid, userMessageId: mid);
      session.cancel();
      expect(_failureOf(await session.result), AgentTurnFailure.cancelled);
      expect(harness.provider.callCount, 0);
      expect(harness.dispatcher.calls, isEmpty);
    });

    test(
        'cancel/persist race confirms the already appended Assistant exactly once',
        () async {
      final appendEntered = Completer<void>(), release = Completer<void>();
      final harness = _Harness(scripts: [_finalAnswer('one final answer')]);
      final (cid, mid) = await harness.seedUser('User');
      harness.repository.beforeAssistantAppend = () async {
        appendEntered.complete();
        await release.future;
      };
      final session =
          harness.runtime.startTurn(conversationId: cid, userMessageId: mid);
      await appendEntered.future;
      session.cancel();
      release.complete();
      expect(await session.result, isA<AgentTurnSuccess>());
      expect(
          (await harness.messagesOf(cid))
              .where((m) => m.role == ConversationMessageRole.assistant),
          hasLength(1));
      await Future<void>.delayed(Duration.zero);
      expect(
          await harness.runtime
              .startTurn(conversationId: cid, userMessageId: mid)
              .result,
          isA<AgentTurnAlreadyCompleted>());
      expect(harness.provider.callCount, 1);
    });

    for (final afterCompletion in [false, true]) {
      test(
          'shared deadline receipt wins Coordinator timer race; completed=$afterCompletion',
          () async {
        final harness = _Harness(scripts: [
          _toolRound(
              [_call('deadline')], const _TestContinuationState('private')),
          _finalAnswer('forbidden'),
        ]);
        if (afterCompletion) {
          harness.dispatcher.releaseFailure =
              CapabilityFailure.deadlineExceeded;
        } else {
          harness.dispatcher.executionFailure =
              CapabilityFailure.deadlineExceeded;
        }
        final (cid, mid) = await harness.seedUser('User');
        final session =
            harness.runtime.startTurn(conversationId: cid, userMessageId: mid);
        expect(_failureOf(await session.result), AgentTurnFailure.timeout);
        final snapshot = session.transcript!;
        if (afterCompletion) {
          expect(snapshot.unresolved, isEmpty);
          expect(snapshot.toolGroups.single.receipt.status,
              CapabilityExecutionStatus.completed);
          expect(snapshot.toolGroups.single.receipt.knownEffect,
              CapabilityEffect.none);
        } else {
          expect(snapshot.toolGroups, isEmpty);
          expect(snapshot.unresolved.single.receipt.status,
              CapabilityExecutionStatus.outcomeUnknown);
          expect(snapshot.unresolved.single.receipt.knownEffect, isNull);
        }
        expect(harness.dispatcher.calls, hasLength(1));
        expect(harness.provider.callCount, 1);
        expect(
            (await harness.messagesOf(cid))
                .where((m) => m.role == ConversationMessageRole.assistant),
            isEmpty);
      });
    }

    test(
        'SPL completed stage remains evidenced when required context cannot fit',
        () async {
      final harness = _Harness(
          wireStudyPlan: true,
          limits: const AgentRuntimeLimits(maxHistoryMessages: 1),
          scripts: [
            _toolRound([_studyPlanCall('stage')],
                const _TestContinuationState('private')),
            _finalAnswer('forbidden'),
          ]);
      final (cid, mid) = await harness.seedUser('User');
      final session =
          harness.runtime.startTurn(conversationId: cid, userMessageId: mid);
      expect(_failureOf(await session.result),
          AgentTurnFailure.historyLimitExceeded);
      expect(session.transcript!.toolGroups, isEmpty);
      final receipt = session.transcript!.completedEffects.single;
      expect(receipt.status, CapabilityExecutionStatus.completed);
      expect(receipt.knownEffect, CapabilityEffect.proposalStaged);
      expect(receipt.reconciliation, isNotNull);
      expect(harness.provider.callCount, 1);
    });

    test(
        'whole required tool batch cannot fit: safe bounded failure, no fabricated result',
        () async {
      final harness = _Harness(
          limits: const AgentRuntimeLimits(maxHistoryMessages: 2),
          scripts: [
            _toolRound([_call('one'), _call('two')],
                const _TestContinuationState('private')),
            _finalAnswer('forbidden'),
          ]);
      final (cid, mid) = await harness.seedUser('User');
      final session =
          harness.runtime.startTurn(conversationId: cid, userMessageId: mid);
      expect(_failureOf(await session.result),
          AgentTurnFailure.historyLimitExceeded);
      expect(harness.dispatcher.calls, hasLength(2));
      expect(harness.provider.callCount, 1);
      expect(
          (await harness.messagesOf(cid))
              .where((m) => m.role == ConversationMessageRole.assistant),
          isEmpty);
    });
  });

  group('AR-R2 real Runtime / typed study integration', () {
    for (final failProvider in [false, true]) {
      test(
          'typed READ preserves budget closure, terminal and fallback: failure=$failProvider',
          () async {
        final questions = CapabilityQuestionPort();
        final metrics = CapabilityMetricsPort();
        final service = StudyQueryService(
            questionQuery: questions,
            metricsQuery: metrics,
            clock: const CapabilityClock());
        final definitions = StudyCapabilities.definitions(service);
        final typed = definitions[1]
            as CapabilityDefinition<GetStudyOverviewInput, StudyOverview>;
        var handlerEntries = 0;
        final executor = CapabilityExecutor(ApplicationCapabilityRegistry([
          definitions[0],
          CapabilityDefinition<GetStudyOverviewInput, StudyOverview>(
              id: typed.id,
              permission: typed.permission,
              permittedEffects: typed.permittedEffects,
              semantics: typed.semantics,
              authorize: typed.authorize,
              handler: CapabilityHandler<GetStudyOverviewInput, StudyOverview>(
                  (input, context, evidence) async {
                handlerEntries++;
                final result =
                    await typed.handler.invoke(input, context, evidence);
                expect(result.effect, CapabilityEffect.none);
                expect(result.output, isA<StudyOverview>());
                return result;
              })),
          ...definitions.skip(2),
        ]));
        final harness = _Harness(
            studyOverride:
                AgentStudyToolDispatcher(service: service, executor: executor),
            limits: const AgentRuntimeLimits(maxLocalCalls: 1),
            fallbackProfileId: 'profile-fallback',
            fallbackScripts: [
              _finalAnswer('must not run')
            ],
            scripts: [
              _toolRound([
                _call('typed-read',
                    name: 'get_study_overview', arguments: '{"timezone":"UTC"}')
              ], const _TestContinuationState('typed')),
              (request, token) async* {
                expect(request.tools, isEmpty);
                expect(request.enableNativeWebSearch, isFalse);
                expect(jsonDecode(request.toolOutputs.single.output), {
                  'ok': true,
                  'result': {
                    'question_count': 1,
                    'mastered_count': 0,
                    'due_count': 1,
                    'today_practice_count': 0,
                    'wrong_question_count': 1
                  }
                });
                if (failProvider) {
                  throw const AgentProviderException(
                      AgentProviderFailure.temporarilyUnavailable);
                }
                yield AgentProviderTextDelta('typed answer');
                yield AgentProviderCompleted('typed-final');
              },
            ]);
        final (cid, mid) = await harness.seedUser('question');
        final result = await harness.runtime
            .startTurn(conversationId: cid, userMessageId: mid)
            .result;
        expect(handlerEntries, 1);
        expect(metrics.calls, ['overview']);
        expect(harness.dispatcher.calls, isEmpty);
        expect(harness.provider.callCount, 2);
        expect(harness.fallbackProvider.callCount, 0);
        expect(result,
            failProvider ? isA<AgentTurnFailed>() : isA<AgentTurnSuccess>());
        expect(
            (await harness.messagesOf(cid))
                .where((m) => m.role == ConversationMessageRole.assistant),
            failProvider ? isEmpty : hasLength(1));
      });
    }
  });

  group('AR-R1 fallback parity and terminal evidence', () {
    tearDown(() => AppLogger.setSink(null));
    for (final code in ProviderFailureCode.values) {
      test('clean turn compatibility ${code.code}', () async {
        final sink = _MemoryLogSink();
        AppLogger.setSink(sink);
        final eligible = !const {
          ProviderFailureCode.invalidRequest,
          ProviderFailureCode.unsupportedCapability,
        }.contains(code);
        final harness = _Harness(
          fallbackProfileId: 'profile-fallback',
          scripts: [
            (request, token) async* {
              throw AgentProviderException.detailed(code);
            }
          ],
          fallbackScripts: [_finalAnswer('fallback answer')],
        );
        final (cid, mid) = await harness.seedUser('private-marker');
        final result = await harness.runtime
            .startTurn(conversationId: cid, userMessageId: mid)
            .result;
        expect(harness.fallbackProvider.callCount, eligible ? 1 : 0);
        expect(result,
            eligible ? isA<AgentTurnSuccess>() : isA<AgentTurnFailed>());
        if (!eligible) {
          expect(
              _failureOf(result),
              code == ProviderFailureCode.unsupportedCapability
                  ? AgentTurnFailure.unsupportedCapability
                  : AgentTurnFailure.providerMalformed);
        }
        final messages = await harness.messagesOf(cid);
        expect(
            messages.where((m) => m.role == ConversationMessageRole.assistant),
            eligible ? hasLength(1) : isEmpty);
        await AppLogger.flush();
        _expectRoundTerminals(sink, eligible ? 2 : 1);
        expect(
            sink.records
                .firstWhere(
                    (r) => r.data['stage'] == 'provider_round_completed')
                .data['failureCode'],
            code.code);
      });
    }

    for (final detailed in [false, true]) {
      for (final barrier in [
        'visible',
        'web',
        'read',
        'twoReads',
        'proposal',
        'studyPlan',
        'ragApproval',
        'ragGrant',
        'fallbackFailure'
      ]) {
        test('legacy=$detailed barrier=$barrier', () async {
          final sink = _MemoryLogSink();
          AppLogger.setSink(sink);
          final failure = detailed
              ? const AgentProviderException.detailed(
                  ProviderFailureCode.rateLimited)
              : const AgentProviderException(AgentProviderFailure.rateLimited);
          Stream<AgentProviderEvent> fail(AgentProviderRequest request,
              AgentCancellationToken token) async* {
            if (barrier == 'visible') {
              yield AgentProviderTextDelta('private-marker');
            }
            if (barrier == 'web') {
              yield const AgentProviderWebSearchEvent(
                  AgentProviderWebSearchPhase.searching);
            }
            throw failure;
          }

          final initialRounds = <_Script>[
            if (barrier == 'read' || barrier == 'twoReads')
              _toolRound([_call('c1', name: 'list_question_banks')],
                  const _TestContinuationState('s1')),
            if (barrier == 'twoReads')
              _toolRound([_call('c2', name: 'list_question_banks')],
                  const _TestContinuationState('s2')),
            if (barrier == 'proposal')
              _toolRound(
                  [_proposalCall('c1')], const _TestContinuationState('s1')),
            if (barrier == 'studyPlan')
              _toolRound(
                  [_studyPlanCall('c1')], const _TestContinuationState('s1')),
          ];
          final harness = _Harness(
            fallbackProfileId: 'profile-fallback',
            wireProposal: barrier == 'proposal',
            wireStudyPlan: barrier == 'studyPlan',
            wireRetrieval: barrier.startsWith('rag'),
            scripts: [...initialRounds, fail],
            fallbackScripts: [
              barrier == 'fallbackFailure' ? fail : _finalAnswer('must not run')
            ],
          );
          final (cid, mid) = await harness.seedUser('private-marker',
              fileIds: barrier == 'ragGrant' ? const ['file-1'] : const []);
          final session = barrier.startsWith('rag')
              ? harness.runtime.startTurnWithRetrieval(
                  conversationId: cid,
                  userMessageId: mid,
                  approval: RetrievalEgressApproval(const ['file-1']))
              : harness.runtime
                  .startTurn(conversationId: cid, userMessageId: mid);
          final events = <AgentTurnEvent>[];
          session.events.listen(events.add);
          expect(
              _failureOf(await session.result), AgentTurnFailure.rateLimited);
          expect(harness.fallbackProvider.callCount,
              barrier == 'fallbackFailure' ? 1 : 0);
          expect(harness.provider.callCount, initialRounds.length + 1);
          if (barrier == 'proposal') {
            expect(events.whereType<AgentTurnProposalStaged>(), hasLength(1));
          }
          if (barrier == 'studyPlan') {
            expect(events.whereType<AgentTurnStudyPlanDraftStaged>(),
                hasLength(1));
          }
          if (barrier == 'read' || barrier == 'twoReads') {
            expect(harness.dispatcher.calls, hasLength(initialRounds.length));
          }
          expect(
              (await harness.messagesOf(cid))
                  .where((m) => m.role == ConversationMessageRole.assistant),
              isEmpty);
          await AppLogger.flush();
          _expectRoundTerminals(sink,
              initialRounds.length + (barrier == 'fallbackFailure' ? 2 : 1));
        });
      }
    }

    for (final tail in <String>[
      'event: response.incomplete\ndata: {"type":"response.incomplete","response":{"incomplete_details":{"reason":"max_output_tokens"}}}\n\n',
      'event: response.failed\ndata: {"type":"response.failed","error":{"code":"rate_limit_exceeded"}}\n\n',
      '',
      'data: {private-marker\n\n',
      'event: response.completed\ndata: {"type":"response.completed","response":{"id":"r"}}\n\nevent: response.completed\ndata: {"type":"response.completed","response":{"id":"r2"}}\n\n',
    ]) {
      test(
          'parser failed complete-looking call never dispatches tail=${tail.length}',
          () async {
        const callItem =
            'event: response.output_item.done\ndata: {"type":"response.output_item.done","output_index":0,"item":{"type":"function_call","call_id":"c1","name":"list_question_banks","arguments":"{}"}}\n\n';
        final sink = _MemoryLogSink();
        AppLogger.setSink(sink);
        final harness = _Harness(scripts: [
          (request, token) => const DeepSeekResponsesSseParser()
              .parse(Stream.value(utf8.encode(callItem + tail)))
        ]);
        final (cid, mid) = await harness.seedUser('private-marker');
        expect(
            await harness.runtime
                .startTurn(conversationId: cid, userMessageId: mid)
                .result,
            isA<AgentTurnFailed>());
        expect(harness.dispatcher.calls, isEmpty);
        await AppLogger.flush();
        _expectRoundTerminals(sink, 1);
        expect(
            sink.records
                .singleWhere(
                    (r) => r.data['stage'] == 'provider_round_completed')
                .data['completeCallCount'],
            1);
        expect(jsonEncode(sink.records.map((r) => r.toJson()).toList()),
            isNot(contains('private-marker')));
      });
    }
  });

  group('B0 mutation lease lifecycle', () {
    test('real runtime releases the lease on terminal success', () async {
      final harness = _Harness(scripts: <_Script>[_finalAnswer('ok')]);
      final (conversationId, userMessageId) = await harness.seedUser(
        'question',
      );

      final result = await harness.runtime
          .startTurn(
            conversationId: conversationId,
            userMessageId: userMessageId,
          )
          .result;

      expect(result, isA<AgentTurnSuccess>());
      expect(BackupRestoreMutationGate.instance.activeMutationCount, 0);
      await BackupRestoreMutationGate.instance.enterQuiescence();
      BackupRestoreMutationGate.instance.exitQuiescence();
    });

    test('real runtime releases the lease on provider failure', () async {
      final harness = _Harness(scripts: <_Script>[
        (request, token) async* {
          throw const AgentProviderException(
            AgentProviderFailure.temporarilyUnavailable,
          );
        },
      ]);
      final (conversationId, userMessageId) = await harness.seedUser(
        'question',
      );

      final result = await harness.runtime
          .startTurn(
            conversationId: conversationId,
            userMessageId: userMessageId,
          )
          .result;

      expect(_failureOf(result), AgentTurnFailure.temporarilyUnavailable);
      expect(BackupRestoreMutationGate.instance.activeMutationCount, 0);
      await BackupRestoreMutationGate.instance.enterQuiescence();
      BackupRestoreMutationGate.instance.exitQuiescence();
    });

    test('real runtime releases the lease on cancellation', () async {
      final providerStarted = Completer<void>();
      final harness = _Harness(scripts: <_Script>[
        (request, token) async* {
          providerStarted.complete();
          await token.whenCancelled;
          throw const AgentProviderException(AgentProviderFailure.cancelled);
        },
      ]);
      final (conversationId, userMessageId) = await harness.seedUser(
        'question',
      );
      final session = harness.runtime.startTurn(
        conversationId: conversationId,
        userMessageId: userMessageId,
      );

      await providerStarted.future;
      session.cancel();
      final result = await session.result;

      expect(_failureOf(result), AgentTurnFailure.cancelled);
      expect(BackupRestoreMutationGate.instance.activeMutationCount, 0);
      await BackupRestoreMutationGate.instance.enterQuiescence();
      BackupRestoreMutationGate.instance.exitQuiescence();
    });
  });

  group('basic turn', () {
    test(
      'persists exactly one Assistant message for a simple answer',
      () async {
        final harness = _Harness(scripts: <_Script>[_finalAnswer('Hello')]);
        final (conversationId, userMessageId) = await harness.seedUser(
          'question',
        );

        final session = harness.runtime.startTurn(
          conversationId: conversationId,
          userMessageId: userMessageId,
        );
        final result = await session.result;

        expect(result, isA<AgentTurnSuccess>());
        final assistant = (result as AgentTurnSuccess).assistantMessage;
        expect(assistant.role, ConversationMessageRole.assistant);
        expect(assistant.content, 'Hello');
        expect(assistant.sequence, 2);
        final messages = await harness.messagesOf(conversationId);
        expect(
          messages.map((message) => message.role),
          <ConversationMessageRole>[
            ConversationMessageRole.user,
            ConversationMessageRole.assistant,
          ],
        );
        expect(messages.map((message) => message.content), <String>[
          'question',
          'Hello',
        ]);
        expect(harness.provider.callCount, 1);
        final request = harness.provider.requests.single;
        expect(request.messages.single.content, 'question');
        expect(request.messages.single.role, AgentProviderMessageRole.user);
        expect(request.systemPrompt, contains('You are Shiroha'));
        expect(
          request.tools.map((tool) => tool.name),
          AgentStudyToolCatalog.toolNames,
        );
        expect(request.enableNativeWebSearch, isFalse);
        expect(request.maxOutputTokens, 4096);
      },
    );

    test('streams transient deltas and persists one final message', () async {
      final harness = _Harness(
        scripts: <_Script>[
          _streamingAnswer(<String>['A', 'B']),
        ],
      );
      final (conversationId, userMessageId) = await harness.seedUser(
        'question',
      );
      final session = harness.runtime.startTurn(
        conversationId: conversationId,
        userMessageId: userMessageId,
      );
      final events = <AgentTurnEvent>[];
      session.events.listen(events.add);

      final result = await session.result;

      expect(result, isA<AgentTurnSuccess>());
      expect((result as AgentTurnSuccess).assistantMessage.content, 'AB');
      expect(
        events.whereType<AgentTurnTextDelta>().map((event) => event.text),
        <String>['A', 'B'],
      );
      expect(events.whereType<AgentTurnCompleted>(), hasLength(1));
      final messages = await harness.messagesOf(conversationId);
      expect(
        messages.where(
          (message) => message.role == ConversationMessageRole.assistant,
        ),
        hasLength(1),
      );
      expect(messages.last.content, 'AB');
    });
  });

  group('tool loop', () {
    test('retrieval tool is absent without grant and present with grant',
        () async {
      final without =
          _Harness(wireRetrieval: true, scripts: <_Script>[_finalAnswer('ok')]);
      final (withoutConversation, withoutMessage) =
          await without.seedUser('question', fileIds: const ['file-1']);
      await without.runtime
          .startTurn(
              conversationId: withoutConversation,
              userMessageId: withoutMessage)
          .result;
      expect(without.provider.requests.single.tools.map((tool) => tool.name),
          isNot(contains(AgentRetrievalToolCatalog.toolName)));
      expect(without.provider.requests.single.systemPrompt,
          contains('contents unavailable'));

      final withGrant =
          _Harness(wireRetrieval: true, scripts: <_Script>[_finalAnswer('ok')]);
      final (conversationId, userMessageId) =
          await withGrant.seedUser('question', fileIds: const ['file-1']);
      await withGrant.runtime
          .startTurnWithRetrieval(
              conversationId: conversationId,
              userMessageId: userMessageId,
              approval: RetrievalEgressApproval(const ['file-1']))
          .result;
      expect(withGrant.provider.requests.single.tools.map((tool) => tool.name),
          contains(AgentRetrievalToolCatalog.toolName));
      expect(withGrant.provider.requests.single.systemPrompt,
          contains('retrieve_file_content'));
    });

    test('no retrieval approval does not resolve retrieval scope', () async {
      final harness =
          _Harness(wireRetrieval: true, scripts: <_Script>[_finalAnswer('ok')]);
      harness.retrievalScope.throwable = StateError('scope unavailable');
      final (conversationId, userMessageId) = await harness.seedUser(
        'question',
        scope: ConversationScope.learningSpace('project-a'),
        fileIds: const <String>['file-1'],
      );

      final result = await harness.runtime
          .startTurn(
            conversationId: conversationId,
            userMessageId: userMessageId,
          )
          .result;

      expect(result, isA<AgentTurnSuccess>());
      expect(harness.provider.callCount, 1);
      expect(harness.retrievalScope.calls, 0);
    });

    test('prompt exposes retrieval identity only for the approved snapshot',
        () async {
      final harness =
          _Harness(wireRetrieval: true, scripts: <_Script>[_finalAnswer('ok')]);
      final (conversationId, userMessageId) = await harness.seedUser(
        'question',
        fileIds: const <String>['file-1', 'file-2'],
      );

      final result = await harness.runtime
          .startTurnWithRetrieval(
            conversationId: conversationId,
            userMessageId: userMessageId,
            approval: RetrievalEgressApproval(const <String>['file-1']),
          )
          .result;

      expect(result, isA<AgentTurnSuccess>());
      final prompt = harness.provider.requests.single.systemPrompt;
      expect(prompt, contains('file_id=file-1'));
      expect(prompt, contains('file-2.txt'));
      expect(prompt, isNot(contains('file_id=file-2')));
    });

    test(
        'approved synthetic TXT retrieval completes in one bounded tool round '
        'without falling through to study tools', () async {
      const state = _TestContinuationState('rag-answer');
      const hiddenFact = 'synthetic hidden fact 59271';
      final harness = _Harness(
        wireRetrieval: true,
        scripts: <_Script>[
          _toolRound(
            <AgentProviderFunctionCall>[
              _call(
                'rag-1',
                name: AgentRetrievalToolCatalog.toolName,
                arguments: '{"query":"hidden fact","file_ids":["file-1"]}',
              ),
            ],
            state,
          ),
          _finalAnswer('59271'),
        ],
      );
      final (conversationId, userMessageId) = await harness.seedUser(
        'read the approved attachment',
        fileIds: const <String>['file-1'],
      );
      harness.retrievalIndex.hits = <RetrievalHit>[
        _runtimeHit(hiddenFact),
      ];

      final result = await harness.runtime
          .startTurnWithRetrieval(
            conversationId: conversationId,
            userMessageId: userMessageId,
            approval: RetrievalEgressApproval(const <String>['file-1']),
          )
          .result;

      expect(result, isA<AgentTurnSuccess>());
      expect(harness.provider.callCount, 2);
      expect(harness.provider.requests[1].toolOutputs, hasLength(1));
      expect(harness.provider.requests[1].toolOutputs.single.output,
          contains(hiddenFact));
      expect(harness.dispatcher.calls, isEmpty);
      expect(
        (await harness.messagesOf(conversationId)).last.content,
        '59271',
      );
    });

    test(
        'default F1 and FTS retrieval sends a matching DeepSeek turn one '
        'authorized lexical hit on cold and warm reads', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      await DatabaseHelper.resetRuntimeProfileForTesting();
      final tempDir = await Directory.systemTemp.createTemp('rag_agent_e2e_');
      DatabaseHelper.configureRuntimeProfile(
          DatabaseRuntimeProfile.explicitFile,
          databasePath: tempDir.path);
      addTearDown(() async {
        await DatabaseHelper.resetRuntimeProfileForTesting();
        if (await tempDir.exists()) await tempDir.delete(recursive: true);
      });
      final libraryRepository = LibraryFileRepository();
      final artifactRepository = ParsedArtifactRepository();
      final originalStorage = ManagedFileStorageAdapter(managedRoot: tempDir);
      final lifecycle = ParsedArtifactLifecycleService(
        libraryFileRepository: libraryRepository,
        artifactRepository: artifactRepository,
        artifactStorage: ManagedArtifactStorageAdapter(managedRoot: tempDir),
        generationPort: DeterministicParsedArtifactGenerationAdapter(
          managedFileStorage: originalStorage,
        ),
      );
      final retrieval = RetrievalService(
        scopeResolver: _RuntimeRetrievalScope(),
        artifactSource: ParsedArtifactRetrievalSource(
          lifecycle: lifecycle,
          metadata: artifactRepository,
        ),
        index: SqliteRetrievalIndexRepository(),
        chunker: const DeterministicSourceChunker(),
      );
      const dew = '清晨叶片上的水珠来自水汽凝结。';
      const documents = {'A': '红茶\n\n绿茶', 'B': '白茶\n\n乌龙\n\n清水\n\n岩石\n\n$dew'};
      for (final entry in documents.entries) {
        final name = '${entry.key}.txt';
        final original = File(p.join(tempDir.path, name));
        await original.writeAsBytes(utf8.encode(entry.value));
        final key = originalStorage.allocateStorageKey(entry.key);
        final copy = await originalStorage.copyIntoManagedStorage(
            externalPath: original.path, storageKey: key);
        await original.delete();
        await libraryRepository.save(LibraryFile(
          fileId: entry.key,
          displayName: name,
          mimeType: 'text/plain',
          sizeBytes: copy.sizeBytes,
          sha256: copy.sha256,
          storageKey: key,
          createdAt: DateTime.utc(2026, 8, 14),
        ));
      }

      final rounds = <({bool offered, List<Map<String, dynamic>> outputs})>[];
      var query = '红茶';
      Future<http.Response> answer(http.Request request) async {
        final wire = jsonDecode(request.body) as Map<String, dynamic>;
        expect(request.url.path, '/v1/responses');
        expect(wire['model'], 'deepseek-v4-flash');
        final tools = (wire['tools'] as List? ?? []).whereType<Map>().where(
            (tool) => tool['name'] == AgentRetrievalToolCatalog.toolName);
        if (tools.isNotEmpty) {
          expect((tools.single['parameters']['properties'] as Map).keys.toSet(),
              {'query', 'file_ids', 'limit'});
        }
        final outputs = [
          for (final item in (wire['input'] as List).whereType<Map>())
            if (item['type'] == 'function_call_output')
              jsonDecode(item['output'] as String) as Map<String, dynamic>
        ];
        rounds.add((offered: tools.isNotEmpty, outputs: outputs));
        // Request the tool even if the model was never offered it.
        final event = outputs.isEmpty
            ? _toolEvent(
                'rag-1',
                AgentRetrievalToolCatalog.toolName,
                jsonEncode(
                    {'query': query, 'file_ids': documents.keys.toList()}))
            : _sseEvent('response.output_text.delta', {'delta': 'OK'});
        return http.Response.bytes(
            utf8.encode(event +
                _sseEvent('response.completed', {
                  'response': {'id': 'synthetic-response'}
                })),
            200);
      }

      final store = SqliteAgentConfigStore();
      final harness = _Harness(
        conversationOverride: SqliteConversationRepository(),
        configOverride: store,
        admitFileHistory: store.admitFileHistory,
        agentSurface: const ModuleComposer()
            .compose([retrievalModule(retrieval)]).agentSurface,
        primaryProviderFactory: (config) => DeepSeekResponsesProvider(
            profile: config.profile, clientFactory: () => MockClient(answer)),
      );
      await store.writeAgentConfig(harness.configStore.encoded!);

      for (final (granted, effect) in [
        (false, CapabilityEffect.none),
        (true, CapabilityEffect.derivedCache),
        (true, CapabilityEffect.none),
        (false, CapabilityEffect.none),
      ]) {
        rounds.clear();
        final (cid, mid) = await harness.seedUser('read the attachments',
            fileIds: documents.keys.toList());
        final session = granted
            ? harness.runtime.startTurnWithRetrieval(
                conversationId: cid,
                userMessageId: mid,
                approval: RetrievalEgressApproval(documents.keys))
            : harness.runtime
                .startTurn(conversationId: cid, userMessageId: mid);
        final result = await session.result;
        expect(result, isA<AgentTurnSuccess>());
        expect((result as AgentTurnSuccess).assistantMessage.content, 'OK');
        expect(rounds.map((r) => r.offered), [granted, granted]);
        expect(rounds.first.outputs, isEmpty);
        final output = rounds.last.outputs.single;
        final group = session.transcript!.toolGroups.single;
        expect(group.receipt.knownEffect, effect);
        if (!granted) {
          expect(group.receipt.failure, CapabilityFailure.accessDenied);
          expect(group.egress, isNull);
          expect(output, {
            'ok': false,
            'error': {
              'code': 'access_denied',
              'message': 'File content is unavailable.',
              'retryable': false,
            }
          });
          continue;
        }
        expect(group.egress!.providerProfileId, 'profile-a');
        final hit = (output['result']['hits'] as List).single as Map;
        expect(output, {
          'ok': true,
          'result': {
            'issues': [],
            'hits': [
              {
                'file_id': 'A',
                'artifact_id': isA<String>(),
                'revision': 1,
                'source_id': hit['artifact_id'],
                'chunk_id': isA<String>(),
                'content': '红茶',
                'content_kind': 'paragraph',
                'score': hit['lexical_score'],
                'lexical_score': isA<double>(),
                'embedding_score': null,
                'locator': isA<String>(),
                'part_ordinal': 0,
                'window_ordinal': 0,
                'nearest_heading': null,
                'display_label': 'A.txt',
                'source_ref': {
                  'source_id': hit['artifact_id'],
                  'display_label': 'A.txt',
                  'start': null,
                  'end': null,
                },
              }
            ],
          }
        });
      }
      // Exercise the Runtime grant and release over the same SQLite connection
      // as the two searches, with a fixture profile and in-process transport.
      query = '为什么清晨的叶片上会有水珠？';
      final strict = await retrieval.retrieve(
          scope: RetrievalFilesScope(documents.keys), query: query);
      expect(strict.rankedHits, isEmpty);
      rounds.clear();
      final (cid, mid) = await harness.seedUser('read the attachments',
          fileIds: documents.keys.toList());
      final session = harness.runtime.startTurnWithRetrieval(
          conversationId: cid,
          userMessageId: mid,
          approval: RetrievalEgressApproval(documents.keys));
      expect(await session.result.timeout(const Duration(seconds: 8)),
          isA<AgentTurnSuccess>());
      expect(rounds, hasLength(2));
      final hits = rounds.last.outputs.single['result']['hits'] as List;
      expect(hits.first['content'], dew);
      expect(session.transcript!.toolGroups.single.receipt.knownEffect,
          CapabilityEffect.none);
      expect(harness.dispatcher.calls, isEmpty);
      for (final id in documents.keys) {
        expect((await artifactRepository.findCurrentByFileId(id))!.revision, 1);
        expect(await artifactRepository.readRevisionHead(id), 1);
      }
    });

    test('a later user message invalidates retrieval before serialization',
        () async {
      const state = _TestContinuationState('rag');
      final harness = _Harness(wireRetrieval: true, scripts: <_Script>[
        _toolRound(<AgentProviderFunctionCall>[
          _call('rag-1',
              name: AgentRetrievalToolCatalog.toolName,
              arguments: '{"query":"function","file_ids":["file-1"]}')
        ], state),
        _finalAnswer('done')
      ]);
      final (conversationId, userMessageId) =
          await harness.seedUser('question', fileIds: const ['file-1']);
      harness.retrievalIndex.onSearch =
          () => harness.appendUser(conversationId, 'new message');
      await harness.runtime
          .startTurnWithRetrieval(
              conversationId: conversationId,
              userMessageId: userMessageId,
              approval: RetrievalEgressApproval(const ['file-1']))
          .result;
      final output = harness.provider.requests[1].toolOutputs.single.output;
      expect(jsonDecode(output)['error']['code'], 'access_denied');
    });

    test('revalidates retrieval output immediately before provider send',
        () async {
      const state = _TestContinuationState('rag-multi');
      final harness = _Harness(wireRetrieval: true, scripts: <_Script>[
        _toolRound(<AgentProviderFunctionCall>[
          _call(
            'rag-1',
            name: AgentRetrievalToolCatalog.toolName,
            arguments: '{"query":"function","file_ids":["file-1"]}',
          ),
          _call('slow-1'),
        ], state),
        _finalAnswer('done'),
      ]);
      final (conversationId, userMessageId) =
          await harness.seedUser('question', fileIds: const ['file-1']);
      harness.retrievalIndex.hits = <RetrievalHit>[
        _runtimeHit('retrieval body that must not leave the turn'),
      ];
      harness.dispatcher.onDispatch = (toolName) async {
        if (toolName == 'list_question_banks') {
          await harness.appendUser(conversationId, 'new message');
        }
      };

      await harness.runtime
          .startTurnWithRetrieval(
            conversationId: conversationId,
            userMessageId: userMessageId,
            approval: RetrievalEgressApproval(const ['file-1']),
          )
          .result;

      final continuation = harness.provider.requests[1];
      final retrievalOutput = continuation.toolOutputs
          .singleWhere((output) => output.callId == 'rag-1')
          .output;
      expect(jsonDecode(retrievalOutput)['error']['code'], 'access_denied');
      expect(
        continuation.toolOutputs.map((output) => output.output).join(),
        isNot(contains('retrieval body that must not leave the turn')),
      );
    });

    test(
      'pre-send retrieval revalidation obeys the turn deadline and releases '
      'the conversation lock',
      () async {
        const state = _TestContinuationState('rag-stalled-revalidation');
        const retrievalBody = 'retrieval body that must never be sent';
        final harness = _Harness(
          wireRetrieval: true,
          limits: const AgentRuntimeLimits(
            turnTimeout: Duration(milliseconds: 250),
          ),
          scripts: <_Script>[
            _toolRound(<AgentProviderFunctionCall>[
              _call(
                'rag-1',
                name: AgentRetrievalToolCatalog.toolName,
                arguments: '{"query":"function","file_ids":["file-1"]}',
              ),
            ], state),
            _finalAnswer('retry completed'),
          ],
        );
        final (conversationId, userMessageId) = await harness.seedUser(
          'question',
          scope: ConversationScope.learningSpace('project-a'),
          fileIds: const ['file-1'],
        );
        harness.retrievalIndex.hits = <RetrievalHit>[
          _runtimeHit(retrievalBody),
        ];
        harness.retrievalScope.stallOnCall = 5;

        final first = await harness.runtime
            .startTurnWithRetrieval(
              conversationId: conversationId,
              userMessageId: userMessageId,
              approval: RetrievalEgressApproval(const ['file-1']),
            )
            .result
            .timeout(const Duration(seconds: 2));

        expect(_failureOf(first), AgentTurnFailure.timeout);
        expect(harness.provider.requests, hasLength(1));
        expect(
          harness.provider.requests
              .expand((request) => request.toolOutputs)
              .map((output) => output.output)
              .join(),
          isNot(contains(retrievalBody)),
        );

        await Future<void>.delayed(Duration.zero);
        final retry = await harness.runtime
            .startTurn(
              conversationId: conversationId,
              userMessageId: userMessageId,
            )
            .result;
        expect(retry, isA<AgentTurnSuccess>());
        expect(harness.provider.requests, hasLength(2));
        expect(
          harness.provider.requests
              .expand((request) => request.toolOutputs)
              .map((output) => output.output)
              .join(),
          isNot(contains(retrievalBody)),
        );
      },
    );

    test(
      'executes one tool round and continues with cumulative continuation',
      () async {
        const state = _TestContinuationState('s1');
        final harness = _Harness(
          scripts: <_Script>[
            _toolRound(<AgentProviderFunctionCall>[_call('call-1')], state),
            _finalAnswer('answer'),
          ],
        );
        final (conversationId, userMessageId) = await harness.seedUser(
          'question',
        );

        final result = await harness.runtime
            .startTurn(
              conversationId: conversationId,
              userMessageId: userMessageId,
            )
            .result;

        expect(result, isA<AgentTurnSuccess>());
        expect((result as AgentTurnSuccess).assistantMessage.content, 'answer');
        expect(harness.provider.callCount, 2);
        expect(harness.dispatcher.calls, <(String, String)>[
          ('list_question_banks', '{}'),
        ]);
        final continuationRequest = harness.provider.requests[1];
        expect(continuationRequest.continuationState, same(state));
        expect(continuationRequest.toolOutputs, hasLength(1));
        expect(continuationRequest.toolOutputs.single.callId, 'call-1');
        expect(
          continuationRequest.toolOutputs.single.output,
          harness.dispatcher.output,
        );
        // Persisted history is unchanged by tool activity: no tool trace.
        expect(
          continuationRequest.messages.map((message) => message.content),
          <String>['question'],
        );
      },
    );

    test('dispatches multiple calls in one round preserving order', () async {
      const state = _TestContinuationState('s1');
      final harness = _Harness(
        scripts: <_Script>[
          _toolRound(<AgentProviderFunctionCall>[
            _call('call-1', name: 'get_study_overview'),
            _call('call-2', name: 'search_questions'),
          ], state),
          _finalAnswer('done'),
        ],
      );
      final (conversationId, userMessageId) = await harness.seedUser(
        'question',
      );

      final result = await harness.runtime
          .startTurn(
            conversationId: conversationId,
            userMessageId: userMessageId,
          )
          .result;

      expect(result, isA<AgentTurnSuccess>());
      expect(harness.dispatcher.calls.map((call) => call.$1), <String>[
        'get_study_overview',
        'search_questions',
      ]);
      expect(
        harness.provider.requests[1].toolOutputs.map((output) => output.callId),
        <String>['call-1', 'call-2'],
      );
    });

    test(
      'supports multiple tool rounds with cumulative continuation',
      () async {
        const s1 = _TestContinuationState('s1');
        const s2 = _TestContinuationState('s2');
        final harness = _Harness(
          scripts: <_Script>[
            _toolRound(<AgentProviderFunctionCall>[_call('call-1')], s1),
            _toolRound(<AgentProviderFunctionCall>[_call('call-2')], s2),
            _finalAnswer('done'),
          ],
        );
        final (conversationId, userMessageId) = await harness.seedUser(
          'question',
        );

        final result = await harness.runtime
            .startTurn(
              conversationId: conversationId,
              userMessageId: userMessageId,
            )
            .result;

        expect(result, isA<AgentTurnSuccess>());
        expect((result as AgentTurnSuccess).assistantMessage.content, 'done');
        expect(harness.provider.callCount, 3);
        expect(harness.provider.requests[1].continuationState, same(s1));
        expect(harness.provider.requests[2].continuationState, same(s2));
        expect(
          harness.provider.requests[2].toolOutputs.single.callId,
          'call-2',
        );
      },
    );

    test(
        'gracefully bounds tool rounds at exact cap (4) and completes in 5 provider rounds',
        () async {
      const state = _TestContinuationState('s');
      final harness = _Harness(
        scripts: <_Script>[
          _toolRound(<AgentProviderFunctionCall>[_call('call-1')], state),
          _toolRound(<AgentProviderFunctionCall>[_call('call-2')], state),
          _toolRound(<AgentProviderFunctionCall>[_call('call-3')], state),
          _toolRound(<AgentProviderFunctionCall>[_call('call-4')], state),
          _finalAnswer('Bounded answer after 4 tool rounds'),
        ],
      );
      final (conversationId, userMessageId) = await harness.seedUser(
        'question',
      );

      final result = await harness.runtime
          .startTurn(
            conversationId: conversationId,
            userMessageId: userMessageId,
          )
          .result;

      expect(result, isA<AgentTurnSuccess>());
      expect(harness.dispatcher.calls, hasLength(4));
      expect(harness.provider.callCount, 5);
      expect(await harness.messagesOf(conversationId), hasLength(2));
    });

    group('Tool budget graceful degradation', () {
      test(
          'Case A: exact local-call boundary (8) closes tool phase immediately with real outputs',
          () async {
        final round1Calls = List<AgentProviderFunctionCall>.generate(
          3,
          (index) => _call('call-r1-$index'),
        );
        final round2Calls = List<AgentProviderFunctionCall>.generate(
          5,
          (index) => _call('call-r2-$index'),
        );
        final harness = _Harness(
          webEnabled: true,
          capabilities: const AgentProviderCapabilities(
            functionTools: true,
            nativeWebSearch: true,
          ),
          scripts: <_Script>[
            _toolRound(round1Calls, const _TestContinuationState('s1')),
            _toolRound(round2Calls, const _TestContinuationState('s2')),
            _finalAnswer('All 8 calls processed successfully and bounded'),
          ],
        );
        final (conversationId, userMessageId) = await harness.seedUser(
          'question',
        );

        final result = await harness.runtime
            .startTurn(
              conversationId: conversationId,
              userMessageId: userMessageId,
            )
            .result;

        expect(result, isA<AgentTurnSuccess>());
        expect(harness.dispatcher.calls, hasLength(8));
        expect(harness.provider.callCount, 3);
        // Request 0: initial with tools & native web
        expect(harness.provider.requests[0].tools, isNotEmpty);
        expect(harness.provider.requests[0].enableNativeWebSearch, isTrue);
        // Request 1: after round 1 with tools & native web
        expect(harness.provider.requests[1].tools, isNotEmpty);
        expect(harness.provider.requests[1].enableNativeWebSearch, isTrue);
        expect(harness.provider.requests[1].toolOutputs, hasLength(3));
        // Request 2: after reaching 8 calls, closed immediately (tools empty, native web false)
        expect(harness.provider.requests[2].tools, isEmpty);
        expect(harness.provider.requests[2].enableNativeWebSearch, isFalse);
        expect(harness.provider.requests[2].toolOutputs, hasLength(5));
        // Real outputs preserved, never synthetic tool_budget_insufficient
        for (final out in harness.provider.requests[2].toolOutputs) {
          expect(out.output, isNot(contains('tool_budget_insufficient')));
        }
      });

      test('Case B: oversized batch gracefully degrades without turn failure',
          () async {
        final round1Calls = List<AgentProviderFunctionCall>.generate(
          3,
          (index) => _call('call-r1-$index'),
        );
        final round2Calls = List<AgentProviderFunctionCall>.generate(
          6,
          (index) => _call('call-r2-$index'),
        );
        final harness = _Harness(
          scripts: <_Script>[
            _toolRound(round1Calls, const _TestContinuationState('s1')),
            _toolRound(round2Calls, const _TestContinuationState('s2')),
            _finalAnswer('Bounded analysis based on available data'),
          ],
        );
        final (conversationId, userMessageId) = await harness.seedUser(
          'question',
        );

        final session = harness.runtime.startTurn(
          conversationId: conversationId,
          userMessageId: userMessageId,
        );
        final toolCallEvents = <AgentTurnToolCall>[];
        session.events.listen((event) {
          if (event is AgentTurnToolCall) toolCallEvents.add(event);
        });
        final result = await session.result;

        expect(result, isA<AgentTurnSuccess>());
        final success = result as AgentTurnSuccess;
        expect(
          success.assistantMessage.content,
          'Bounded analysis based on available data',
        );
        // Only the 3 calls from round 1 were dispatched
        expect(harness.dispatcher.calls, hasLength(3));
        expect(toolCallEvents, hasLength(3));
        // Round 3 received 6 structured budget outputs
        final round3Request = harness.provider.requests[2];
        expect(round3Request.toolOutputs, hasLength(6));
        for (var i = 0; i < 6; i++) {
          final out = round3Request.toolOutputs[i];
          expect(out.callId, 'call-r2-$i');
          final decoded = jsonDecode(out.output) as Map<String, dynamic>;
          expect(decoded['ok'], isFalse);
          final error = decoded['error'] as Map<String, dynamic>;
          expect(error['code'], 'tool_budget_insufficient');
          expect(
            error['message'],
            contains('exceeds the remaining tool budget'),
          );
          expect(error['retryable'], isFalse);
        }
      });

      test('Case C: zero dispatch and zero mutation for overflow batch',
          () async {
        final round1Calls = List<AgentProviderFunctionCall>.generate(
          3,
          (index) => _call('call-r1-$index'),
        );
        final round2Calls = <AgentProviderFunctionCall>[
          _call('call-read-1'),
          _call(
            'call-prop',
            name: AgentWriteProposalToolCatalog.toolName,
            arguments: '{"target_question_id":"q1","proposed_answer":"A"}',
          ),
          _call(
            'call-plan',
            name: AgentStudyPlanToolCatalog.toolName,
            arguments: '{"title":"Math Plan","daily_target":20}',
          ),
          _call('call-read-2'),
          _call('call-read-3'),
          _call('call-read-4'),
        ];
        final harness = _Harness(
          wireProposal: true,
          wireStudyPlan: true,
          scripts: <_Script>[
            _toolRound(round1Calls, const _TestContinuationState('s1')),
            _toolRound(round2Calls, const _TestContinuationState('s2')),
            _finalAnswer('Done without partial mutations'),
          ],
        );
        final (conversationId, userMessageId) = await harness.seedUser(
          'question',
        );

        final session = harness.runtime.startTurn(
          conversationId: conversationId,
          userMessageId: userMessageId,
        );
        final events = <AgentTurnEvent>[];
        session.events.listen(events.add);
        final result = await session.result;

        expect(result, isA<AgentTurnSuccess>());
        expect(harness.dispatcher.calls, hasLength(3));
        expect(harness.proposalPersistence.admissionRequests, isEmpty);
        expect(events.whereType<AgentTurnProposalStaged>(), isEmpty);
        expect(events.whereType<AgentTurnStudyPlanDraftStaged>(), isEmpty);
      });

      test('Case D: hard max dispatched calls is never exceeded', () async {
        final round1Calls = List<AgentProviderFunctionCall>.generate(
          5,
          (index) => _call('call-r1-$index'),
        );
        final round2Calls = List<AgentProviderFunctionCall>.generate(
          4,
          (index) => _call('call-r2-$index'),
        );
        final harness = _Harness(
          scripts: <_Script>[
            _toolRound(round1Calls, const _TestContinuationState('s1')),
            _toolRound(round2Calls, const _TestContinuationState('s2')),
            _finalAnswer('Finished safely under maxLocalCalls cap'),
          ],
        );
        final (conversationId, userMessageId) = await harness.seedUser(
          'question',
        );

        final result = await harness.runtime
            .startTurn(
              conversationId: conversationId,
              userMessageId: userMessageId,
            )
            .result;

        expect(result, isA<AgentTurnSuccess>());
        expect(harness.dispatcher.calls.length, lessThanOrEqualTo(8));
        expect(harness.dispatcher.calls, hasLength(5));
      });

      test('Case E: tool phase closes and exposes no tools after overflow',
          () async {
        final round1Calls = List<AgentProviderFunctionCall>.generate(
          3,
          (index) => _call('call-r1-$index'),
        );
        final round2Calls = List<AgentProviderFunctionCall>.generate(
          6,
          (index) => _call('call-r2-$index'),
        );
        final harness = _Harness(
          scripts: <_Script>[
            _toolRound(round1Calls, const _TestContinuationState('s1')),
            _toolRound(round2Calls, const _TestContinuationState('s2')),
            _finalAnswer('Turn finished with closed tool phase'),
          ],
        );
        final (conversationId, userMessageId) = await harness.seedUser(
          'question',
        );

        final result = await harness.runtime
            .startTurn(
              conversationId: conversationId,
              userMessageId: userMessageId,
            )
            .result;

        expect(result, isA<AgentTurnSuccess>());
        // In Round 1, tools were exposed
        expect(harness.provider.requests[0].tools, isNotEmpty);
        // In Round 2, tools were exposed
        expect(harness.provider.requests[1].tools, isNotEmpty);
        // In Round 3 (after overflow), tools are empty
        expect(harness.provider.requests[2].tools, isEmpty);
      });

      test('Case F: provider returning tool call after closure fails safely',
          () async {
        final round1Calls = List<AgentProviderFunctionCall>.generate(
          9,
          (index) => _call('call-r1-$index'),
        );
        final harness = _Harness(
          scripts: <_Script>[
            _toolRound(round1Calls, const _TestContinuationState('s1')),
            _toolRound(
                <AgentProviderFunctionCall>[_call('illegal-after-close')],
                const _TestContinuationState('s2')),
          ],
        );
        final (conversationId, userMessageId) = await harness.seedUser(
          'question',
        );

        final result = await harness.runtime
            .startTurn(
              conversationId: conversationId,
              userMessageId: userMessageId,
            )
            .result;

        expect(_failureOf(result), AgentTurnFailure.providerMalformed);
        expect(harness.dispatcher.calls, isEmpty);
      });

      test(
          'Case G: exact tool-round boundary (4) closes tool phase immediately with real outputs',
          () async {
        const state = _TestContinuationState('s');
        final harness = _Harness(
          webEnabled: true,
          capabilities: const AgentProviderCapabilities(
            functionTools: true,
            nativeWebSearch: true,
          ),
          scripts: <_Script>[
            _toolRound(<AgentProviderFunctionCall>[_call('call-1')], state),
            _toolRound(<AgentProviderFunctionCall>[_call('call-2')], state),
            _toolRound(<AgentProviderFunctionCall>[_call('call-3')], state),
            _toolRound(<AgentProviderFunctionCall>[_call('call-4')], state),
            _finalAnswer('Bounded answer after 4 tool rounds'),
          ],
        );
        final (conversationId, userMessageId) = await harness.seedUser(
          'question',
        );

        final result = await harness.runtime
            .startTurn(
              conversationId: conversationId,
              userMessageId: userMessageId,
            )
            .result;

        expect(result, isA<AgentTurnSuccess>());
        expect(harness.dispatcher.calls, hasLength(4));
        expect(harness.provider.callCount, 5);
        for (var i = 0; i < 4; i++) {
          expect(harness.provider.requests[i].tools, isNotEmpty);
          expect(harness.provider.requests[i].enableNativeWebSearch, isTrue);
        }
        // Round 5 (final prose) received empty tools, web disabled, and real Round-4 output
        expect(harness.provider.requests[4].tools, isEmpty);
        expect(harness.provider.requests[4].enableNativeWebSearch, isFalse);
        expect(harness.provider.requests[4].toolOutputs, hasLength(1));
        expect(
          harness.provider.requests[4].toolOutputs.single.output,
          isNot(contains('tool_budget_insufficient')),
        );
      });

      test('Case H: tool phase closure disables native web search', () async {
        final calls = List<AgentProviderFunctionCall>.generate(
          9,
          (index) => _call('call-r1-$index'),
        );
        final harness = _Harness(
          webEnabled: true,
          capabilities: const AgentProviderCapabilities(
            functionTools: true,
            nativeWebSearch: true,
          ),
          scripts: <_Script>[
            _toolRound(calls, const _TestContinuationState('s1')),
            _finalAnswer('Answer after web disabled'),
          ],
        );
        final (conversationId, userMessageId) = await harness.seedUser(
          'question',
        );

        final result = await harness.runtime
            .startTurn(
              conversationId: conversationId,
              userMessageId: userMessageId,
            )
            .result;

        expect(result, isA<AgentTurnSuccess>());
        expect(harness.provider.requests[0].enableNativeWebSearch, isTrue);
        expect(harness.provider.requests[1].enableNativeWebSearch, isFalse);
        expect(harness.provider.requests[1].tools, isEmpty);
      });

      test(
          'Case I: diagnostics logs distinguish local_call_limit_exceeded vs tool_round_limit_exceeded',
          () async {
        final sink = _MemoryLogSink();
        AppLogger.setSink(sink);

        // Sub-case 1: local_call_limit_exceeded
        final localCalls = List<AgentProviderFunctionCall>.generate(
          9,
          (index) => _call('call-local-$index'),
        );
        final harnessLocal = _Harness(
          scripts: <_Script>[
            _toolRound(localCalls, const _TestContinuationState('s1')),
            _finalAnswer('Local call bounded answer'),
          ],
        );
        final (convId1, msgId1) = await harnessLocal.seedUser('q1');
        await harnessLocal.runtime
            .startTurn(conversationId: convId1, userMessageId: msgId1)
            .result;
        await AppLogger.flush();

        final localClosedEvent = sink.records.firstWhere(
          (r) =>
              r.data['stage'] == 'tool_phase_closed' &&
              r.data['reason'] == 'local_call_limit_exceeded',
        );
        expect(localClosedEvent.data['reason'], 'local_call_limit_exceeded');

        // Sub-case 2: tool_round_limit_exceeded
        const state = _TestContinuationState('s');
        final harnessRound = _Harness(
          scripts: <_Script>[
            _toolRound(<AgentProviderFunctionCall>[_call('call-r1')], state),
            _toolRound(<AgentProviderFunctionCall>[_call('call-r2')], state),
            _toolRound(<AgentProviderFunctionCall>[_call('call-r3')], state),
            _toolRound(<AgentProviderFunctionCall>[_call('call-r4')], state),
            _finalAnswer('Tool round bounded answer'),
          ],
        );
        final (convId2, msgId2) = await harnessRound.seedUser('q2');
        await harnessRound.runtime
            .startTurn(conversationId: convId2, userMessageId: msgId2)
            .result;
        await AppLogger.flush();

        final roundClosedEvent = sink.records.firstWhere(
          (r) =>
              r.data['stage'] == 'tool_phase_closed' &&
              r.data['reason'] == 'tool_round_limit_exceeded',
        );
        expect(roundClosedEvent.data['reason'], 'tool_round_limit_exceeded');
        expect(roundClosedEvent.data['toolRoundsUsed'], 4);
      });
    });

    test('fails safely on duplicate tool call ids', () async {
      final harness = _Harness(
        scripts: <_Script>[
          _toolRound(<AgentProviderFunctionCall>[
            _call('call-1'),
            _call('call-1'),
          ], const _TestContinuationState('s')),
        ],
      );
      final (conversationId, userMessageId) = await harness.seedUser(
        'question',
      );

      final result = await harness.runtime
          .startTurn(
            conversationId: conversationId,
            userMessageId: userMessageId,
          )
          .result;

      expect(_failureOf(result), AgentTurnFailure.providerMalformed);
      expect(harness.dispatcher.calls, isEmpty);
    });

    test('returns tool failures as safe structured provider inputs', () async {
      const state = _TestContinuationState('s');
      final harness = _Harness(
        scripts: <_Script>[
          _toolRound(<AgentProviderFunctionCall>[_call('call-1')], state),
          _finalAnswer('answer'),
        ],
      );
      harness.dispatcher.output =
          '{"ok":false,"error":{"code":"temporarily_unavailable",'
          '"message":"unavailable","retryable":true}}';
      final (conversationId, userMessageId) = await harness.seedUser(
        'question',
      );

      final result = await harness.runtime
          .startTurn(
            conversationId: conversationId,
            userMessageId: userMessageId,
          )
          .result;

      expect(result, isA<AgentTurnSuccess>());
      expect(
        harness.provider.requests[1].toolOutputs.single.output,
        contains('temporarily_unavailable'),
      );
    });

    test('dispatcher crashes become safe outputs without leakage', () async {
      const state = _TestContinuationState('s');
      final harness = _Harness(
        scripts: <_Script>[
          _toolRound(<AgentProviderFunctionCall>[_call('call-1')], state),
          _finalAnswer('answer'),
        ],
      );
      harness.dispatcher.throwable = StateError('private-marker');
      final (conversationId, userMessageId) = await harness.seedUser(
        'question',
      );

      final result = await harness.runtime
          .startTurn(
            conversationId: conversationId,
            userMessageId: userMessageId,
          )
          .result;

      expect(result, isA<AgentTurnSuccess>());
      final output = harness.provider.requests[1].toolOutputs.single.output;
      expect(output, contains('internal_error'));
      expect(output, isNot(contains('private-marker')));
    });
  });

  group('W0 proposal integration', () {
    test(
        'keeps prompt and tool surface in agreement whether or not the '
        'proposal dispatcher is wired', () async {
      final unwired = _Harness(scripts: <_Script>[_finalAnswer('ok')]);
      final (unwiredConversationId, unwiredMessageId) = await unwired.seedUser(
        'question',
      );
      final unwiredResult = await unwired.runtime
          .startTurn(
            conversationId: unwiredConversationId,
            userMessageId: unwiredMessageId,
          )
          .result;
      expect(unwiredResult, isA<AgentTurnSuccess>());
      expect(
        unwired.provider.requests.single.tools.map((tool) => tool.name),
        AgentStudyToolCatalog.toolNames,
      );
      final unwiredPrompt = unwired.provider.requests.single.systemPrompt;
      expect(unwiredPrompt, isNot(contains('You are READ_ONLY.')));
      expect(unwiredPrompt, isNot(contains('no autonomous mutation')));
      expect(
        unwiredPrompt,
        isNot(contains('Never claim that writes occurred.')),
      );
      expect(
        unwiredPrompt,
        contains('READ: You may autonomously use only the exposed read'),
      );
      expect(unwiredPrompt, isNot(contains('propose_missing_answer')));

      final wired = _Harness(
        wireProposal: true,
        scripts: <_Script>[_finalAnswer('ok')],
      );
      final (wiredConversationId, wiredMessageId) = await wired.seedUser(
        'question',
      );
      final wiredResult = await wired.runtime
          .startTurn(
            conversationId: wiredConversationId,
            userMessageId: wiredMessageId,
          )
          .result;
      expect(wiredResult, isA<AgentTurnSuccess>());
      expect(
        wired.provider.requests.single.tools.map((tool) => tool.name),
        <String>[
          ...AgentStudyToolCatalog.toolNames,
          AgentWriteProposalToolCatalog.toolName,
        ],
      );
      final wiredPrompt = wired.provider.requests.single.systemPrompt;
      expect(
        wiredPrompt,
        contains(
          'You may request a DRAFT/STAGE proposal for a missing typed '
          'answer with propose_missing_answer.',
        ),
      );
      expect(
        wiredPrompt,
        contains(
          'You cannot approve, commit, replace, clear, or delete answers.',
        ),
      );
      expect(
        wiredPrompt,
        contains('Natural-language agreement is not approval.'),
      );
      expect(
        wiredPrompt,
        contains(
          'Never claim that a proposal was committed or formally written.',
        ),
      );
      expect(wiredPrompt, isNot(contains('no autonomous mutation')));
      expect(wiredPrompt, isNot(contains('Never claim that writes occurred.')));
    });

    test(
        'routes proposal calls with runtime-injected source context and emits '
        'a typed staged event', () async {
      const state = _TestContinuationState('s');
      final harness = _Harness(
        wireProposal: true,
        scripts: <_Script>[
          _toolRound(<AgentProviderFunctionCall>[_proposalCall('p-1')], state),
          _finalAnswer('answer'),
        ],
      );
      final (conversationId, userMessageId) = await harness.seedUser(
        'question',
      );
      final session = harness.runtime.startTurn(
        conversationId: conversationId,
        userMessageId: userMessageId,
      );
      final events = <AgentTurnEvent>[];
      session.events.listen(events.add);

      final result = await session.result;

      expect(result, isA<AgentTurnSuccess>());
      expect(harness.proposalPersistence.admissionRequests, isNotEmpty);
      final admission = harness.proposalPersistence.admissionRequests.first;
      expect(admission.sourceConversationId, conversationId);
      expect(admission.sourceMessageId, userMessageId);
      expect(admission.scope, ConversationScope.global());
      expect(harness.proposalPersistence.commitCalls, isEmpty);
      expect(harness.dispatcher.calls, isEmpty);
      final staged = events.whereType<AgentTurnProposalStaged>();
      expect(staged, hasLength(1));
      expect(staged.single.outcome, 'pending');
      expect(staged.single.proposalId, isNotEmpty);
      expect(staged.single.preview, contains('bank_name'));
      expect(
        harness.provider.requests[1].toolOutputs.single.output,
        contains('proposal_id'),
      );
    });

    test(
      'semantic replay within one turn reuses the same proposal id',
      () async {
        const state = _TestContinuationState('s');
        final harness = _Harness(
          wireProposal: true,
          scripts: <_Script>[
            _toolRound(<AgentProviderFunctionCall>[
              _proposalCall('p-1'),
              _proposalCall('p-2'),
            ], state),
            _finalAnswer('answer'),
          ],
        );
        final (conversationId, userMessageId) = await harness.seedUser(
          'question',
        );

        final result = await harness.runtime
            .startTurn(
              conversationId: conversationId,
              userMessageId: userMessageId,
            )
            .result;

        expect(result, isA<AgentTurnSuccess>());
        final outputs = harness.provider.requests[1].toolOutputs;
        expect(outputs, hasLength(2));
        final firstId = (jsonDecode(outputs[0].output)
            as Map<String, dynamic>)['result']['proposal_id'];
        final secondId = (jsonDecode(outputs[1].output)
            as Map<String, dynamic>)['result']['proposal_id'];
        expect(firstId, isNotEmpty);
        expect(secondId, firstId);
      },
    );

    test('turn failure after staging performs no formal write', () async {
      const state = _TestContinuationState('s');
      final harness = _Harness(
        wireProposal: true,
        scripts: <_Script>[
          _toolRound(<AgentProviderFunctionCall>[_proposalCall('p-1')], state),
          (request, token) async* {
            yield AgentProviderTextDelta('partial');
            throw const AgentProviderException(
              AgentProviderFailure.internalError,
            );
          },
        ],
      );
      final (conversationId, userMessageId) = await harness.seedUser(
        'question',
      );

      final result = await harness.runtime
          .startTurn(
            conversationId: conversationId,
            userMessageId: userMessageId,
          )
          .result;

      expect(_failureOf(result), AgentTurnFailure.internalError);
      expect(harness.proposalPersistence.commitCalls, isEmpty);
      final messages = await harness.messagesOf(conversationId);
      expect(messages, hasLength(1));
    });

    test('cancellation after staging performs no formal write', () async {
      const state = _TestContinuationState('s');
      final deltaYielded = Completer<void>();
      final harness = _Harness(
        wireProposal: true,
        scripts: <_Script>[
          _toolRound(<AgentProviderFunctionCall>[_proposalCall('p-1')], state),
          (request, token) async* {
            yield AgentProviderTextDelta('partial');
            deltaYielded.complete();
            await token.whenCancelled;
            throw const AgentProviderException(AgentProviderFailure.cancelled);
          },
        ],
      );
      final (conversationId, userMessageId) = await harness.seedUser(
        'question',
      );
      final session = harness.runtime.startTurn(
        conversationId: conversationId,
        userMessageId: userMessageId,
      );

      await deltaYielded.future;
      session.cancel();
      final result = await session.result;

      expect(_failureOf(result), AgentTurnFailure.cancelled);
      expect(harness.proposalPersistence.commitCalls, isEmpty);
      final messages = await harness.messagesOf(conversationId);
      expect(messages, hasLength(1));
    });

    test(
      'proposal admission completing after turn timeout leaves no hidden '
      'proposal',
      () async {
        const state = _TestContinuationState('s');
        final harness = _Harness(
          wireProposal: true,
          limits: const AgentRuntimeLimits(
            turnTimeout: Duration(milliseconds: 120),
          ),
          scripts: <_Script>[
            _toolRound(
                <AgentProviderFunctionCall>[_proposalCall('p-1')], state),
          ],
        );
        final admissionGate = Completer<void>();
        harness.proposalPersistence.admissionGate = admissionGate;
        final (conversationId, userMessageId) = await harness.seedUser(
          'question',
        );

        final result = await harness.runtime
            .startTurn(
              conversationId: conversationId,
              userMessageId: userMessageId,
            )
            .result;
        expect(_failureOf(result), AgentTurnFailure.timeout);
        expect(harness.proposalPersistence.admissionRequests, hasLength(1));

        admissionGate.complete();
        await Future<void>.delayed(Duration.zero);
        await Future<void>.delayed(Duration.zero);

        expect(
          () => harness.proposalService!.proposalById('proposal_0'),
          throwsArgumentError,
        );
        expect(harness.proposalPersistence.commitCalls, isEmpty);
      },
    );
  });

  group('web and capabilities', () {
    test('forwards native web lifecycle events', () async {
      final harness = _Harness(
        webEnabled: true,
        scripts: <_Script>[
          (request, token) async* {
            yield const AgentProviderWebSearchEvent(
              AgentProviderWebSearchPhase.searching,
            );
            yield const AgentProviderWebSearchEvent(
              AgentProviderWebSearchPhase.completed,
            );
            yield AgentProviderTextDelta('found');
            yield AgentProviderCompleted('response-final');
          },
        ],
      );
      final (conversationId, userMessageId) = await harness.seedUser(
        'question',
      );
      final session = harness.runtime.startTurn(
        conversationId: conversationId,
        userMessageId: userMessageId,
      );
      final events = <AgentTurnEvent>[];
      session.events.listen(events.add);

      final result = await session.result;

      expect(result, isA<AgentTurnSuccess>());
      expect(harness.provider.requests.single.enableNativeWebSearch, isTrue);
      expect(
        events.whereType<AgentTurnWebSearchEvent>().map((event) => event.phase),
        <AgentProviderWebSearchPhase>[
          AgentProviderWebSearchPhase.searching,
          AgentProviderWebSearchPhase.completed,
        ],
      );
    });

    test(
      'fails typed when web is enabled but the provider lacks native Web',
      () async {
        final harness = _Harness(
          webEnabled: true,
          capabilities: const AgentProviderCapabilities(
            functionTools: true,
            nativeWebSearch: false,
          ),
        );
        final (conversationId, userMessageId) = await harness.seedUser(
          'question',
        );

        final result = await harness.runtime
            .startTurn(
              conversationId: conversationId,
              userMessageId: userMessageId,
            )
            .result;

        expect(_failureOf(result), AgentTurnFailure.unsupportedCapability);
        expect(harness.provider.callCount, 0);
      },
    );

    test('fails typed when the provider lacks function tools', () async {
      final harness = _Harness(
        capabilities: const AgentProviderCapabilities(
          functionTools: false,
          nativeWebSearch: true,
        ),
      );
      final (conversationId, userMessageId) = await harness.seedUser(
        'question',
      );

      final result = await harness.runtime
          .startTurn(
            conversationId: conversationId,
            userMessageId: userMessageId,
          )
          .result;

      expect(_failureOf(result), AgentTurnFailure.unsupportedCapability);
      expect(harness.provider.callCount, 0);
    });

    test(
      'forwards AgentConfig tuning independently from parsing config',
      () async {
        final harness = _Harness(
          webEnabled: true,
          temperature: 0.7,
          reasoningEffort: AgentReasoningEffort.max,
          scripts: <_Script>[_finalAnswer('ok')],
        );
        final (conversationId, userMessageId) = await harness.seedUser(
          'question',
        );

        final result = await harness.runtime
            .startTurn(
              conversationId: conversationId,
              userMessageId: userMessageId,
            )
            .result;

        expect(result, isA<AgentTurnSuccess>());
        final request = harness.provider.requests.single;
        expect(request.enableNativeWebSearch, isTrue);
        expect(request.temperature, 0.7);
        expect(request.reasoningEffort, AgentReasoningEffort.max);
      },
    );
  });

  group('config failures', () {
    test('maps missing agent config to a typed failure', () async {
      final harness = _Harness(scripts: <_Script>[_finalAnswer('x')]);
      harness.configStore.encoded = null;
      final (conversationId, userMessageId) = await harness.seedUser(
        'question',
      );

      final result = await harness.runtime
          .startTurn(
            conversationId: conversationId,
            userMessageId: userMessageId,
          )
          .result;

      expect(_failureOf(result), AgentTurnFailure.agentUnconfigured);
      expect(harness.provider.callCount, 0);
    });

    test('maps missing provider profile to a typed failure', () async {
      final harness = _Harness(scripts: <_Script>[_finalAnswer('x')]);
      harness.profileResolver.profile = null;
      final (conversationId, userMessageId) = await harness.seedUser(
        'question',
      );

      final result = await harness.runtime
          .startTurn(
            conversationId: conversationId,
            userMessageId: userMessageId,
          )
          .result;

      expect(_failureOf(result), AgentTurnFailure.profileUnavailable);
      expect(harness.provider.callCount, 0);
    });
  });

  group('history', () {
    test(
      'sends bounded chronological history and preserves the target',
      () async {
        final harness = _Harness(scripts: <_Script>[_finalAnswer('ok')]);
        final contents = List<String>.generate(
          45,
          (index) => 'question ${index + 1}',
        );
        final (conversationId, userMessageId) = await harness.seedThread(
          contents,
        );

        final result = await harness.runtime
            .startTurn(
              conversationId: conversationId,
              userMessageId: userMessageId,
            )
            .result;

        expect(result, isA<AgentTurnSuccess>());
        final request = harness.provider.requests.single;
        expect(request.messages, hasLength(40));
        expect(request.messages.first.content, 'question 6');
        expect(request.messages.last.content, 'question 45');
      },
    );

    test('drops older history beyond the UTF-8 byte bound', () async {
      final harness = _Harness(
        limits: const AgentRuntimeLimits(maxHistoryUtf8Bytes: 200),
        scripts: <_Script>[_finalAnswer('ok')],
      );
      final contents = List<String>.generate(5, (index) => '你' * 40);
      final (conversationId, userMessageId) = await harness.seedThread(
        contents,
      );

      final result = await harness.runtime
          .startTurn(
            conversationId: conversationId,
            userMessageId: userMessageId,
          )
          .result;

      expect(result, isA<AgentTurnSuccess>());
      final request = harness.provider.requests.single;
      expect(request.messages, hasLength(1));
      expect(request.messages.single.content, '你' * 40);
    });

    test('fails typed when the target alone exceeds the byte bound', () async {
      final harness = _Harness(
        limits: const AgentRuntimeLimits(maxHistoryUtf8Bytes: 60),
        scripts: <_Script>[_finalAnswer('ok')],
      );
      final (conversationId, userMessageId) = await harness.seedUser('你' * 30);

      final result = await harness.runtime
          .startTurn(
            conversationId: conversationId,
            userMessageId: userMessageId,
          )
          .result;

      expect(_failureOf(result), AgentTurnFailure.historyLimitExceeded);
      expect(harness.provider.callCount, 0);
    });
  });

  group('cancellation and timeout', () {
    test(
      'cancellation propagates, keeps the user message, persists nothing',
      () async {
        final deltaYielded = Completer<void>();
        final harness = _Harness(
          scripts: <_Script>[
            (request, token) async* {
              yield AgentProviderTextDelta('partial');
              deltaYielded.complete();
              await token.whenCancelled;
              throw const AgentProviderException(
                AgentProviderFailure.cancelled,
              );
            },
          ],
        );
        final (conversationId, userMessageId) = await harness.seedUser(
          'question',
        );
        final session = harness.runtime.startTurn(
          conversationId: conversationId,
          userMessageId: userMessageId,
        );
        final events = <AgentTurnEvent>[];
        session.events.listen(events.add);

        await deltaYielded.future;
        session.cancel();
        final result = await session.result;

        expect(_failureOf(result), AgentTurnFailure.cancelled);
        expect(
          events.whereType<AgentTurnTextDelta>().map((event) => event.text),
          <String>['partial'],
        );
        final messages = await harness.messagesOf(conversationId);
        expect(messages, hasLength(1));
        expect(messages.single.role, ConversationMessageRole.user);
        expect(harness.provider.lastToken!.isCancelled, isTrue);
      },
    );

    test('overall timeout fails the turn and persists nothing', () async {
      final harness = _Harness(
        limits: const AgentRuntimeLimits(
          turnTimeout: Duration(milliseconds: 250),
        ),
        scripts: <_Script>[
          (request, token) async* {
            await token.whenCancelled;
            throw const AgentProviderException(AgentProviderFailure.cancelled);
          },
        ],
      );
      final (conversationId, userMessageId) = await harness.seedUser(
        'question',
      );

      final result = await harness.runtime
          .startTurn(
            conversationId: conversationId,
            userMessageId: userMessageId,
          )
          .result;

      expect(_failureOf(result), AgentTurnFailure.timeout);
      expect(await harness.messagesOf(conversationId), hasLength(1));
    });
  });

  group('one in-flight turn', () {
    test(
      'second concurrent turn on the same conversation is alreadyRunning',
      () async {
        final gate = Completer<void>();
        final harness = _Harness(
          scripts: <_Script>[
            (request, token) async* {
              await gate.future;
              yield AgentProviderTextDelta('first');
              yield AgentProviderCompleted('response-first');
            },
            _finalAnswer('second'),
          ],
        );
        final (conversationId, userMessageId) = await harness.seedUser(
          'question',
        );
        final first = harness.runtime.startTurn(
          conversationId: conversationId,
          userMessageId: userMessageId,
        );
        final second = harness.runtime.startTurn(
          conversationId: conversationId,
          userMessageId: userMessageId,
        );
        expect(harness.provider.callCount, 0);

        final secondResult = await second.result;
        expect(_failureOf(secondResult), AgentTurnFailure.alreadyRunning);

        gate.complete();
        expect(await first.result, isA<AgentTurnSuccess>());

        // The in-flight lock was released: a new user turn may run again.
        await harness.appendUser(conversationId, 'question 2');
        final slice = await harness.conversationService.loadConversation(
          conversationId: conversationId,
          limit: 100,
        );
        final third = harness.runtime.startTurn(
          conversationId: conversationId,
          userMessageId: slice.messages.last.messageId,
        );
        expect(await third.result, isA<AgentTurnSuccess>());
      },
    );

    test('different conversations may run independently', () async {
      final gate = Completer<void>();
      final harness = _Harness(
        scripts: <_Script>[
          (request, token) async* {
            await gate.future;
            yield AgentProviderTextDelta('slow');
            yield AgentProviderCompleted('response-slow');
          },
          _finalAnswer('fast'),
        ],
      );
      final (firstId, firstTarget) = await harness.seedUser('first');
      final (secondId, secondTarget) = await harness.seedUser('second');
      final slow = harness.runtime.startTurn(
        conversationId: firstId,
        userMessageId: firstTarget,
      );
      final fast = harness.runtime.startTurn(
        conversationId: secondId,
        userMessageId: secondTarget,
      );

      expect(await fast.result, isA<AgentTurnSuccess>());
      gate.complete();
      expect(await slow.result, isA<AgentTurnSuccess>());
      expect((await harness.messagesOf(secondId)).last.content, 'fast');
    });
  });

  group('failure windows and retry', () {
    test(
      'provider failure preserves the user message and retry regenerates',
      () async {
        final harness = _Harness(
          scripts: <_Script>[
            (request, token) async* {
              throw const AgentProviderException(
                AgentProviderFailure.temporarilyUnavailable,
              );
            },
            _finalAnswer('retry answer'),
          ],
        );
        final (conversationId, userMessageId) = await harness.seedUser(
          'question',
        );

        final first = harness.runtime.startTurn(
          conversationId: conversationId,
          userMessageId: userMessageId,
        );
        expect(
          _failureOf(await first.result),
          AgentTurnFailure.temporarilyUnavailable,
        );
        expect(await harness.messagesOf(conversationId), hasLength(1));

        final second = harness.runtime.startTurn(
          conversationId: conversationId,
          userMessageId: userMessageId,
        );
        expect(await second.result, isA<AgentTurnSuccess>());
        final messages = await harness.messagesOf(conversationId);
        expect(messages.map((message) => message.content), <String>[
          'question',
          'retry answer',
        ]);
        expect(
          messages.where(
            (message) => message.role == ConversationMessageRole.user,
          ),
          hasLength(1),
        );
        expect(harness.provider.callCount, 2);
      },
    );

    test(
      'tool continuation failure preserves the user message (window C)',
      () async {
        const state = _TestContinuationState('s');
        final harness = _Harness(
          scripts: <_Script>[
            _toolRound(<AgentProviderFunctionCall>[_call('call-1')], state),
            (request, token) async* {
              throw const AgentProviderException(
                AgentProviderFailure.temporarilyUnavailable,
              );
            },
          ],
        );
        final (conversationId, userMessageId) = await harness.seedUser(
          'question',
        );

        final result = await harness.runtime
            .startTurn(
              conversationId: conversationId,
              userMessageId: userMessageId,
            )
            .result;

        expect(_failureOf(result), AgentTurnFailure.temporarilyUnavailable);
        expect(harness.dispatcher.calls, hasLength(1));
        expect(await harness.messagesOf(conversationId), hasLength(1));
      },
    );

    test(
      'ambiguous append failure with the row present is treated as success',
      () async {
        final harness = _Harness(scripts: <_Script>[_finalAnswer('answer')]);
        harness.repository.appendOutcomes.add(
          const _AppendOutcome(
            failure: ConversationFailure.temporarilyUnavailable,
            persistRow: true,
          ),
        );
        final (conversationId, userMessageId) = await harness.seedUser(
          'question',
        );

        final result = await harness.runtime
            .startTurn(
              conversationId: conversationId,
              userMessageId: userMessageId,
            )
            .result;

        expect(result, isA<AgentTurnSuccess>());
        expect(harness.repository.appendCalls, 1);
        expect(harness.provider.callCount, 1);
        expect(
          (await harness.messagesOf(
            conversationId,
          ))
              .map((message) => message.content),
          <String>['question', 'answer'],
        );
      },
    );

    test(
      'confirmed-absent append failure retries the same final text',
      () async {
        final harness = _Harness(scripts: <_Script>[_finalAnswer('answer')]);
        harness.repository.appendOutcomes.add(
          const _AppendOutcome(
            failure: ConversationFailure.temporarilyUnavailable,
            persistRow: false,
          ),
        );
        final (conversationId, userMessageId) = await harness.seedUser(
          'question',
        );

        final result = await harness.runtime
            .startTurn(
              conversationId: conversationId,
              userMessageId: userMessageId,
            )
            .result;

        expect(result, isA<AgentTurnSuccess>());
        expect(harness.repository.appendCalls, 2);
        expect(harness.provider.callCount, 1);
        expect(
          (await harness.messagesOf(
            conversationId,
          ))
              .map((message) => message.content),
          <String>['question', 'answer'],
        );
      },
    );

    test(
      'unconfirmable storage state keeps a typed persistence failure',
      () async {
        late _Harness harness;
        harness = _Harness(
          scripts: <_Script>[
            (request, token) async* {
              harness.repository.loadFailure =
                  ConversationFailure.temporarilyUnavailable;
              yield AgentProviderTextDelta('answer');
              yield AgentProviderCompleted('response-final');
            },
          ],
        );
        harness.repository.appendOutcomes.add(
          const _AppendOutcome(
            failure: ConversationFailure.temporarilyUnavailable,
            persistRow: false,
          ),
        );
        final (conversationId, userMessageId) = await harness.seedUser(
          'question',
        );

        final result = await harness.runtime
            .startTurn(
              conversationId: conversationId,
              userMessageId: userMessageId,
            )
            .result;

        expect(_failureOf(result), AgentTurnFailure.persistenceFailed);
        expect(harness.provider.callCount, 1);
        expect(await harness.messagesOf(conversationId), hasLength(1));
      },
    );

    test(
      'persistence retry reuses generated text without provider rerun',
      () async {
        late _Harness harness;
        harness = _Harness(
          scripts: <_Script>[
            (request, token) async* {
              harness.repository.loadFailure =
                  ConversationFailure.temporarilyUnavailable;
              yield AgentProviderTextDelta('answer');
              yield AgentProviderCompleted('response-final');
            },
          ],
        );
        harness.repository.appendOutcomes.add(
          const _AppendOutcome(
            failure: ConversationFailure.temporarilyUnavailable,
            persistRow: false,
          ),
        );
        final (conversationId, userMessageId) = await harness.seedUser(
          'question',
        );

        final first = harness.runtime.startTurn(
          conversationId: conversationId,
          userMessageId: userMessageId,
        );
        expect(
          _failureOf(await first.result),
          AgentTurnFailure.persistenceFailed,
        );
        expect(harness.provider.callCount, 1);

        harness.repository.appendOutcomes.add(const _AppendOutcome());
        final second = harness.runtime.startTurn(
          conversationId: conversationId,
          userMessageId: userMessageId,
        );
        expect(await second.result, isA<AgentTurnSuccess>());
        expect(harness.provider.callCount, 1);
        expect(
          (await harness.messagesOf(
            conversationId,
          ))
              .map((message) => message.content),
          <String>['question', 'answer'],
        );
      },
    );

    test(
      'conversation deleted mid-turn fails safely without recreation',
      () async {
        var conversationId = '';
        late _Harness harness;
        harness = _Harness(
          scripts: <_Script>[
            (request, token) async* {
              harness.repository.deleteConversation(conversationId);
              yield AgentProviderTextDelta('answer');
              yield AgentProviderCompleted('response-final');
            },
          ],
        );
        final (seededId, userMessageId) = await harness.seedUser('question');
        conversationId = seededId;
        final createCallsBefore = harness.repository.createCalls;

        final result = await harness.runtime
            .startTurn(
              conversationId: conversationId,
              userMessageId: userMessageId,
            )
            .result;

        expect(_failureOf(result), AgentTurnFailure.conversationUnavailable);
        expect(harness.repository.deleteCalls, 1);
        expect(harness.repository.createCalls, createCallsBefore);
      },
    );

    test(
      'learning space unavailable mid-turn fails with scopeUnavailable',
      () async {
        var conversationId = '';
        late _Harness harness;
        harness = _Harness(
          scripts: <_Script>[
            (request, token) async* {
              harness.repository.setScopeUnavailable(conversationId);
              yield AgentProviderTextDelta('answer');
              yield AgentProviderCompleted('response-final');
            },
          ],
        );
        final (seededId, userMessageId) = await harness.seedUser(
          'question',
          scope: ConversationScope.learningSpace('project-a'),
        );
        conversationId = seededId;

        final result = await harness.runtime
            .startTurn(
              conversationId: conversationId,
              userMessageId: userMessageId,
            )
            .result;

        expect(_failureOf(result), AgentTurnFailure.scopeUnavailable);
        expect(await harness.messagesOf(conversationId), hasLength(1));
      },
    );

    test('already-completed target never regenerates', () async {
      final harness = _Harness(scripts: <_Script>[_finalAnswer('new')]);
      final (conversationId, userMessageId) = await harness.seedUser(
        'question',
      );
      await harness.appendAssistant(conversationId, 'existing');

      final result = await harness.runtime
          .startTurn(
            conversationId: conversationId,
            userMessageId: userMessageId,
          )
          .result;

      expect(result, isA<AgentTurnAlreadyCompleted>());
      expect(
        (result as AgentTurnAlreadyCompleted).assistantMessage.content,
        'existing',
      );
      expect(harness.provider.callCount, 0);
    });
  });

  group('target validation', () {
    test(
      'unavailable scope at turn start fails without a provider call',
      () async {
        final harness = _Harness(scripts: <_Script>[_finalAnswer('x')]);
        final (conversationId, userMessageId) = await harness.seedUser(
          'question',
        );
        harness.repository.setScopeUnavailable(conversationId);

        final result = await harness.runtime
            .startTurn(
              conversationId: conversationId,
              userMessageId: userMessageId,
            )
            .result;

        expect(_failureOf(result), AgentTurnFailure.scopeUnavailable);
        expect(harness.provider.callCount, 0);
      },
    );

    test('rejects an Assistant message id as the turn target', () async {
      final harness = _Harness(scripts: <_Script>[_finalAnswer('x')]);
      final (conversationId, userMessageId) = await harness.seedUser(
        'question',
      );
      await harness.appendAssistant(conversationId, 'existing');
      final assistantId = (await harness.messagesOf(
        conversationId,
      ))
          .last
          .messageId;

      final result = await harness.runtime
          .startTurn(conversationId: conversationId, userMessageId: assistantId)
          .result;

      expect(_failureOf(result), AgentTurnFailure.invalidTarget);
      expect(harness.provider.callCount, 0);
    });

    test('rejects a target that is not the latest user turn', () async {
      final harness = _Harness(scripts: <_Script>[_finalAnswer('x')]);
      final (conversationId, userMessageId) = await harness.seedUser('first');
      await harness.appendUser(conversationId, 'second');

      final result = await harness.runtime
          .startTurn(
            conversationId: conversationId,
            userMessageId: userMessageId,
          )
          .result;

      expect(_failureOf(result), AgentTurnFailure.invalidTarget);
      expect(harness.provider.callCount, 0);
    });

    test('missing target message is invalidTarget', () async {
      final harness = _Harness(scripts: <_Script>[_finalAnswer('x')]);
      final (conversationId, _) = await harness.seedUser('question');

      final result = await harness.runtime
          .startTurn(
            conversationId: conversationId,
            userMessageId: 'missing-message',
          )
          .result;

      expect(_failureOf(result), AgentTurnFailure.invalidTarget);
    });

    test('invalid identifiers fail typed before any work', () async {
      final harness = _Harness(scripts: <_Script>[_finalAnswer('x')]);
      final session = harness.runtime.startTurn(
        conversationId: '',
        userMessageId: 'message-1',
      );

      expect(_failureOf(await session.result), AgentTurnFailure.invalidTarget);
      expect(harness.repository.loadCalls, 0);
    });

    test('missing conversation is a typed failure', () async {
      final harness = _Harness(scripts: <_Script>[_finalAnswer('x')]);
      final session = harness.runtime.startTurn(
        conversationId: 'missing-conversation',
        userMessageId: 'message-1',
      );

      expect(
        _failureOf(await session.result),
        AgentTurnFailure.conversationUnavailable,
      );
    });
  });

  group('provider malformed responses', () {
    test('empty final visible text fails typed without persistence', () async {
      final harness = _Harness(
        scripts: <_Script>[
          (request, token) async* {
            yield AgentProviderCompleted('response-empty');
          },
        ],
      );
      final (conversationId, userMessageId) = await harness.seedUser(
        'question',
      );

      final result = await harness.runtime
          .startTurn(
            conversationId: conversationId,
            userMessageId: userMessageId,
          )
          .result;

      expect(_failureOf(result), AgentTurnFailure.providerMalformed);
      expect(await harness.messagesOf(conversationId), hasLength(1));
    });

    test('provider round without a completed event is malformed', () async {
      final harness = _Harness(
        scripts: <_Script>[
          (request, token) async* {
            yield AgentProviderTextDelta('partial');
          },
        ],
      );
      final (conversationId, userMessageId) = await harness.seedUser(
        'question',
      );

      final result = await harness.runtime
          .startTurn(
            conversationId: conversationId,
            userMessageId: userMessageId,
          )
          .result;

      expect(_failureOf(result), AgentTurnFailure.providerMalformed);
      expect(await harness.messagesOf(conversationId), hasLength(1));
    });

    test('tool round without continuation state is malformed', () async {
      final harness = _Harness(
        scripts: <_Script>[
          (request, token) async* {
            yield _call('call-1');
            yield AgentProviderCompleted('response-tool');
          },
        ],
      );
      final (conversationId, userMessageId) = await harness.seedUser(
        'question',
      );

      final result = await harness.runtime
          .startTurn(
            conversationId: conversationId,
            userMessageId: userMessageId,
          )
          .result;

      expect(_failureOf(result), AgentTurnFailure.providerMalformed);
      expect(harness.dispatcher.calls, isEmpty);
    });
  });

  group('SPL-1 StudyPlan staging integration', () {
    test('semantic replay in a live turn emits exactly one staged event',
        () async {
      const state = _TestContinuationState('s');
      final harness = _Harness(
        wireStudyPlan: true,
        scripts: <_Script>[
          _toolRound(<AgentProviderFunctionCall>[_studyPlanCall('s-1')], state),
          _finalAnswer('answer'),
        ],
      );
      final (conversationId, userMessageId) = await harness.seedUser(
        'question',
      );
      // Pre-stage the exact same fingerprint so the tool call resolves as a
      // semantic replay (no fresh planning read, same draft identity).
      final staged = await harness.studyPlanDraftService.stage(
        sourceConversationId: conversationId,
        sourceMessageId: userMessageId,
        sourceScope: ConversationScope.global(),
        bankName: 'Math',
        dailyTarget: 30,
      ) as StudyPlanStageResultStaged;

      final session = harness.runtime.startTurn(
        conversationId: conversationId,
        userMessageId: userMessageId,
      );
      final events = <AgentTurnEvent>[];
      session.events.listen(events.add);

      final result = await session.result;

      expect(result, isA<AgentTurnSuccess>());
      final stagedEvents = events.whereType<AgentTurnStudyPlanDraftStaged>();
      expect(stagedEvents, hasLength(1));
      expect(stagedEvents.single.draftId, staged.draft.draftId);
      expect(stagedEvents.single.outcome, 'pending');
    });

    test('cancel before staged presentation emission emits zero events',
        () async {
      final roundYielded = Completer<void>();
      final harness = _Harness(
        wireStudyPlan: true,
        scripts: <_Script>[
          (request, token) async* {
            yield _studyPlanCall('s-1');
            roundYielded.complete();
            await token.whenCancelled;
            throw const AgentProviderException(
              AgentProviderFailure.cancelled,
            );
          },
          _finalAnswer('answer'),
        ],
      );
      final (conversationId, userMessageId) = await harness.seedUser(
        'question',
      );
      // Pre-stage so the tool call would resolve as a semantic replay.
      await harness.studyPlanDraftService.stage(
        sourceConversationId: conversationId,
        sourceMessageId: userMessageId,
        sourceScope: ConversationScope.global(),
        bankName: 'Math',
        dailyTarget: 30,
      );

      final session = harness.runtime.startTurn(
        conversationId: conversationId,
        userMessageId: userMessageId,
      );
      final events = <AgentTurnEvent>[];
      session.events.listen(events.add);

      await roundYielded.future;
      session.cancel();
      final result = await session.result;

      expect(_failureOf(result), AgentTurnFailure.cancelled);
      expect(events.whereType<AgentTurnStudyPlanDraftStaged>(), isEmpty);
    });

    test('expired turn deadline emits zero staged events', () async {
      final roundYielded = Completer<void>();
      final harness = _Harness(
        wireStudyPlan: true,
        limits: const AgentRuntimeLimits(
          turnTimeout: Duration(milliseconds: 120),
        ),
        scripts: <_Script>[
          (request, token) async* {
            yield _studyPlanCall('s-1');
            roundYielded.complete();
            await token.whenCancelled;
            throw const AgentProviderException(
              AgentProviderFailure.cancelled,
            );
          },
        ],
      );
      final (conversationId, userMessageId) = await harness.seedUser(
        'question',
      );
      await harness.studyPlanDraftService.stage(
        sourceConversationId: conversationId,
        sourceMessageId: userMessageId,
        sourceScope: ConversationScope.global(),
        bankName: 'Math',
        dailyTarget: 30,
      );

      final session = harness.runtime.startTurn(
        conversationId: conversationId,
        userMessageId: userMessageId,
      );
      final events = <AgentTurnEvent>[];
      session.events.listen(events.add);

      await roundYielded.future;
      final result = await session.result;

      expect(_failureOf(result), AgentTurnFailure.timeout);
      expect(events.whereType<AgentTurnStudyPlanDraftStaged>(), isEmpty);
    });
  });

  group('bounded fallback v0', () {
    test('Primary success: Fallback provider is never called', () async {
      final harness = _Harness(
        fallbackProfileId: 'profile-fallback',
        scripts: <_Script>[_finalAnswer('Primary Answer')],
        fallbackScripts: <_Script>[_finalAnswer('Fallback Answer')],
      );
      final (conversationId, userMessageId) =
          await harness.seedUser('question');

      final session = harness.runtime.startTurn(
        conversationId: conversationId,
        userMessageId: userMessageId,
      );
      final result = await session.result;

      expect(result, isA<AgentTurnSuccess>());
      expect((result as AgentTurnSuccess).assistantMessage.content,
          'Primary Answer');
      expect(harness.provider.callCount, 1);
      expect(harness.fallbackProvider.callCount, 0);
    });

    test('no fallback configured: existing failure behavior unchanged',
        () async {
      final harness = _Harness(
        scripts: <_Script>[
          (request, token) async* {
            throw const AgentProviderException(
                AgentProviderFailure.rateLimited);
          },
        ],
      );
      final (conversationId, userMessageId) =
          await harness.seedUser('question');

      final session = harness.runtime.startTurn(
        conversationId: conversationId,
        userMessageId: userMessageId,
      );
      final result = await session.result;

      expect(_failureOf(result), AgentTurnFailure.rateLimited);
      expect(harness.provider.callCount, 1);
    });

    test(
        'Primary rateLimited before output -> fallback used exactly once -> success',
        () async {
      final harness = _Harness(
        fallbackProfileId: 'profile-fallback',
        scripts: <_Script>[
          (request, token) async* {
            throw const AgentProviderException(
                AgentProviderFailure.rateLimited);
          },
        ],
        fallbackScripts: <_Script>[
          _finalAnswer('Fallback Answer'),
        ],
      );
      final (conversationId, userMessageId) =
          await harness.seedUser('question');

      final session = harness.runtime.startTurn(
        conversationId: conversationId,
        userMessageId: userMessageId,
      );
      final result = await session.result;

      expect(result, isA<AgentTurnSuccess>());
      expect((result as AgentTurnSuccess).assistantMessage.content,
          'Fallback Answer');
      expect(harness.provider.callCount, 1);
      expect(harness.fallbackProvider.callCount, 1);

      final messages = await harness.messagesOf(conversationId);
      expect(messages, hasLength(2));
      expect(messages.first.role, ConversationMessageRole.user);
      expect(messages.last.role, ConversationMessageRole.assistant);
      expect(messages.last.content, 'Fallback Answer');
    });

    test('Primary temporarilyUnavailable before output -> fallback success',
        () async {
      final harness = _Harness(
        fallbackProfileId: 'profile-fallback',
        scripts: <_Script>[
          (request, token) async* {
            throw const AgentProviderException(
              AgentProviderFailure.temporarilyUnavailable,
            );
          },
        ],
        fallbackScripts: <_Script>[
          _finalAnswer('Fallback Answer Temp'),
        ],
      );
      final (conversationId, userMessageId) =
          await harness.seedUser('question');

      final session = harness.runtime.startTurn(
        conversationId: conversationId,
        userMessageId: userMessageId,
      );
      final result = await session.result;

      expect(result, isA<AgentTurnSuccess>());
      expect(
        (result as AgentTurnSuccess).assistantMessage.content,
        'Fallback Answer Temp',
      );
      expect(harness.provider.callCount, 1);
      expect(harness.fallbackProvider.callCount, 1);
    });

    test('Primary unsupportedModel before output -> fallback success',
        () async {
      final harness = _Harness(
        fallbackProfileId: 'profile-fallback',
        scripts: <_Script>[
          (request, token) async* {
            throw const AgentProviderException(
              AgentProviderFailure.unsupportedModel,
            );
          },
        ],
        fallbackScripts: <_Script>[
          _finalAnswer('Fallback Answer Model'),
        ],
      );
      final (conversationId, userMessageId) =
          await harness.seedUser('question');

      final session = harness.runtime.startTurn(
        conversationId: conversationId,
        userMessageId: userMessageId,
      );
      final result = await session.result;

      expect(result, isA<AgentTurnSuccess>());
      expect(
        (result as AgentTurnSuccess).assistantMessage.content,
        'Fallback Answer Model',
      );
      expect(harness.provider.callCount, 1);
      expect(harness.fallbackProvider.callCount, 1);
    });

    test('Primary incompleteResponse before output -> fallback success',
        () async {
      final harness = _Harness(
        fallbackProfileId: 'profile-fallback',
        scripts: <_Script>[
          (request, token) async* {
            // Stream closes without AgentProviderCompleted
          },
        ],
        fallbackScripts: <_Script>[
          _finalAnswer('Fallback Answer Incomplete'),
        ],
      );
      final (conversationId, userMessageId) =
          await harness.seedUser('question');

      final session = harness.runtime.startTurn(
        conversationId: conversationId,
        userMessageId: userMessageId,
      );
      final result = await session.result;

      expect(result, isA<AgentTurnSuccess>());
      expect(
        (result as AgentTurnSuccess).assistantMessage.content,
        'Fallback Answer Incomplete',
      );
      expect(harness.provider.callCount, 1);
      expect(harness.fallbackProvider.callCount, 1);
    });

    test('Primary internalError before output -> fallback success', () async {
      final harness = _Harness(
        fallbackProfileId: 'profile-fallback',
        scripts: <_Script>[
          (request, token) async* {
            throw const AgentProviderException(
              AgentProviderFailure.internalError,
            );
          },
        ],
        fallbackScripts: <_Script>[
          _finalAnswer('Fallback Answer Internal'),
        ],
      );
      final (conversationId, userMessageId) =
          await harness.seedUser('question');

      final session = harness.runtime.startTurn(
        conversationId: conversationId,
        userMessageId: userMessageId,
      );
      final result = await session.result;

      expect(result, isA<AgentTurnSuccess>());
      expect(
        (result as AgentTurnSuccess).assistantMessage.content,
        'Fallback Answer Internal',
      );
      expect(harness.provider.callCount, 1);
      expect(harness.fallbackProvider.callCount, 1);
    });

    test('Ineligible Primary invalidRequest -> fallback NOT called', () async {
      final harness = _Harness(
        fallbackProfileId: 'profile-fallback',
        scripts: <_Script>[
          (request, token) async* {
            throw const AgentProviderException(
              AgentProviderFailure.invalidRequest,
            );
          },
        ],
        fallbackScripts: <_Script>[
          _finalAnswer('Should not run'),
        ],
      );
      final (conversationId, userMessageId) =
          await harness.seedUser('question');

      final session = harness.runtime.startTurn(
        conversationId: conversationId,
        userMessageId: userMessageId,
      );
      final result = await session.result;

      expect(_failureOf(result), AgentTurnFailure.providerMalformed);
      expect(harness.provider.callCount, 1);
      expect(harness.fallbackProvider.callCount, 0);
    });

    test('Ineligible Primary unsupportedCapability -> fallback NOT called',
        () async {
      final harness = _Harness(
        fallbackProfileId: 'profile-fallback',
        scripts: <_Script>[
          (request, token) async* {
            throw const AgentProviderException(
              AgentProviderFailure.unsupportedCapability,
            );
          },
        ],
        fallbackScripts: <_Script>[
          _finalAnswer('Should not run'),
        ],
      );
      final (conversationId, userMessageId) =
          await harness.seedUser('question');

      final session = harness.runtime.startTurn(
        conversationId: conversationId,
        userMessageId: userMessageId,
      );
      final result = await session.result;

      expect(_failureOf(result), AgentTurnFailure.unsupportedCapability);
      expect(harness.provider.callCount, 1);
      expect(harness.fallbackProvider.callCount, 0);
    });

    test('Fallback itself fails -> no third attempt -> final typed failure',
        () async {
      final harness = _Harness(
        fallbackProfileId: 'profile-fallback',
        scripts: <_Script>[
          (request, token) async* {
            throw const AgentProviderException(
                AgentProviderFailure.rateLimited);
          },
        ],
        fallbackScripts: <_Script>[
          (request, token) async* {
            throw const AgentProviderException(
              AgentProviderFailure.authentication,
            );
          },
        ],
      );
      final (conversationId, userMessageId) =
          await harness.seedUser('question');

      final session = harness.runtime.startTurn(
        conversationId: conversationId,
        userMessageId: userMessageId,
      );
      final result = await session.result;

      expect(_failureOf(result), AgentTurnFailure.authentication);
      expect(harness.provider.callCount, 1);
      expect(harness.fallbackProvider.callCount, 1);
    });

    test('Primary emits TextDelta then fails -> fallback NOT called', () async {
      final harness = _Harness(
        fallbackProfileId: 'profile-fallback',
        scripts: <_Script>[
          (request, token) async* {
            yield AgentProviderTextDelta('Partial text...');
            throw const AgentProviderException(
                AgentProviderFailure.rateLimited);
          },
        ],
        fallbackScripts: <_Script>[
          _finalAnswer('Should not run'),
        ],
      );
      final (conversationId, userMessageId) =
          await harness.seedUser('question');

      final session = harness.runtime.startTurn(
        conversationId: conversationId,
        userMessageId: userMessageId,
      );
      final result = await session.result;

      expect(_failureOf(result), AgentTurnFailure.rateLimited);
      expect(harness.provider.callCount, 1);
      expect(harness.fallbackProvider.callCount, 0);
    });

    test('Primary emits WebSearch progress then fails -> fallback NOT called',
        () async {
      final harness = _Harness(
        fallbackProfileId: 'profile-fallback',
        webEnabled: true,
        scripts: <_Script>[
          (request, token) async* {
            yield const AgentProviderWebSearchEvent(
              AgentProviderWebSearchPhase.searching,
            );
            throw const AgentProviderException(
                AgentProviderFailure.rateLimited);
          },
        ],
        fallbackScripts: <_Script>[
          _finalAnswer('Should not run'),
        ],
      );
      final (conversationId, userMessageId) =
          await harness.seedUser('question');

      final session = harness.runtime.startTurn(
        conversationId: conversationId,
        userMessageId: userMessageId,
      );
      final result = await session.result;

      expect(_failureOf(result), AgentTurnFailure.rateLimited);
      expect(harness.provider.callCount, 1);
      expect(harness.fallbackProvider.callCount, 0);
    });

    test(
        'Primary completes tool-call round -> local tool executes once -> subsequent failure -> fallback NOT called',
        () async {
      final harness = _Harness(
        fallbackProfileId: 'profile-fallback',
        scripts: <_Script>[
          _toolRound(
            <_Call>[_call('call-1', name: 'list_question_banks')],
            const _TestContinuationState('round-1'),
          ),
          (request, token) async* {
            throw const AgentProviderException(
                AgentProviderFailure.rateLimited);
          },
        ],
        fallbackScripts: <_Script>[
          _finalAnswer('Should not run'),
        ],
      );
      final (conversationId, userMessageId) =
          await harness.seedUser('question');

      final session = harness.runtime.startTurn(
        conversationId: conversationId,
        userMessageId: userMessageId,
      );
      final result = await session.result;

      expect(_failureOf(result), AgentTurnFailure.rateLimited);
      expect(harness.dispatcher.calls, hasLength(1));
      expect(harness.provider.callCount, 2);
      expect(harness.fallbackProvider.callCount, 0);
    });

    test(
        'W0 proposal is staged -> subsequent provider failure -> fallback NOT called -> proposal count exactly one',
        () async {
      final harness = _Harness(
        fallbackProfileId: 'profile-fallback',
        wireProposal: true,
        scripts: <_Script>[
          _toolRound(
            <_Call>[_proposalCall('call-prop-1')],
            const _TestContinuationState('round-1'),
          ),
          (request, token) async* {
            throw const AgentProviderException(
                AgentProviderFailure.rateLimited);
          },
        ],
        fallbackScripts: <_Script>[
          _finalAnswer('Should not run'),
        ],
      );
      final (conversationId, userMessageId) =
          await harness.seedUser('question');

      final session = harness.runtime.startTurn(
        conversationId: conversationId,
        userMessageId: userMessageId,
      );
      final events = <AgentTurnEvent>[];
      session.events.listen(events.add);

      final result = await session.result;

      expect(_failureOf(result), AgentTurnFailure.rateLimited);
      expect(events.whereType<AgentTurnProposalStaged>(), hasLength(1));
      expect(harness.proposalPersistence.admissionRequests, isNotEmpty);
      expect(harness.fallbackProvider.callCount, 0);
    });

    test(
        'StudyPlanDraft is staged -> subsequent provider failure -> fallback NOT called -> draft count exactly one',
        () async {
      final harness = _Harness(
        fallbackProfileId: 'profile-fallback',
        wireStudyPlan: true,
        scripts: <_Script>[
          _toolRound(
            <_Call>[_studyPlanCall('call-plan-1')],
            const _TestContinuationState('round-1'),
          ),
          (request, token) async* {
            throw const AgentProviderException(
                AgentProviderFailure.rateLimited);
          },
        ],
        fallbackScripts: <_Script>[
          _finalAnswer('Should not run'),
        ],
      );
      final (conversationId, userMessageId) =
          await harness.seedUser('question');

      final session = harness.runtime.startTurn(
        conversationId: conversationId,
        userMessageId: userMessageId,
      );
      final events = <AgentTurnEvent>[];
      session.events.listen(events.add);

      final result = await session.result;

      expect(_failureOf(result), AgentTurnFailure.rateLimited);
      expect(events.whereType<AgentTurnStudyPlanDraftStaged>(), hasLength(1));
      expect(harness.fallbackProvider.callCount, 0);
    });

    test(
        'retrieval-approved turn + Primary eligible failure -> fallback NOT called',
        () async {
      final harness = _Harness(
        fallbackProfileId: 'profile-fallback',
        wireRetrieval: true,
        scripts: <_Script>[
          (request, token) async* {
            throw const AgentProviderException(
                AgentProviderFailure.rateLimited);
          },
        ],
        fallbackScripts: <_Script>[
          _finalAnswer('Should not run'),
        ],
      );
      final (conversationId, userMessageId) = await harness.seedUser(
        'question',
        fileIds: const <String>['file-1'],
      );

      final session = harness.runtime.startTurnWithRetrieval(
        conversationId: conversationId,
        userMessageId: userMessageId,
        approval: RetrievalEgressApproval(const <String>['file-1']),
      );
      final result = await session.result;

      expect(_failureOf(result), AgentTurnFailure.rateLimited);
      expect(harness.provider.callCount, 1);
      expect(harness.fallbackProvider.callCount, 0);
    });

    test(
        'retrieval approval with unattached file -> grant null -> fallback still forbidden',
        () async {
      final harness = _Harness(
        fallbackProfileId: 'profile-fallback',
        wireRetrieval: true,
        scripts: <_Script>[
          (request, token) async* {
            throw const AgentProviderException(
                AgentProviderFailure.rateLimited);
          },
        ],
        fallbackScripts: <_Script>[
          _finalAnswer('Should not run'),
        ],
      );
      final (conversationId, userMessageId) =
          await harness.seedUser('question');

      final session = harness.runtime.startTurnWithRetrieval(
        conversationId: conversationId,
        userMessageId: userMessageId,
        approval: RetrievalEgressApproval(const <String>['unattached-file']),
      );
      final result = await session.result;

      expect(_failureOf(result), AgentTurnFailure.rateLimited);
      expect(harness.provider.callCount, 1);
      expect(harness.fallbackProvider.callCount, 0);

      final messages = await harness.messagesOf(conversationId);
      expect(messages, hasLength(1));
      expect(messages.single.role, ConversationMessageRole.user);
    });

    test('no approved file-content egress -> normal fallback still eligible',
        () async {
      final harness = _Harness(
        fallbackProfileId: 'profile-fallback',
        wireRetrieval: true,
        scripts: <_Script>[
          (request, token) async* {
            throw const AgentProviderException(
                AgentProviderFailure.rateLimited);
          },
        ],
        fallbackScripts: <_Script>[
          _finalAnswer('Fallback Answer Retrieval Turn'),
        ],
      );
      final (conversationId, userMessageId) = await harness.seedUser(
        'question',
        fileIds: const <String>['file-1'],
      );

      final session = harness.runtime.startTurn(
        conversationId: conversationId,
        userMessageId: userMessageId,
      );
      final result = await session.result;

      expect(result, isA<AgentTurnSuccess>());
      expect(
        (result as AgentTurnSuccess).assistantMessage.content,
        'Fallback Answer Retrieval Turn',
      );
      expect(harness.provider.callCount, 1);
      expect(harness.fallbackProvider.callCount, 1);
    });

    test('user cancel before fallback transition -> fallback NOT started',
        () async {
      final primaryRunning = Completer<void>();
      final harness = _Harness(
        fallbackProfileId: 'profile-fallback',
        scripts: <_Script>[
          (request, token) async* {
            primaryRunning.complete();
            await token.whenCancelled;
            throw const AgentProviderException(AgentProviderFailure.cancelled);
          },
        ],
        fallbackScripts: <_Script>[
          _finalAnswer('Should not run'),
        ],
      );
      final (conversationId, userMessageId) =
          await harness.seedUser('question');

      final session = harness.runtime.startTurn(
        conversationId: conversationId,
        userMessageId: userMessageId,
      );
      await primaryRunning.future;
      session.cancel();
      final result = await session.result;

      expect(_failureOf(result), AgentTurnFailure.cancelled);
      expect(harness.fallbackProvider.callCount, 0);
    });

    test(
        'fallback active then user cancel -> result cancelled -> no further attempt',
        () async {
      final fallbackRunning = Completer<void>();
      final harness = _Harness(
        fallbackProfileId: 'profile-fallback',
        scripts: <_Script>[
          (request, token) async* {
            throw const AgentProviderException(
                AgentProviderFailure.rateLimited);
          },
        ],
        fallbackScripts: <_Script>[
          (request, token) async* {
            fallbackRunning.complete();
            await token.whenCancelled;
            throw const AgentProviderException(AgentProviderFailure.cancelled);
          },
        ],
      );
      final (conversationId, userMessageId) =
          await harness.seedUser('question');

      final session = harness.runtime.startTurn(
        conversationId: conversationId,
        userMessageId: userMessageId,
      );
      await fallbackRunning.future;
      session.cancel();
      final result = await session.result;

      expect(_failureOf(result), AgentTurnFailure.cancelled);
      expect(harness.provider.callCount, 1);
      expect(harness.fallbackProvider.callCount, 1);
    });

    test('global timeout -> fallback does not reset timeout/budget', () async {
      final harness = _Harness(
        fallbackProfileId: 'profile-fallback',
        limits: const AgentRuntimeLimits(
          turnTimeout: Duration(milliseconds: 60),
        ),
        scripts: <_Script>[
          (request, token) async* {
            await Future<void>.delayed(const Duration(milliseconds: 80));
            throw const AgentProviderException(AgentProviderFailure.timeout);
          },
        ],
        fallbackScripts: <_Script>[
          _finalAnswer('Should not run'),
        ],
      );
      final (conversationId, userMessageId) =
          await harness.seedUser('question');

      final session = harness.runtime.startTurn(
        conversationId: conversationId,
        userMessageId: userMessageId,
      );
      final result = await session.result;

      expect(_failureOf(result), AgentTurnFailure.timeout);
      expect(harness.fallbackProvider.callCount, 0);
    });

    test('zero shared turn deadline opens neither Provider', () async {
      final harness = _Harness(
        limits: const AgentRuntimeLimits(turnTimeout: Duration.zero),
        fallbackProfileId: 'profile-fallback',
      );
      final (cid, mid) = await harness.seedUser('question');
      final result = await harness.runtime
          .startTurn(conversationId: cid, userMessageId: mid)
          .result;
      expect(_failureOf(result), AgentTurnFailure.timeout);
      expect(harness.provider.callCount, 0);
      expect(harness.fallbackProvider.callCount, 0);
      expect((await harness.messagesOf(cid)).where(_isAssistant), isEmpty);
    });

    for (final afterRead in [false, true]) {
      for (final source in _TimeoutSource.values) {
        test(
            'shared deadline and fallback: ${source.name}, afterRead=$afterRead',
            () async {
          final sink = _MemoryLogSink();
          AppLogger.setSink(sink);
          addTearDown(() => AppLogger.setSink(null));
          final listening = Completer<void>();
          final pending = StreamController<AgentProviderEvent>(
              sync: true, onListen: listening.complete);
          final fixture = _ReadContinuationFixture();
          final harness = fixture.harness(enabled: afterRead, scripts: [
            if (afterRead)
              _toolRound([_r7Call('read')], const _TestContinuationState('p')),
            (_, __) => pending.stream,
          ]);
          final (cid, mid) = await harness.seedUser('question');
          final primaryRounds = afterRead ? 2 : 1;
          final budget = const AgentRuntimeLimits().turnTimeout;
          late void Function() fireDeadline;
          final session = runZoned(
            () => harness.runtime
                .startTurn(conversationId: cid, userMessageId: mid),
            zoneSpecification: controlFirstTimerWhere((duration) {
              if (source == _TimeoutSource.turnDeadline) {
                return duration == budget;
              }
              final last = sink.records.lastOrNull?.data;
              return last?['stage'] == 'provider_round_started' &&
                  last?['providerRound'] == primaryRounds &&
                  duration > Duration.zero &&
                  duration <= budget;
            }, (fire) => fireDeadline = fire),
          );
          await listening.future;
          final providerTimedOut = source == _TimeoutSource.providerTimeout;
          if (providerTimedOut) {
            pending.addError(
                const AgentProviderException(AgentProviderFailure.timeout));
          } else {
            fireDeadline();
            pending.add(AgentProviderTextDelta('late'));
          }
          final result = await session.result;
          await pending.close();

          expect(harness.provider.callCount, primaryRounds);
          expect(harness.fallbackProvider.callCount, providerTimedOut ? 1 : 0);
          expect(fixture.handlerEntries, afterRead ? 1 : 0);
          if (providerTimedOut) {
            expect(result, isA<AgentTurnSuccess>());
          } else {
            expect(_failureOf(result), AgentTurnFailure.timeout);
          }
          expect(
              (await harness.messagesOf(cid))
                  .where(_isAssistant)
                  .map((m) => m.content),
              providerTimedOut ? ['continued'] : isEmpty);
          await AppLogger.flush();
          _expectRoundTerminals(
              sink, primaryRounds + (providerTimedOut ? 1 : 0));
          expect(
              sink.records
                  .where((r) => r.data['stage'] == 'fallback_attempted'),
              hasLength(providerTimedOut ? 1 : 0));
          final failed = sink.records.singleWhere((r) =>
              r.data['stage'] == 'provider_round_completed' &&
              r.data['providerRound'] == primaryRounds);
          expect(failed.data['outcome'], 'failed');
          expect(failed.data['failureBoundary'], 'transport');
          expect(failed.data['failureCode'], 'stream_timeout');
          expect(failed.data['visibleCharacterCount'], 0);
        });
      }
    }

    test(
        'retry after completed fallback turn returns existing Assistant message',
        () async {
      final harness = _Harness(
        fallbackProfileId: 'profile-fallback',
        scripts: <_Script>[
          (request, token) async* {
            throw const AgentProviderException(
                AgentProviderFailure.rateLimited);
          },
        ],
        fallbackScripts: <_Script>[
          _finalAnswer('Durable Fallback Output'),
        ],
      );
      final (conversationId, userMessageId) =
          await harness.seedUser('question');

      final session1 = harness.runtime.startTurn(
        conversationId: conversationId,
        userMessageId: userMessageId,
      );
      final result1 = await session1.result;
      expect(result1, isA<AgentTurnSuccess>());
      expect((result1 as AgentTurnSuccess).assistantMessage.content,
          'Durable Fallback Output');

      final session2 = harness.runtime.startTurn(
        conversationId: conversationId,
        userMessageId: userMessageId,
      );
      final result2 = await session2.result;
      expect(result2, isA<AgentTurnAlreadyCompleted>());
      expect((result2 as AgentTurnAlreadyCompleted).assistantMessage.content,
          'Durable Fallback Output');
      expect(harness.provider.callCount, 1);
      expect(harness.fallbackProvider.callCount, 1);
    });
  });

  group('CONV-MOVE Agent scope regression', () {
    test(
      'new turn on relocated conversation observes updated scope in prompt and tools',
      () async {
        String? observedSystemPrompt;
        const state = _TestContinuationState('s');
        final harness = _Harness(
          wireProposal: true,
          scripts: <_Script>[
            (request, token) async* {
              observedSystemPrompt = request.systemPrompt;
              yield _proposalCall('p-1');
              yield AgentProviderCompleted(
                'response-tool',
                continuationState: state,
              );
            },
            _finalAnswer('Done'),
          ],
        );
        final (conversationId, _) = await harness.seedUser(
          'initial question in global',
          scope: ConversationScope.global(),
        );

        // Explicitly relocate conversation to space-b
        await harness.repository.moveConversation(
          conversationId: conversationId,
          targetScope: ConversationScope.learningSpace('space-b'),
          movedAt: DateTime.utc(2026, 8, 16, 2, 0),
        );

        // Append a new user message
        final appendResult =
            await harness.conversationService.appendUserMessage(
          conversationId: conversationId,
          content: 'follow-up question in space B',
        );

        final session = harness.runtime.startTurn(
          conversationId: conversationId,
          userMessageId: appendResult.message.messageId,
        );
        final result = await session.result;

        expect(result, isA<AgentTurnSuccess>());
        expect(observedSystemPrompt, isNotNull);
        expect(
          observedSystemPrompt,
          contains('- This conversation belongs to a Learning Space.'),
        );
        expect(
          observedSystemPrompt,
          isNot(contains('- This conversation is Global.')),
        );
        expect(harness.proposalPersistence.admissionRequests, isNotEmpty);
        final admission = harness.proposalPersistence.admissionRequests.first;
        expect(admission.scope, ConversationScope.learningSpace('space-b'));
      },
    );
  });
  group('OBS-1 agent trace', () {
    tearDown(() {
      AppLogger.setSink(null);
    });

    test('every production turn session exposes one stable diagnostic id',
        () async {
      final harness = _Harness(scripts: <_Script>[_finalAnswer('ok')]);
      final (conversationId, userMessageId) = await harness.seedUser('q1');
      final session = harness.runtime.startTurn(
        conversationId: conversationId,
        userMessageId: userMessageId,
      );
      expect(session.diagnosticId, isNotNull);
      expect(
        session.diagnosticId,
        matches(TraceContext.correlationIdPattern),
      );

      final result = await session.result;
      expect(result, isA<AgentTurnSuccess>());
      expect(session.diagnosticId, isNotNull);
    });

    test('two turns never share a diagnostic id', () async {
      final harness = _Harness(
        scripts: <_Script>[_finalAnswer('ok'), _finalAnswer('ok')],
      );
      final (cid1, mid1) = await harness.seedUser('q1');
      final (cid2, mid2) = await harness.seedUser('q2');
      final first = harness.runtime.startTurn(
        conversationId: cid1,
        userMessageId: mid1,
      );
      final second = harness.runtime.startTurn(
        conversationId: cid2,
        userMessageId: mid2,
      );
      expect(second.diagnosticId, isNot(first.diagnosticId));
      expect(await first.result, isA<AgentTurnSuccess>());
      expect(await second.result, isA<AgentTurnSuccess>());
    });

    test('provider rounds are events of the same Agent trace', () async {
      final sink = _MemoryLogSink();
      AppLogger.setSink(sink);
      const state = _TestContinuationState('s');
      final harness = _Harness(scripts: <_Script>[
        _toolRound(<AgentProviderFunctionCall>[_call('call-1')], state),
        _finalAnswer('done'),
      ]);
      final (conversationId, userMessageId) = await harness.seedUser(
        'question',
      );
      final session = harness.runtime.startTurn(
        conversationId: conversationId,
        userMessageId: userMessageId,
      );
      final result = await session.result;
      await AppLogger.flush();

      expect(result, isA<AgentTurnSuccess>());
      final starts = sink.records
          .where((r) => r.data['stage'] == 'provider_round_started')
          .toList();
      final completes = sink.records
          .where((r) => r.data['stage'] == 'provider_round_completed')
          .toList();
      expect(starts, hasLength(2));
      expect(completes, hasLength(2));
      expect(completes.map((r) => r.data['providerRound']), <Object?>[1, 2]);
      expect(completes.every((r) => r.data['status'] == 'success'), isTrue);

      // Provider rounds must not create their own trace ids.
      final traces = sink.records
          .where((r) => r.traceId != null)
          .map((r) => r.traceId)
          .toSet();
      expect(traces, hasLength(1));
      final correlations = sink.records
          .where((r) => r.correlationId != null)
          .map((r) => r.correlationId)
          .toSet();
      expect(correlations, <Object?>{session.diagnosticId});
    });

    test('tool calls log name, bounded callId, duration and status only',
        () async {
      final sink = _MemoryLogSink();
      AppLogger.setSink(sink);
      const state = _TestContinuationState('s');
      final harness = _Harness(scripts: <_Script>[
        _toolRound(<AgentProviderFunctionCall>[
          _call(
            'call-arg-1',
            name: 'list_question_banks',
            arguments: '{"secret":"arg-payload"}',
          ),
        ], state),
        _finalAnswer('done'),
      ]);
      harness.dispatcher.output =
          '{"ok":true,"result":{"secret":"result-payload"}}';
      final (conversationId, userMessageId) = await harness.seedUser(
        'question',
      );
      await harness.runtime
          .startTurn(
            conversationId: conversationId,
            userMessageId: userMessageId,
          )
          .result;
      await AppLogger.flush();

      final completed = sink.records
          .where((r) => r.data['stage'] == 'tool_call_completed')
          .toList();
      expect(completed, hasLength(1));
      final record = completed.single;
      expect(record.data['toolName'], 'list_question_banks');
      expect(record.data['callId'], 'call-arg-1');
      expect(record.data['status'], 'success');
      expect(record.data['durationMs'], isA<int>());
      final encoded = record.toJson().toString();
      expect(encoded, isNot(contains('arg-payload')));
      expect(encoded, isNot(contains('result-payload')));
      expect(encoded, isNot(contains('"secret"')));
    });

    test(
        'tool-round overflow logs tool_phase_closed with reason and bounds execution',
        () async {
      final sink = _MemoryLogSink();
      AppLogger.setSink(sink);
      const state = _TestContinuationState('s');
      final harness = _Harness(scripts: <_Script>[
        _toolRound(<AgentProviderFunctionCall>[_call('call-1')], state),
        _toolRound(<AgentProviderFunctionCall>[_call('call-2')], state),
        _toolRound(<AgentProviderFunctionCall>[_call('call-3')], state),
        _toolRound(<AgentProviderFunctionCall>[_call('call-4')], state),
        _finalAnswer('Finished safely after 4 tool rounds'),
      ]);
      final (conversationId, userMessageId) = await harness.seedUser(
        'question',
      );
      final session = harness.runtime.startTurn(
        conversationId: conversationId,
        userMessageId: userMessageId,
      );
      final result = await session.result;
      await AppLogger.flush();

      expect(result, isA<AgentTurnSuccess>());
      expect(harness.dispatcher.calls, hasLength(4));
      final closed = sink.records.firstWhere(
        (r) => r.data['stage'] == 'tool_phase_closed',
      );
      expect(closed.data['reason'], 'tool_round_limit_exceeded');
      expect(closed.data['toolRoundsUsed'], 4);
    });

    test(
        'Case H: OBS records functionCallCount per provider round and preserves privacy',
        () async {
      final sink = _MemoryLogSink();
      AppLogger.setSink(sink);
      final round1Calls = List<AgentProviderFunctionCall>.generate(
        3,
        (index) => _call(
          'call-r1-$index',
          arguments: '{"sensitive_arg":"secret_123"}',
        ),
      );
      final round2Calls = List<AgentProviderFunctionCall>.generate(
        6,
        (index) => _call(
          'call-r2-$index',
          arguments: '{"sensitive_arg":"secret_456"}',
        ),
      );
      final harness = _Harness(
        scripts: <_Script>[
          _toolRound(round1Calls, const _TestContinuationState('s1')),
          _toolRound(round2Calls, const _TestContinuationState('s2')),
          _finalAnswer('Done with privacy intact'),
        ],
      );
      final (conversationId, userMessageId) = await harness.seedUser(
        'user private question content',
      );
      final session = harness.runtime.startTurn(
        conversationId: conversationId,
        userMessageId: userMessageId,
      );
      final result = await session.result;
      await AppLogger.flush();

      expect(result, isA<AgentTurnSuccess>());

      final completedEvents = sink.records
          .where((r) => r.data['stage'] == 'provider_round_completed')
          .toList();
      expect(completedEvents, hasLength(3));
      expect(completedEvents[0].data['functionCallCount'], 3);
      expect(completedEvents[1].data['functionCallCount'], 6);
      expect(completedEvents[2].data['functionCallCount'], 0);

      // Verify privacy invariants across all logs: no arguments, prompt, question/user content, raw payloads
      for (final record in sink.records) {
        final serialized = jsonEncode(record.toJson());
        expect(serialized, isNot(contains('secret_123')));
        expect(serialized, isNot(contains('secret_456')));
        expect(serialized, isNot(contains('user private question content')));
      }
    });

    test('fallback stays on the same trace with one safe event', () async {
      final sink = _MemoryLogSink();
      AppLogger.setSink(sink);
      final harness = _Harness(
        fallbackProfileId: 'profile-fallback',
        scripts: <_Script>[
          (request, token) async* {
            throw const AgentProviderException(
              AgentProviderFailure.rateLimited,
            );
          },
        ],
        fallbackScripts: <_Script>[_finalAnswer('Fallback Answer')],
      );
      final (conversationId, userMessageId) = await harness.seedUser(
        'question',
      );
      final session = harness.runtime.startTurn(
        conversationId: conversationId,
        userMessageId: userMessageId,
      );
      final result = await session.result;
      await AppLogger.flush();

      expect(result, isA<AgentTurnSuccess>());
      expect(harness.fallbackProvider.callCount, 1);
      final fallbackRecords = sink.records
          .where((r) => r.data['stage'] == 'fallback_attempted')
          .toList();
      expect(fallbackRecords, hasLength(1));
      final fallback = fallbackRecords.single;
      expect(fallback.data['fallbackReason'], 'rateLimited');
      expect(fallback.correlationId, session.diagnosticId);

      final traces = sink.records
          .where((r) => r.traceId != null)
          .map((r) => r.traceId)
          .toSet();
      expect(traces, hasLength(1));
      final messages = await harness.messagesOf(conversationId);
      expect(messages.where(_isAssistant), hasLength(1));
    });

    test('cancellation and timeout produce structured terminal events',
        () async {
      final sink = _MemoryLogSink();
      AppLogger.setSink(sink);
      final harness = _Harness(
        scripts: <_Script>[
          (request, token) async* {
            yield AgentProviderTextDelta('partial');
            await token.whenCancelled;
            throw const AgentProviderException(
              AgentProviderFailure.cancelled,
            );
          },
        ],
      );
      final (conversationId, userMessageId) = await harness.seedUser(
        'question',
      );
      final session = harness.runtime.startTurn(
        conversationId: conversationId,
        userMessageId: userMessageId,
      );
      session.events.listen((_) {});
      await Future<void>.delayed(Duration.zero);
      session.cancel();
      final result = await session.result;
      await AppLogger.flush();

      expect(_failureOf(result), AgentTurnFailure.cancelled);
      final cancelled = sink.records.lastWhere(
        (r) => r.data['stage'] == 'turn_cancelled',
      );
      expect(cancelled.data['failure'], 'cancelled');
      expect(cancelled.correlationId, session.diagnosticId);

      final timeoutSink = _MemoryLogSink();
      AppLogger.setSink(timeoutSink);
      final timeoutHarness = _Harness(
        limits: const AgentRuntimeLimits(
          turnTimeout: Duration(milliseconds: 250),
        ),
        scripts: <_Script>[
          (request, token) async* {
            await token.whenCancelled;
            throw const AgentProviderException(
              AgentProviderFailure.cancelled,
            );
          },
        ],
      );
      final (cid2, mid2) = await timeoutHarness.seedUser('question');
      final timeoutResult = await timeoutHarness.runtime
          .startTurn(conversationId: cid2, userMessageId: mid2)
          .result;
      await AppLogger.flush();

      expect(_failureOf(timeoutResult), AgentTurnFailure.timeout);
      final timedOut = timeoutSink.records.lastWhere(
        (r) => r.data['stage'] == 'turn_timeout',
      );
      expect(timedOut.data['failure'], 'timeout');
    });

    test('StudyPlan staging logs outcome only without preview content',
        () async {
      final sink = _MemoryLogSink();
      AppLogger.setSink(sink);
      final harness = _Harness(
        wireStudyPlan: true,
        scripts: <_Script>[
          _toolRound(
            <AgentProviderFunctionCall>[_studyPlanCall('sp-1')],
            const _TestContinuationState('s'),
          ),
          _finalAnswer('done'),
        ],
      );
      final (conversationId, userMessageId) = await harness.seedUser(
        'question',
      );
      await harness.runtime
          .startTurn(
            conversationId: conversationId,
            userMessageId: userMessageId,
          )
          .result;
      await AppLogger.flush();

      final staged = sink.records
          .where((r) => r.data['stage'] == 'study_plan_draft_staged')
          .toList();
      expect(staged, hasLength(1));
      final record = staged.single;
      expect(record.data['studyPlanOutcome'], isA<String>());
      final encoded = record.toJson().toString();
      expect(encoded, isNot(contains('Math')));
      expect(encoded, isNot(contains('daily_target')));
    });

    test('Agent retrieval creates a RAG child trace with structural counts',
        () async {
      final sink = _MemoryLogSink();
      AppLogger.setSink(sink);
      const state = _TestContinuationState('rag');
      const retrievalBody = 'retrieval content that must never be logged';
      final harness = _Harness(
        wireRetrieval: true,
        scripts: <_Script>[
          _toolRound(<AgentProviderFunctionCall>[
            _call(
              'rag-1',
              name: AgentRetrievalToolCatalog.toolName,
              arguments: '{"query":"function","file_ids":["file-1"],"limit":3}',
            ),
          ], state),
          _finalAnswer('done'),
        ],
      );
      harness.retrievalIndex.hits = <RetrievalHit>[
        _runtimeHit(retrievalBody),
        _runtimeHit(retrievalBody),
      ];
      final (conversationId, userMessageId) = await harness.seedUser(
        'question',
        fileIds: const <String>['file-1'],
      );
      final session = harness.runtime.startTurnWithRetrieval(
        conversationId: conversationId,
        userMessageId: userMessageId,
        approval: RetrievalEgressApproval(const <String>['file-1']),
      );
      final result = await session.result;
      await AppLogger.flush();

      expect(result, isA<AgentTurnSuccess>());
      final retrievalRecords = sink.records
          .where((r) => r.data['stage'] == 'retrieval_completed')
          .toList();
      expect(retrievalRecords, hasLength(1));
      final record = retrievalRecords.single;
      expect(record.operationKind, TraceOperationKind.ragRetrieval);
      expect(record.correlationId, session.diagnosticId);
      expect(record.parentTraceId, isNotNull);
      expect(record.traceId, isNot(record.parentTraceId));
      final turnStarted = sink.records.firstWhere(
        (r) => r.data['stage'] == 'turn_started',
      );
      expect(record.parentTraceId, turnStarted.traceId);
      expect(record.data['requestedFileCount'], 1);
      expect(record.data['effectiveFileCount'], 1);
      expect(record.data['limit'], 3);
      expect(record.data['hitCount'], 2);
      expect(record.data['issueCount'], 0);
      expect(record.data['status'], 'success');
      expect(record.data['durationMs'], isA<int>());

      final encoded = record.toJson().toString();
      expect(encoded, isNot(contains('function')));
      expect(encoded, isNot(contains(retrievalBody)));
    });

    test('pre-run rejected sessions carry no diagnostic id', () async {
      final harness = _Harness(scripts: <_Script>[_finalAnswer('ok')]);
      final (conversationId, userMessageId) = await harness.seedUser(
        'question',
      );
      final first = harness.runtime.startTurn(
        conversationId: conversationId,
        userMessageId: userMessageId,
      );
      final rejected = harness.runtime.startTurn(
        conversationId: conversationId,
        userMessageId: userMessageId,
      );

      expect(rejected.diagnosticId, isNull);
      expect(
        _failureOf(await rejected.result),
        AgentTurnFailure.alreadyRunning,
      );
      expect(await first.result, isA<AgentTurnSuccess>());
    });

    test('malformed provider tool identity is normalized before logging',
        () async {
      final sink = _MemoryLogSink();
      AppLogger.setSink(sink);
      const state = _TestContinuationState('s');
      const sentinel = 'SENTINEL-TOOL-SECRET';
      final harness = _Harness(scripts: <_Script>[
        _toolRound(<AgentProviderFunctionCall>[
          _call(
            'call-$sentinel-!@#',
            name: 'evil_tool_$sentinel',
          ),
        ], state),
        _finalAnswer('done'),
      ]);
      final (conversationId, userMessageId) = await harness.seedUser(
        'question',
      );
      final result = await harness.runtime
          .startTurn(
            conversationId: conversationId,
            userMessageId: userMessageId,
          )
          .result;
      await AppLogger.flush();

      expect(result, isA<AgentTurnSuccess>());
      final completed = sink.records
          .where((r) => r.data['stage'] == 'tool_call_completed')
          .toList();
      expect(completed, hasLength(1));
      expect(completed.single.data['toolName'], 'unknown_tool');
      expect(completed.single.data['callId'], 'invalid_call_id');
      final encoded =
          sink.records.map((record) => record.toJson().toString()).join('\n');
      expect(encoded, isNot(contains(sentinel)));
      expect(encoded, isNot(contains('evil_tool_')));
    });

    test('malformed tool identity never reaches the diagnostic summary',
        () async {
      final sink = _MemoryLogSink();
      AppLogger.setSink(sink);
      const state = _TestContinuationState('s');
      const sentinel = 'SENTINEL-SUMMARY-SECRET';
      final harness = _Harness(scripts: <_Script>[
        for (var round = 0; round < 4; round++)
          _toolRound(<AgentProviderFunctionCall>[
            _call(
              'call-$sentinel-$round-!',
              name: 'evil_tool_${sentinel}_$round',
            ),
          ], state),
        _finalAnswer('Safe prose answer'),
      ]);
      final (conversationId, userMessageId) = await harness.seedUser(
        'question',
      );
      final session = harness.runtime.startTurn(
        conversationId: conversationId,
        userMessageId: userMessageId,
      );
      final result = await session.result;
      await AppLogger.flush();

      expect(result, isA<AgentTurnSuccess>());
      final toolRecords = sink.records
          .where((r) =>
              r.data['stage'] == 'tool_call_started' ||
              r.data['stage'] == 'tool_call_completed')
          .toList();
      expect(toolRecords, hasLength(8)); // 4 started + 4 completed
      for (final r in toolRecords) {
        expect(r.data['toolName'], 'unknown_tool');
        expect(r.data['callId'], 'invalid_call_id');
      }
      final encoded =
          sink.records.map((record) => record.toJson().toString()).join('\n');
      expect(encoded, isNot(contains(sentinel)));
      expect(encoded, isNot(contains('evil_tool_')));
    });
  });
}

typedef _Call = AgentProviderFunctionCall;

void _expectRoundTerminals(_MemoryLogSink sink, int count) {
  final starts = sink.records
      .where((r) => r.data['stage'] == 'provider_round_started')
      .toList();
  final terminals = sink.records
      .where((r) => r.data['stage'] == 'provider_round_completed')
      .toList();
  expect(starts, hasLength(count));
  expect(terminals, hasLength(count));
  for (var index = 0; index < count; index++) {
    expect(starts[index].data['providerRound'], index + 1);
    expect(terminals[index].data['providerRound'], index + 1);
    expect(terminals[index].traceId, starts[index].traceId);
    expect(terminals[index].correlationId, starts[index].correlationId);
    expect(sink.records.indexOf(terminals[index]),
        greaterThan(sink.records.indexOf(starts[index])));
    if (index + 1 < count) {
      expect(sink.records.indexOf(starts[index + 1]),
          greaterThan(sink.records.indexOf(terminals[index])));
    }
  }
}

final class _Harness {
  _Harness({
    List<_Script> scripts = const <_Script>[],
    String? fallbackProfileId,
    List<_Script> fallbackScripts = const <_Script>[],
    AgentProviderCapabilities? capabilities,
    AgentProviderCapabilities? fallbackCapabilities,
    AgentProviderFactory? primaryProviderFactory,
    AgentFileHistoryAdmission? admitFileHistory,
    ConversationRepositoryPort? conversationOverride,
    AgentConfigStorePort? configOverride,
    AgentRuntimeLimits? limits,
    bool webEnabled = false,
    bool wireProposal = false,
    bool wireStudyPlan = false,
    bool wireRetrieval = false,
    RetrievalService? retrievalOverride,
    AgentStudyToolDispatcher? studyOverride,
    AgentSurface? agentSurface,
    bool enableBoundedReadContinuation = false,
    double temperature = 1.0,
    AgentReasoningEffort reasoningEffort = AgentReasoningEffort.high,
  })  : repository = _FakeConversationRepository(),
        configStore = _FakeConfigStore(
          encoded: AgentConfigCodec().encode(
            AgentConfig(
              providerKind: AgentProviderKind.deepSeekResponses,
              mainProfileId: 'profile-a',
              fallbackProfileId: fallbackProfileId,
              webEnabled: webEnabled,
              temperature: temperature,
              reasoningEffort: reasoningEffort,
            ),
          ),
        ),
        profileResolver = _FakeProfileResolver(
          profile: AgentProviderProfile(
            profileId: 'profile-a',
            apiKey: 'test-key',
            baseUrl: 'https://example.test/v1',
            modelName: 'deepseek-v4-flash',
          ),
          fallbackProfile: fallbackProfileId == null
              ? null
              : AgentProviderProfile(
                  profileId: fallbackProfileId,
                  apiKey: 'fallback-key',
                  baseUrl: 'https://example.test/v1',
                  modelName: 'deepseek-v4-flash',
                ),
        ) {
    conversationService = ConversationService(
      repository: conversationOverride ?? repository,
      conversationIdFactory: () => 'conversation-${++_conversationSequence}',
      messageIdFactory: () => 'message-${++_messageSequence}',
      clock: () => DateTime.utc(2026, 8, 10, 12),
    );
    provider = _ScriptedProvider(
      scripts,
      capabilities: capabilities ??
          const AgentProviderCapabilities(
            functionTools: true,
            nativeWebSearch: true,
          ),
    );
    fallbackProvider = _ScriptedProvider(
      fallbackScripts,
      capabilities: fallbackCapabilities ??
          const AgentProviderCapabilities(
            functionTools: true,
            nativeWebSearch: true,
          ),
    );
    dispatcher = _FakeDispatcher();
    proposalPersistence = _FakeAgentWritePersistence();
    proposalService =
        wireProposal ? AgentWriteProposalService(proposalPersistence) : null;
    proposalDispatcher = wireProposal
        ? AgentWriteProposalToolDispatcher(
            persistence: proposalPersistence,
            proposalService: proposalService!,
          )
        : null;
    studyPlanPlanning = _StudyPlanPlanningPort();
    studyPlanDraftService = StudyPlanDraftService(
      planningPort: studyPlanPlanning,
      draftIdFactory: () => 'draft-${++_draftSequence}',
      clock: () => DateTime.utc(2026, 8, 10, 12),
    );
    studyPlanDispatcher = wireStudyPlan
        ? AgentStudyPlanToolDispatcher(draftService: studyPlanDraftService)
        : null;
    retrievalScope = _RuntimeRetrievalScope();
    retrievalIndex = _RuntimeRetrievalIndex();
    retrievalDispatcher = wireRetrieval
        ? AgentRetrievalToolDispatcher(
            retrieval: retrievalOverride ??
                RetrievalService(
                    scopeResolver: retrievalScope,
                    artifactSource: _RuntimeRetrievalSource(),
                    index: retrievalIndex,
                    chunker: const DeterministicSourceChunker()))
        : null;
    runtime = ShirohaAgentRuntime(
      conversationService: conversationService,
      configResolver: AgentRuntimeConfigResolver(
        configStore: configOverride ?? configStore,
        admitFileHistory: admitFileHistory,
        profileResolver: profileResolver,
      ),
      providerFactory: (resolved) {
        if (resolved.profile.profileId == fallbackProfileId) {
          return fallbackProvider;
        }
        return primaryProviderFactory?.call(resolved) ?? provider;
      },
      agentSurface: agentSurface,
      enableBoundedReadContinuation: enableBoundedReadContinuation,
      toolDispatcher: agentSurface == null ? studyOverride ?? dispatcher : null,
      proposalDispatcher: agentSurface == null ? proposalDispatcher : null,
      studyPlanDispatcher: agentSurface == null ? studyPlanDispatcher : null,
      retrievalDispatcher: agentSurface == null ? retrievalDispatcher : null,
      limits: limits ?? const AgentRuntimeLimits(),
    );
  }

  final _FakeConversationRepository repository;
  final _FakeConfigStore configStore;
  final _FakeProfileResolver profileResolver;
  late final ConversationService conversationService;
  late final _ScriptedProvider provider;
  late final _ScriptedProvider fallbackProvider;
  late final _FakeDispatcher dispatcher;
  late final _FakeAgentWritePersistence proposalPersistence;
  late final AgentWriteProposalService? proposalService;
  late final AgentWriteProposalToolDispatcher? proposalDispatcher;
  late final _StudyPlanPlanningPort studyPlanPlanning;
  late final StudyPlanDraftService studyPlanDraftService;
  late final AgentStudyPlanToolDispatcher? studyPlanDispatcher;
  late final _RuntimeRetrievalScope retrievalScope;
  late final _RuntimeRetrievalIndex retrievalIndex;
  late final AgentRetrievalToolDispatcher? retrievalDispatcher;
  late final ShirohaAgentRuntime runtime;
  var _conversationSequence = 0;
  var _messageSequence = 0;
  var _draftSequence = 0;

  Future<(String, String)> seedUser(
    String content, {
    ConversationScope? scope,
    List<String> fileIds = const <String>[],
  }) async {
    final result = await conversationService.startWithUserMessage(
      scope: scope ?? ConversationScope.global(),
      content: content,
      fileIds: fileIds,
    );
    return (
      result.conversation.conversationId,
      result.messages.single.messageId,
    );
  }

  Future<(String, String)> seedThread(
    List<String> contents, {
    ConversationScope? scope,
  }) async {
    final (conversationId, _) = await seedUser(contents.first, scope: scope);
    for (final content in contents.skip(1)) {
      await appendUser(conversationId, content);
    }
    final slice = await conversationService.loadConversation(
      conversationId: conversationId,
      limit: 100,
    );
    return (conversationId, slice.messages.last.messageId);
  }

  Future<void> appendUser(String conversationId, String content) async {
    await conversationService.appendUserMessage(
      conversationId: conversationId,
      content: content,
    );
  }

  Future<void> appendAssistant(String conversationId, String content) async {
    await conversationService.appendAssistantMessage(
      conversationId: conversationId,
      content: content,
    );
  }

  Future<List<ConversationMessage>> messagesOf(String conversationId) async {
    final slice = await conversationService.loadConversation(
      conversationId: conversationId,
      limit: 100,
    );
    return slice.messages;
  }
}

final class _FakeConfigStore implements AgentConfigStorePort {
  _FakeConfigStore({this.encoded});

  String? encoded;

  @override
  Future<String?> readAgentConfig() async => encoded;

  @override
  Future<void> writeAgentConfig(String encodedConfig) async {
    encoded = encodedConfig;
  }
}

final class _FakeProfileResolver implements AgentProviderProfileResolverPort {
  _FakeProfileResolver({
    AgentProviderProfile? profile,
    this.fallbackProfile,
  }) : profile = profile ??
            AgentProviderProfile(
              profileId: 'profile-a',
              apiKey: 'test-key',
              baseUrl: 'https://example.test/v1',
              modelName: 'deepseek-v4-flash',
            );

  AgentProviderProfile? profile;
  AgentProviderProfile? fallbackProfile;
  Future<void> Function()? beforeMainRead;

  @override
  Future<AgentProviderProfile?> resolveMainProfile(String profileId) async {
    if (profile?.profileId == profileId) {
      await beforeMainRead?.call();
      return profile;
    }
    if (fallbackProfile?.profileId == profileId) return fallbackProfile;
    return null;
  }
}

final class _AppendOutcome {
  const _AppendOutcome({this.failure, this.persistRow = true});

  final ConversationFailure? failure;
  final bool persistRow;
}

final class _FakeConversationRepository implements ConversationRepositoryPort {
  final Map<String, Conversation> _conversations = <String, Conversation>{};
  final Map<String, List<ConversationMessage>> _messagesByConversation =
      <String, List<ConversationMessage>>{};
  final Map<String, List<ConversationFileRef>> _filesByConversation =
      <String, List<ConversationFileRef>>{};
  final List<_AppendOutcome> appendOutcomes = <_AppendOutcome>[];
  ConversationFailure? loadFailure;
  Future<void> Function()? beforeAssistantAppend;
  int appendCalls = 0;
  int createCalls = 0;
  int deleteCalls = 0;
  int loadCalls = 0;

  @override
  Future<ConversationThreadSlice> createWithFirstMessage({
    required Conversation conversation,
    required ConversationMessage firstMessage,
    required List<String> fileIds,
    required DateTime attachedAt,
  }) async {
    createCalls++;
    _conversations[conversation.conversationId] = conversation;
    _messagesByConversation[conversation.conversationId] =
        <ConversationMessage>[firstMessage];
    final files = <ConversationFileRef>[
      for (final fileId in fileIds)
        ConversationFileRef(
            fileId: fileId,
            displayName: '$fileId.txt',
            mimeType: 'text/plain',
            sizeBytes: 1)
    ];
    _filesByConversation[conversation.conversationId] = files;
    return ConversationThreadSlice(
      conversation: conversation,
      messages: <ConversationMessage>[firstMessage],
      files: files,
      hasMoreBefore: false,
      nextBeforeSequence: null,
    );
  }

  @override
  Future<AppendMessageResult> appendMessage({
    required String conversationId,
    required String messageId,
    required ConversationMessageRole role,
    required String content,
    required DateTime createdAt,
  }) async {
    appendCalls++;
    if (role == ConversationMessageRole.assistant) {
      await beforeAssistantAppend?.call();
    }
    final current = _conversations[conversationId];
    if (current == null) {
      throw const ConversationException(
        ConversationFailure.conversationNotFound,
      );
    }
    if (current.scope.isUnavailableLearningSpace) {
      throw const ConversationException(ConversationFailure.scopeUnavailable);
    }
    final outcome = appendOutcomes.isEmpty
        ? const _AppendOutcome()
        : appendOutcomes.removeAt(0);
    final messages = _messagesByConversation[conversationId]!;
    final sequence = messages.isEmpty ? 1 : messages.last.sequence + 1;
    final message = ConversationMessage(
      messageId: messageId,
      conversationId: conversationId,
      sequence: sequence,
      role: role,
      content: content,
      createdAt: createdAt,
    );
    if (outcome.failure != null) {
      if (outcome.persistRow) messages.add(message);
      throw ConversationException(outcome.failure!);
    }
    messages.add(message);
    return AppendMessageResult(conversation: current, message: message);
  }

  @override
  Future<ConversationThreadSlice> loadConversation({
    required String conversationId,
    required int limit,
    int? beforeSequence,
  }) async {
    loadCalls++;
    final failure = loadFailure;
    if (failure != null) {
      loadFailure = null;
      throw ConversationException(failure);
    }
    final current = _conversations[conversationId];
    if (current == null) {
      throw const ConversationException(
        ConversationFailure.conversationNotFound,
      );
    }
    var messages = _messagesByConversation[conversationId]!;
    if (beforeSequence != null) {
      messages = messages
          .where((message) => message.sequence < beforeSequence)
          .toList();
    }
    final hasMoreBefore = messages.length > limit;
    final selected = messages.length <= limit
        ? messages
        : messages.sublist(messages.length - limit);
    return ConversationThreadSlice(
      conversation: current,
      messages: List<ConversationMessage>.unmodifiable(selected),
      files:
          _filesByConversation[conversationId] ?? const <ConversationFileRef>[],
      hasMoreBefore: hasMoreBefore,
      nextBeforeSequence: hasMoreBefore ? selected.first.sequence : null,
    );
  }

  @override
  Future<void> deleteConversation(String conversationId) async {
    deleteCalls++;
    _conversations.remove(conversationId);
    _messagesByConversation.remove(conversationId);
    _filesByConversation.remove(conversationId);
  }

  void setScopeUnavailable(String conversationId) {
    final current = _conversations[conversationId]!;
    _conversations[conversationId] = Conversation(
      conversationId: current.conversationId,
      scope: ConversationScope.unavailableLearningSpace(),
      title: current.title,
      createdAt: current.createdAt,
      updatedAt: current.updatedAt,
    );
  }

  @override
  Future<AppendFileResult> attachFile({
    required String conversationId,
    required String fileId,
    required DateTime attachedAt,
  }) {
    throw UnimplementedError();
  }

  @override
  Future<DetachFileResult> detachFile({
    required String conversationId,
    required String fileId,
    required DateTime detachedAt,
  }) {
    throw UnimplementedError();
  }

  @override
  Future<MoveConversationResult> moveConversation({
    required String conversationId,
    required ConversationScope targetScope,
    required DateTime movedAt,
  }) async {
    final current = _conversations[conversationId];
    if (current == null) {
      throw const ConversationException(
        ConversationFailure.conversationNotFound,
      );
    }
    if (targetScope.isUnavailableLearningSpace) {
      throw const ConversationException(ConversationFailure.scopeUnavailable);
    }
    if (current.scope == targetScope) {
      return MoveConversationResult(conversation: current, moved: false);
    }
    final updated = current.withScope(
      scope: targetScope,
      updatedAt: movedAt,
    );
    _conversations[conversationId] = updated;
    return MoveConversationResult(conversation: updated, moved: true);
  }

  @override
  Future<List<ConversationFileRef>> listAttachableFiles({
    required int limit,
  }) async {
    return const <ConversationFileRef>[];
  }

  @override
  Future<List<Conversation>> listRecentConversations({
    required int limit,
  }) async {
    return _conversations.values.toList(growable: false);
  }

  @override
  Future<List<Conversation>> listConversationsForProject({
    required String projectId,
    required int limit,
  }) async {
    return _conversations.values
        .where((conversation) => conversation.scope.projectId == projectId)
        .toList(growable: false);
  }
}

final class _ScriptedProvider implements AgentProviderPort {
  _ScriptedProvider(this._scripts, {required this.capabilities});

  final List<_Script> _scripts;

  @override
  final AgentProviderCapabilities capabilities;

  int callCount = 0;
  final List<AgentProviderRequest> requests = <AgentProviderRequest>[];
  AgentCancellationToken? lastToken;

  @override
  Stream<AgentProviderEvent> stream(
    AgentProviderRequest request,
    AgentCancellationToken cancellationToken,
  ) {
    requests.add(request);
    lastToken = cancellationToken;
    final index = callCount++;
    if (index >= _scripts.length) {
      throw const AgentProviderException(AgentProviderFailure.internalError);
    }
    return _scripts[index](request, cancellationToken);
  }
}

final class _FakeDispatcher implements AgentStudyToolDispatcher {
  final List<(String, String)> calls = <(String, String)>[];
  String output = '{"ok":true,"result":{"value":1}}';
  Object? throwable;
  Object? projectionThrowable;
  CapabilityFailure? executionFailure;
  CapabilityFailure? releaseFailure;
  Future<void> Function(String toolName)? onDispatch;
  static const _id =
      CapabilityId<(String, String), String>('runtime_fixture_read');

  @override
  Future<AgentToolDispatchResult> dispatchWithReceipt(
      String toolName, String argumentsJson,
      {CapabilityContext? context}) async {
    if (projectionThrowable case final error?) throw error;
    final executor = CapabilityExecutor(ApplicationCapabilityRegistry([
      CapabilityDefinition<(String, String), String>(
          id: _id,
          permission: CapabilityPermission.read,
          permittedEffects: const [CapabilityEffect.none],
          semantics: CapabilityExecutionSemantics.repeatableRead,
          handler: CapabilityHandler<(String, String), String>(
              (input, _, evidence) async {
            calls.add(input);
            await onDispatch?.call(input.$1);
            // This fixture has no mutation port: its configured service failure
            // has explicit zero-effect evidence, independent of its JSON output.
            if (throwable != null) {
              return CapabilityEvidence.zeroEffectFailure(
                  CapabilityFailure.internalError);
            }
            if (executionFailure case final failure?) {
              return CapabilityEvidence(
                  status: CapabilityExecutionStatus.outcomeUnknown,
                  effect: null,
                  failure: failure);
            }
            return CapabilityEvidence.completed(output, CapabilityEffect.none);
          })),
    ]));
    final trusted =
        context ?? studyCapabilityContext(CapabilityPrincipal.builtInAgent);
    var result = await executor.execute(
        _id,
        (toolName, argumentsJson),
        CapabilityContext(
            principal: trusted.principal,
            capabilities: const [_id],
            permissions: trusted.permissions,
            scope: trusted.scope,
            authorizedScope: trusted.authorizedScope,
            cancellationSignal: trusted.cancellationSignal,
            isCancelled: trusted.isCancelled,
            deadline: trusted.deadline,
            budgetAllowed: trusted.budgetAllowed,
            sourceConversationId: trusted.sourceConversationId,
            sourceMessageId: trusted.sourceMessageId,
            turnRequestId: trusted.turnRequestId,
            providerProfileId: trusted.providerProfileId));
    if (releaseFailure case final failure?) {
      result = result.withReleaseFailure(failure);
    }
    return AgentToolDispatchResult(
        json: result.output ??
            '{"ok":false,"error":{"code":"internal_error","message":"An internal error occurred.","retryable":false}}',
        receipt: result.receipt);
  }

  @override
  Future<String> dispatch(String toolName, String argumentsJson) async =>
      (await dispatchWithReceipt(toolName, argumentsJson)).json;
}

final class _RuntimeRetrievalScope implements RetrievalScopeResolverPort {
  int calls = 0;
  int? stallOnCall;
  final stalled = Completer<void>();
  Future<List<String>> Function(String)? projectFiles;
  Object? throwable;

  @override
  Future<List<String>> resolveFileIds(RetrievalScopeRequest scope) async {
    calls++;
    if (calls == stallOnCall) {
      stalled.complete();
      return Completer<List<String>>().future;
    }
    final error = throwable;
    if (error != null) throw error;
    return switch (scope) {
      RetrievalFilesScope(:final fileIds) => fileIds,
      RetrievalProjectScope(:final projectId) when projectFiles != null =>
        await projectFiles!(projectId),
      _ => const <String>['file-1'],
    };
  }
}

final class _RuntimeRetrievalSource implements RetrievalArtifactSourcePort {
  final identity = RetrievalArtifactSnapshot(
      fileId: 'file-1',
      artifactId: 'artifact-1',
      revision: 1,
      payloadDigest: 'a' * 64,
      displayLabel: 'file-1.txt');

  @override
  Future<
      ({
        String? displayLabel,
        RetrievalArtifactSnapshot identity,
        SourceDocument sourceDocument
      })> loadCurrent(String fileId) async => (
        identity: identity,
        displayLabel: 'file-1.txt',
        sourceDocument: SourceDocument(sourceId: 'artifact-1', parts: [
          SourceContentPart(
              sourceRef: SourceRef.document(sourceId: 'artifact-1'),
              content: RichContent(nodes: const [TextNode('function')]))
        ])
      );

  @override
  Future<RetrievalArtifactSnapshot?> readCurrentIdentity(String fileId) async =>
      identity;
}

final class _RuntimeRetrievalIndex
    implements RetrievalIndexPort, RetrievalIndexEvidencePort {
  Future<void> Function()? onSearch;
  int searchCalls = 0;
  RetrievalBuildEffect buildEffect = RetrievalBuildEffect.unchanged;
  List<RetrievalHit> hits = const <RetrievalHit>[];

  @override
  Future<void> ensureBuild(
      {required RetrievalArtifactSnapshot snapshot,
      required String chunkerVersion,
      required String lexicalProjectionVersion,
      required List<RetrievalChunk> chunks}) async {}

  @override
  Future<RetrievalBuildEffect> ensureBuildWithEvidence(
      {required RetrievalArtifactSnapshot snapshot,
      required String chunkerVersion,
      required String lexicalProjectionVersion,
      required List<RetrievalChunk> chunks}) async {
    await ensureBuild(
        snapshot: snapshot,
        chunkerVersion: chunkerVersion,
        lexicalProjectionVersion: lexicalProjectionVersion,
        chunks: chunks);
    return buildEffect; // Owning fixture's explicit cache transaction evidence.
  }

  @override
  Future<void> removeIndex(String fileId) async {}

  @override
  Future<void> removeIndexGeneration(
      RetrievalArtifactSnapshot snapshot) async {}

  @override
  Future<RetrievalIndexSearchResult> search(
      {required List<RetrievalArtifactSnapshot> snapshots,
      required String matchExpression,
      required int limit,
      required int maxHitBytes,
      required int maxResultBytes}) async {
    searchCalls++;
    await onSearch?.call();
    return RetrievalIndexSearchResult(
        hits: hits, sourceChangedFileIds: const <String>[]);
  }
}

RetrievalHit _runtimeHit(String content) => RetrievalHit(
      fileId: 'file-1',
      artifactId: 'artifact-1',
      revision: 1,
      sourceId: 'artifact-1',
      chunkId: 'chunk-1',
      content: content,
      contentKind: RetrievalContentKind.paragraph,
      score: 1,
      lexicalScore: 1,
      locator: 'part:0',
      partOrdinal: 0,
      windowOrdinal: 0,
      sourceRef: SourceRef.document(sourceId: 'artifact-1'),
    );

final class _FakeAgentWritePersistence implements AgentWritePersistencePort {
  _FakeAgentWritePersistence({AgentWriteAdmissionResult? admissionResult})
      : admissionResult = admissionResult ??
            AgentWriteAdmissionGranted(
              AgentWriteAdmittedTarget(
                storageId: 'a3f9c2e4-5b6d-4e7f-8a9b-0c1d2e3f4a5b',
                bankName: 'w0_a2_synthetic_bank',
                draft: _w0ContentDraft(),
              ),
            );

  AgentWriteAdmissionResult admissionResult;
  Completer<void>? admissionGate;
  final admissionRequests = <AgentWriteAdmissionRequest>[];
  final commitCalls = <AgentWriteCommitRequest>[];

  @override
  Future<AgentWriteAdmissionResult> admitStagingTarget(
    AgentWriteAdmissionRequest request,
  ) async {
    admissionRequests.add(request);
    final gate = admissionGate;
    if (gate != null) await gate.future;
    return admissionResult;
  }

  @override
  Future<void> commitApproved(AgentWriteCommitRequest request) async {
    commitCalls.add(request);
  }
}

RichContent _w0Text(String text) {
  return RichContent(nodes: <ContentNode>[TextNode(text)]);
}

QuestionDraftV2 _w0ContentDraft() {
  return QuestionDraftV2(
    questionId: 'w0_a2_content_q',
    kind: QuestionKind.shortAnswer,
    questionNumber: 1,
    stem: _w0Text('Stem.'),
    explanation: _w0Text('Explanation.'),
  );
}

final class _TestContinuationState implements AgentProviderContinuationState {
  const _TestContinuationState(this.label);

  final String label;
}

_Script _finalAnswer(String text) {
  return (request, token) async* {
    yield AgentProviderTextDelta(text);
    yield AgentProviderCompleted('response-final');
  };
}

_Script _streamingAnswer(List<String> deltas) {
  return (request, token) async* {
    for (final delta in deltas) {
      yield AgentProviderTextDelta(delta);
    }
    yield AgentProviderCompleted('response-final');
  };
}

_Script _toolRound(
  List<AgentProviderFunctionCall> calls,
  AgentProviderContinuationState state,
) {
  return (request, token) async* {
    for (final call in calls) {
      yield call;
    }
    yield AgentProviderCompleted('response-tool', continuationState: state);
  };
}

AgentProviderFunctionCall _call(
  String callId, {
  String name = 'list_question_banks',
  String arguments = '{}',
}) {
  return AgentProviderFunctionCall(
    callId: callId,
    name: name,
    argumentsJson: arguments,
  );
}

const String _proposalArgumentsJson =
    '{"target":"a3f9c2e4-5b6d-4e7f-8a9b-0c1d2e3f4a5b",'
    '"answer":{"content":{"nodes":[{"type":"text","text":"answer"}]}}}';

final class _StudyPlanPlanningPort implements StudyPlanPlanningPort {
  Completer<StudyPlanPlanningAdmission>? gate;

  @override
  Future<StudyPlanPlanningAdmission> loadPlanningContext({
    required ConversationScope sourceScope,
    required String bankName,
    required DateTime now,
  }) async {
    final gate = this.gate;
    if (gate != null) return gate.future;
    return StudyPlanPlanningAdmitted(
      StudyPlanPlanningContext(
        bankName: bankName,
        questionCount: 50,
        masteredCount: 10,
        dueCount: 15,
        weakCount: 5,
        newCount: 20,
      ),
    );
  }
}

const String _studyPlanArgumentsJson = '{"bank_name":"Math","daily_target":30}';

AgentProviderFunctionCall _studyPlanCall(String callId) {
  return AgentProviderFunctionCall(
    callId: callId,
    name: AgentStudyPlanToolCatalog.toolName,
    argumentsJson: _studyPlanArgumentsJson,
  );
}

AgentProviderFunctionCall _proposalCall(String callId) {
  return AgentProviderFunctionCall(
    callId: callId,
    name: AgentWriteProposalToolCatalog.toolName,
    argumentsJson: _proposalArgumentsJson,
  );
}

AgentTurnFailure _failureOf(AgentTurnResult result) {
  return switch (result) {
    AgentTurnFailed(:final failure) => failure,
    _ => fail('expected AgentTurnFailed, got $result'),
  };
}

bool _isAssistant(ConversationMessage message) =>
    message.role == ConversationMessageRole.assistant;

class _MemoryLogSink implements LogSink {
  final List<LogRecord> records = <LogRecord>[];

  @override
  Future<void> write(LogRecord record) async {
    records.add(record);
  }

  @override
  Future<void> flush() async {}
}
