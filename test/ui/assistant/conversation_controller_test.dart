import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:shiroha_quiz/application/agent/agent_config.dart';
import 'package:shiroha_quiz/application/agent/agent_config_service.dart';
import 'package:shiroha_quiz/application/agent/agent_provider.dart';
import 'package:shiroha_quiz/application/agent/agent_turn.dart';
import 'package:shiroha_quiz/application/conversations/conversation_repository.dart';
import 'package:shiroha_quiz/application/conversations/conversation_service.dart';
import 'package:shiroha_quiz/application/safe_write/agent_write_persistence.dart';
import 'package:shiroha_quiz/application/safe_write/agent_write_proposal.dart';
import 'package:shiroha_quiz/application/safe_write/agent_write_proposal_service.dart';
import 'package:shiroha_quiz/application/safe_write/typed_answer_command.dart';
import 'package:shiroha_quiz/core/observability/diagnostic_summary.dart';
import 'package:shiroha_quiz/domain/content/content_node.dart';
import 'package:shiroha_quiz/domain/content/rich_content.dart';
import 'package:shiroha_quiz/domain/conversations/conversation.dart';
import 'package:shiroha_quiz/domain/conversations/conversation_message.dart';
import 'package:shiroha_quiz/application/study_plan/study_plan_command_service.dart';
import 'package:shiroha_quiz/application/study_plan/study_plan_draft_service.dart';
import 'package:shiroha_quiz/application/study_plan/study_plan_ports.dart';
import 'package:shiroha_quiz/domain/question/question_draft_v2.dart';
import 'package:shiroha_quiz/domain/study_plan/active_study_plan.dart';
import 'package:shiroha_quiz/domain/study_plan/study_plan_draft.dart';
import 'package:shiroha_quiz/domain/study_plan/study_plan_values.dart';
import 'package:shiroha_quiz/ui/assistant/conversation_controller.dart';

import '../../support/in_memory_agent_profiles.dart';
import 'conversation_preflight_cases.dart';

void main() {
  registerConversationPreflightTests();

  group('unsent conversation text', () {
    late _MemoryRepository repo;
    late _ConfigStore settings;
    late _TurnHarness turn;
    late ConversationController controller;

    setUp(() async {
      repo = _MemoryRepository();
      await repo.seedConversation('A', 'seed-a');
      await repo.seedConversation('B', 'seed-b');
      settings = _ConfigStore(_ConfigStore.readyConfig, null);
      turn = _TurnHarness();
      controller =
          _controller(repo, settingsStore: settings, start: turn.start);
    });
    tearDown(() => controller.dispose());

    test(
        'a later blocked attachment target supersedes the pending history read',
        () async {
      await controller.openConversation('B');
      final attachmentGate = repo.attachGate = Completer<void>();
      final attaching = controller.toggleFile('file-b');
      expect(controller.isUpdatingAttachments, isTrue);
      expect(controller.startNew(), isTrue);
      controller.composer.text = 'my temporary draft';
      final visit = controller.selectionRevision;
      final historyGate = repo.openGate = Completer<void>();
      final older = controller.openConversation('A');
      expect(await controller.openConversation('B'), isFalse);
      final rejection = controller.errorMessage;
      expect(rejection, contains('附件更新'));
      controller.composer.text = 'latest edit to my draft';
      historyGate.complete();
      expect(await older, isFalse);
      attachmentGate.complete();
      expect(await attaching, isTrue);
      expect(controller.isDraft, isTrue);
      expect(controller.selectionRevision, visit);
      expect(controller.composer.text, 'latest edit to my draft');
      expect(controller.errorMessage, rejection);
      expect(repo.messages, hasLength(2));
    });

    test('only a successful current open swaps the latest inputs', () async {
      await controller.openConversation('B');
      controller.composer.text = 'for B';
      await controller.toggleFile('file-b');
      controller.setRetrievalApproval(true);
      await controller.openConversation('A');
      expect(controller.selectedFiles, isEmpty);
      expect(controller.retrievalApprovedForNextTurn, isFalse);
      controller.composer.text = 'for A';

      final stale = repo.openGate = Completer<void>();
      final staleOpen = controller.openConversation('B');
      controller.composer.text = 'edited while waiting';
      repo.openGate = null;
      expect(await controller.openConversation('missing'), isFalse);
      stale.complete();
      expect(await staleOpen, isFalse);
      expect(controller.composer.text, 'edited while waiting');
      expect(controller.activeThread!.conversation.conversationId, 'A');

      final gate = repo.openGate = Completer<void>();
      final opening = controller.openConversation('B');
      controller.composer.text = 'latest edit to A';
      gate.complete();
      expect(await opening, isTrue);
      expect(controller.composer.text, 'for B');
      expect(controller.selectedFiles.single.fileId, 'file-b');
      expect(controller.retrievalApprovedForNextTurn, isFalse);

      await controller.openConversation('A');
      expect(controller.composer.text, 'latest edit to A');
      final currentEdit = controller.composer.value;
      await controller.openConversation('A');
      expect(controller.composer.value, same(currentEdit));
      controller.composer.clear();
      await controller.openConversation('B');
      await controller.openConversation('A');
      expect(controller.composer.text, isEmpty);
    });

    test(
        'an unnamed draft survives failed navigation until explicitly replaced',
        () async {
      controller.composer.text = 'temporary input';
      expect(await controller.openConversation('missing'), isFalse);
      expect(controller.composer.text, 'temporary input');
      expect(controller.startNew(), isTrue);
      expect(controller.composer.text, isEmpty);
      expect(repo.messages, hasLength(2));
    });

    for (final firstSend in [false, true]) {
      test('saving preserves a later edit (first send: $firstSend)', () async {
        await controller.openConversation('B');
        controller.composer.text = 'for B';
        if (firstSend) {
          controller.startNew();
        } else {
          await controller.openConversation('A');
        }
        controller.composer.text = 'submitted';
        final gate = settings.readGate = Completer<void>();
        final sending = controller.send(controller.composer.text);
        controller.composer.text = 'next message';
        if (!firstSend) controller.composer.text = 'submitted';
        gate.complete();
        expect(await sending, isTrue);
        final id = firstSend ? 'conversation-1' : 'A';
        final laterText = firstSend ? 'next message' : 'submitted';
        expect((repo.messages.last.conversationId, repo.messages.last.content),
            (id, 'submitted'));
        expect(controller.composer.text, laterText);
        turn.complete(const AgentTurnFailed(AgentTurnFailure.cancelled));
        await _flush();
        await controller.openConversation('B');
        expect(controller.composer.text, 'for B');
        await controller.openConversation(id);
        expect(controller.composer.text, laterText);
      });
    }

    test('failed writes keep saved conversations independently editable',
        () async {
      await controller.openConversation('A');
      controller.composer.text = '  unsaved A  ';
      repo.appendThrows = true;
      expect(await controller.send(controller.composer.text), isFalse);
      expect(repo.messages, hasLength(2));
      await controller.openConversation('B');
      expect(controller.composer.text, isEmpty);
      await controller.openConversation('A');
      expect(controller.composer.text, '  unsaved A  ');
    });

    test('deletion forgets its text and cancels an older open of that ID',
        () async {
      await controller.openConversation('B');
      controller.composer.text = 'old B';
      await controller.openConversation('A');
      controller.composer.text = 'for A';
      final gate = repo.openGate = Completer<void>();
      final reopening = controller.openConversation('B');
      expect(await controller.deleteConversation('B'), isTrue);
      await repo.seedConversation('B', 'replacement-b');
      gate.complete();
      expect(await reopening, isFalse);
      expect(controller.composer.text, 'for A');
      await controller.openConversation('B');
      expect(controller.composer.text, isEmpty);
      controller.composer.text = 'new B';
      repo.deleteThrows = true;
      expect(await controller.deleteActiveConversation(), isFalse);
      expect(controller.composer.text, 'new B');
      repo.deleteThrows = false;
      expect(await controller.deleteActiveConversation(), isTrue);
      expect(controller.isDraft, isTrue);
      expect(controller.composer.text, isEmpty);
      await controller.openConversation('A');
      expect(controller.composer.text, 'for A');
    });

    test('a fresh workspace starts empty after pending operations settle',
        () async {
      await controller.openConversation('A');
      controller.composer.text = 'old A';
      await controller.openConversation('B');
      controller.composer.text = 'old B';
      final openingGate = repo.openGate = Completer<void>();
      final opening = controller.openConversation('A');
      final deleteGate = repo.deleteGate = Completer<void>();
      final deleting = controller.deleteActiveConversation();
      controller.dispose();
      controller = _controller(repo, start: turn.start);
      deleteGate.complete();
      expect(await deleting, isTrue);
      openingGate.complete();
      expect(await opening, isFalse);
      expect(await controller.openConversation('A'), isTrue);
      expect(controller.composer.text, isEmpty);
    });
  });

  group('message list refresh', () {
    for (final projectId in <String?>[null, 'A', 'unopened']) {
      test('send and reply refresh the lists for ${projectId ?? "Global"}',
          () async {
        final repository = _MemoryRepository();
        final turn = _TurnHarness();
        final controller = _controller(repository, start: turn.start);
        addTearDown(controller.dispose);
        for (final id in ['A', 'B', 'C']) {
          await controller.loadProjectConversations(id);
        }
        final b = controller.projectConversations['B'];
        final c = controller.projectConversations['C'];
        repository.projectReads.clear();
        if (projectId != null) {
          controller.startNew(
              scope: ConversationScope.learningSpace(projectId));
        }
        expect(await controller.send('synthetic question'), isTrue);
        final userRecent = controller.recent.single;
        final userProjects = List.of(repository.projectReads);
        final userRecentReads = repository.recentReads;
        repository.projectReads.clear();
        final reply = await controller.service.appendAssistantMessage(
          conversationId: userRecent.conversationId,
          content: 'synthetic reply',
        );
        turn.complete(AgentTurnSuccess(assistantMessage: reply.message));
        await _flush();

        final expected = projectId == 'A' ? ['A'] : <String>[];
        expect([userProjects, repository.projectReads], [expected, expected]);
        expect([userRecentReads, repository.recentReads], [1, 2]);
        expect(controller.recent.single, reply.conversation);
        expect(
            reply.conversation.updatedAt.isAfter(userRecent.updatedAt), isTrue);
        if (projectId == 'A') {
          expect(controller.projectConversations['A'], [reply.conversation]);
        }
        expect(controller.projectConversations['B'], same(b));
        expect(controller.projectConversations['C'], same(c));
        expect(
            controller.projectConversations.containsKey('unopened'), isFalse);
      });
    }

    test('later B refresh owns Recent while the delayed A list still updates',
        () async {
      final repository = _MemoryRepository();
      final turns = <_TurnHarness>[];
      final controller = _controller(repository,
          start: ({required conversationId, required userMessageId}) {
        final turn = _TurnHarness();
        turns.add(turn);
        return turn.session;
      });
      addTearDown(controller.dispose);
      for (final id in ['A', 'B']) {
        await repository.seedConversation('thread-$id', 'seed-$id',
            scope: ConversationScope.learningSpace(id));
        await controller.loadProjectConversations(id);
      }
      await controller.openConversation('thread-A');
      expect(await controller.send('question A'), isTrue);
      final replyA = await controller.service.appendAssistantMessage(
          conversationId: 'thread-A', content: 'reply A');
      final recentGate = repository.nextRecentGate = Completer<void>();
      final aGate = repository.nextProjectGates['A'] = Completer<void>();
      repository.projectReads.clear();
      turns.first.complete(AgentTurnSuccess(assistantMessage: replyA.message));
      await repository.recentReadStarted.future;

      expect(await controller.openConversation('thread-B'), isTrue);
      expect(await controller.send('question B'), isTrue);
      final replyB = await controller.service.appendAssistantMessage(
          conversationId: 'thread-B', content: 'reply B');
      turns.last.complete(AgentTurnSuccess(assistantMessage: replyB.message));
      await _flush();
      final latestRecent = controller.recent;
      expect(latestRecent, contains(replyB.conversation));
      expect(controller.projectConversations['B'], [replyB.conversation]);

      recentGate.complete();
      aGate.complete();
      await _flush();
      expect(repository.projectReads.where((id) => id == 'A'), hasLength(1));
      expect(repository.projectReads.where((id) => id == 'B'), hasLength(2));
      expect(controller.recent, same(latestRecent));
      expect(controller.projectConversations['A'], [replyA.conversation]);
      expect(controller.projectConversations['B'], [replyB.conversation]);
    });

    test('a space deleted when the composer clears cannot start the old turn',
        () async {
      final repository = _MemoryRepository();
      var starts = 0;
      final controller = _controller(repository,
          start: ({required conversationId, required userMessageId}) {
        starts++;
        return _TurnHarness().session;
      });
      addTearDown(controller.dispose);
      await controller.loadProjectConversations('A');
      controller.startNew(scope: ConversationScope.learningSpace('A'));
      controller.composer.text = 'persisted';
      late Future<void> deletion;
      controller.composer.addListener(() {
        repository.orphanConversation('conversation-1');
        deletion = controller.refreshAfterProjectDeleted('A');
      });
      final saved = await controller.send('persisted');
      await deletion;
      expect(starts, 0);
      expect(saved, isTrue);
      expect(repository.messages.where(_isUser), hasLength(1));
      expect(controller.currentScope.isUnavailableLearningSpace, isTrue);
      expect(controller.recent.single.scope.isUnavailableLearningSpace, isTrue);
      expect(controller.projectConversations.containsKey('A'), isFalse);
      expect(controller.canRetry, isFalse);
    });

    test('a saved send cannot report success to a later visit to the same ID',
        () async {
      final repository = _MemoryRepository();
      await repository.seedConversation('A', 'seed');
      final preflight = Completer<void>();
      var starts = 0;
      final controller = _controller(repository, settingsGate: preflight,
          start: ({required conversationId, required userMessageId}) {
        starts++;
        return _TurnHarness().session;
      });
      addTearDown(controller.dispose);
      await controller.openConversation('A');
      final sending = controller.send('saved');
      final scope = ConversationScope.learningSpace('space');
      await repository.moveConversation(
          conversationId: 'A', targetScope: scope, movedAt: repository.tick());
      final recent = repository.nextRecentGate = Completer<void>();
      preflight.complete();
      await repository.recentReadStarted.future;
      expect(starts, 0);
      expect(controller.startNew(), isTrue);
      expect(await controller.openConversation('A'), isTrue);
      recent.complete();
      expect(await sending, isFalse);
      expect(controller.activeThread!.messages.last.content, 'saved');
      expect(controller.recent.single.scope, scope);
      expect(controller.errorMessage, isNull);
    });

    test('retry refreshes its original space on an already-completed reply',
        () async {
      final repository = _MemoryRepository();
      final first = _TurnHarness();
      final retry = _TurnHarness();
      final turns = [first, retry].iterator;
      final controller = _controller(repository,
          start: ({required conversationId, required userMessageId}) {
        expect(turns.moveNext(), isTrue);
        return turns.current.session;
      });
      addTearDown(controller.dispose);
      for (final id in ['A', 'B']) {
        await controller.loadProjectConversations(id);
      }
      controller.startNew(scope: ConversationScope.learningSpace('A'));
      await controller.send('question');
      repository.projectReads.clear();
      first.complete(
          const AgentTurnFailed(AgentTurnFailure.temporarilyUnavailable));
      await _flush();
      expect(repository.recentReads, 1);
      expect(repository.projectReads, isEmpty);
      expect(await controller.retryLastTurn(), isTrue);
      expect(repository.messages.where(_isUser), hasLength(1));
      expect(repository.recentReads, 1);
      final reply = await controller.service.appendAssistantMessage(
          conversationId: 'conversation-1', content: 'saved');
      controller.addListener(() {
        if (controller.turnPhase == AssistantTurnPhase.saving) {
          controller.startNew(scope: ConversationScope.learningSpace('B'));
        }
      });
      retry
          .complete(AgentTurnAlreadyCompleted(assistantMessage: reply.message));
      await _flush();
      expect(controller.currentScope.projectId, 'B');
      expect(repository.recentReads, 2);
      expect(repository.projectReads, ['A']);
      expect(controller.projectConversations['A'], [reply.conversation]);
      expect(controller.projectConversations['B'], isEmpty);
    });

    test('a send supersedes the pending initial Recent and first expansion',
        () async {
      final repository = _MemoryRepository();
      final controller = _controller(repository, start: _TurnHarness().start);
      addTearDown(controller.dispose);
      final recentGate = repository.nextRecentGate = Completer<void>();
      final firstLoad = controller.load();
      final projectGate = repository.nextProjectGates['A'] = Completer<void>();
      final expansion = controller.loadProjectConversations('A');
      controller.startNew(scope: ConversationScope.learningSpace('A'));
      expect(await controller.send('new row'), isTrue);
      final saved = controller.activeThread!.conversation;
      expect(controller.recent, [saved]);
      expect(controller.isLoading, isFalse);
      expect(controller.projectConversations['A'], [saved]);
      expect(controller.loadingProjectIds, isEmpty);

      recentGate.complete();
      projectGate.completeError(StateError('stale expansion'));
      await Future.wait([firstLoad, expansion]);
      expect(controller.recent, [saved]);
      expect(controller.projectConversations['A'], [saved]);
      expect(controller.errorMessage, isNull);
    });

    for (final action in ['reopen', 'move', 'delete space', 'delete thread']) {
      test('a pending reply list yields to $action', () async {
        final repository = _MemoryRepository();
        final turn = _TurnHarness();
        final controller = _controller(repository, start: turn.start);
        addTearDown(controller.dispose);
        for (final id in ['A', 'B']) {
          await controller.loadProjectConversations(id);
        }
        controller.startNew(scope: ConversationScope.learningSpace('A'));
        await controller.send('question');
        final reply = await controller.service.appendAssistantMessage(
            conversationId: 'conversation-1', content: 'answer');
        final gate = repository.nextProjectGates['A'] = Completer<void>();
        turn.complete(AgentTurnSuccess(assistantMessage: reply.message));
        await _flush();
        expect(repository.nextProjectGates, isEmpty);
        repository.projectReads.clear();
        switch (action) {
          case 'reopen':
            await repository.seedConversation('newer', 'seed',
                scope: ConversationScope.learningSpace('A'));
            await controller.loadProjectConversations('A');
            expect(controller.projectConversations['A'], hasLength(2));
          case 'move':
            expect(
                await controller.moveActiveConversation(
                    ConversationScope.learningSpace('B')),
                isTrue);
            expect(repository.projectReads, ['A', 'B']);
            expect(controller.projectConversations['A'], isEmpty);
            expect(controller.projectConversations['B']!.single.conversationId,
                'conversation-1');
          case 'delete space':
            repository.orphanConversation('conversation-1');
            await controller.refreshAfterProjectDeleted('A');
            expect(controller.projectConversations.containsKey('A'), isFalse);
          case 'delete thread':
            expect(await controller.deleteActiveConversation(), isTrue);
            expect(controller.projectConversations['A'], isEmpty);
            expect(controller.recent, isEmpty);
        }
        final current = controller.projectConversations['A'];
        gate.complete();
        await _flush();
        expect(controller.projectConversations['A'], same(current));
        expect(controller.errorMessage, isNull);
      });
    }

    test('a queued read for a deleted space never recreates its list',
        () async {
      final repository = _MemoryRepository();
      final controller = _controller(repository, start: _TurnHarness().start);
      addTearDown(controller.dispose);
      await repository.seedConversation('thread', 'seed');
      for (final id in ['A', 'B']) {
        await controller.loadProjectConversations(id);
      }
      repository.projectReads.clear();
      final gate = repository.nextProjectGates['A'] = Completer<void>();
      final deletingThread = controller.deleteConversation('thread');
      await _waitUntil(() => repository.nextProjectGates.isEmpty);
      await controller.refreshAfterProjectDeleted('B');
      gate.complete();
      expect(await deletingThread, isTrue);
      expect(repository.projectReads, ['A', 'A']);
      expect(controller.projectConversations.containsKey('B'), isFalse);
    });

    for (final failing in ['Recent', 'A']) {
      test('a failed $failing read preserves the saved User and its old list',
          () async {
        final repository = _MemoryRepository();
        final controller = _controller(repository, start: _TurnHarness().start);
        addTearDown(controller.dispose);
        await controller.loadProjectConversations('A');
        final oldA = controller.projectConversations['A'];
        final oldRecent = controller.recent;
        controller.startNew(scope: ConversationScope.learningSpace('A'));
        final gate = Completer<void>();
        if (failing == 'Recent') {
          repository.nextRecentGate = gate;
        } else {
          repository.nextProjectGates['A'] = gate;
        }
        final sending = controller.send('question');
        await _waitUntil(() =>
            repository.recentReads == 1 && repository.nextProjectGates.isEmpty);
        gate.completeError(StateError('synthetic failure'));
        expect(await sending, isTrue);
        expect(controller.hasActiveTurn, isTrue);
        expect(controller.errorMessage, conversationReadSafeError);
        final saved = controller.activeThread!.conversation;
        if (failing == 'Recent') {
          expect(controller.recent, same(oldRecent));
          expect(controller.projectConversations['A'], [saved]);
        } else {
          expect(controller.recent, [saved]);
          expect(controller.projectConversations['A'], same(oldA));
        }
      });
    }

    for (final afterReply in [false, true]) {
      test(
          'dispose ignores in-flight lists after ${afterReply ? "reply" : "send"}',
          () async {
        final repository = _MemoryRepository();
        final turn = _TurnHarness();
        final controller = _controller(repository, start: turn.start);
        await controller.loadProjectConversations('A');
        controller.startNew(scope: ConversationScope.learningSpace('A'));
        if (afterReply) await controller.send('question');
        final beforeRecent = controller.recent;
        final beforeA = controller.projectConversations['A'];
        final recentGate = repository.nextRecentGate = Completer<void>();
        final aGate = repository.nextProjectGates['A'] = Completer<void>();
        Future<bool>? sending;
        if (afterReply) {
          final reply = await controller.service.appendAssistantMessage(
              conversationId: 'conversation-1', content: 'answer');
          turn.complete(AgentTurnSuccess(assistantMessage: reply.message));
        } else {
          sending = controller.send('question');
        }
        await repository.recentReadStarted.future;
        controller.dispose();
        recentGate.completeError(StateError('disposed'));
        aGate.complete();
        if (sending != null) expect(await sending, isFalse);
        await _flush();
        expect(controller.recent, same(beforeRecent));
        expect(controller.projectConversations['A'], same(beforeA));
        expect(controller.errorMessage, isNull);
      });
    }
  });

  test(
      'pure text isolates notifications while semantic events remain immediate',
      () async {
    final repository = _MemoryRepository();
    final events = StreamController<AgentTurnEvent>.broadcast(sync: true);
    final result = Completer<AgentTurnResult>();
    final controller = _controller(
      repository,
      start: ({required conversationId, required userMessageId}) =>
          AgentTurnSession(
        events: events.stream,
        result: result.future,
        cancel: () {},
      ),
    );
    addTearDown(controller.dispose);
    addTearDown(events.close);
    await controller.send('synthetic question');
    var semanticNotifications = 0;
    var textNotifications = 0;
    controller.addListener(() => semanticNotifications++);
    controller.streamingTextChanges.addListener(() => textNotifications++);
    events.add(const AgentTurnTextDelta(''));
    expect(controller.turnPhase, AssistantTurnPhase.streaming);
    expect(semanticNotifications, 1);
    semanticNotifications = 0;
    final chunks = List.generate(1001, (i) => 'chunk-$i;');
    for (final chunk in chunks) {
      events.add(AgentTurnTextDelta(chunk));
    }
    expect(controller.transientAssistantText, chunks.join());
    expect(semanticNotifications, 1); // The first delta changes phase.
    expect(
        textNotifications, 1000); // Local listeners, never history listeners.
    events.add(
        const AgentTurnToolCall(callId: 'synthetic', name: 'search_questions'));
    expect(controller.turnPhase, AssistantTurnPhase.usingLocalTool);
    expect(semanticNotifications, 2);
    events.add(const AgentTurnTextDelta('tail'));
    expect(semanticNotifications, 3); // Return from tool to streaming.
    final assistant = repository.persistAssistant('${chunks.join()}tail');
    result.complete(AgentTurnSuccess(assistantMessage: assistant));
    await _flush();
    expect(
        controller.activeThread!.messages.last.content, '${chunks.join()}tail');
    expect(controller.transientAssistantText, isEmpty);
    final settledNotifications = (semanticNotifications, textNotifications);
    events.add(const AgentTurnTextDelta('late'));
    expect((semanticNotifications, textNotifications), settledNotifications);
    expect(controller.transientAssistantText, isEmpty);
  });

  for (final failure in [
    AgentTurnFailure.cancelled,
    AgentTurnFailure.temporarilyUnavailable,
  ]) {
    test(
        'text isolation retains terminal $failure and rejects old session events',
        () async {
      final repository = _MemoryRepository();
      final events = StreamController<AgentTurnEvent>.broadcast(sync: true);
      final result = Completer<AgentTurnResult>();
      final next = _TurnHarness();
      var starts = 0;
      final controller = _controller(
        repository,
        start: ({required conversationId, required userMessageId}) =>
            starts++ == 0
                ? AgentTurnSession(
                    events: events.stream, result: result.future, cancel: () {})
                : next.session,
      );
      addTearDown(controller.dispose);
      addTearDown(events.close);
      await controller.send('first');
      events.add(const AgentTurnTextDelta('first'));
      events.add(const AgentTurnTextDelta('-last'));
      result.complete(AgentTurnFailed(failure));
      await _flush();
      expect(controller.transientAssistantText, 'first-last');
      expect(repository.messages, hasLength(1));
      await controller.retryLastTurn();
      next.emit(const AgentTurnTextDelta('new epoch'));
      await _flush();
      events.add(const AgentTurnTextDelta('old epoch'));
      expect(controller.transientAssistantText, 'new epoch');
      next.complete(const AgentTurnFailed(AgentTurnFailure.cancelled));
      await _flush();
      controller.startNew();
      events.add(const AgentTurnTextDelta('old conversation'));
      expect(controller.transientAssistantText, isEmpty);
      expect(controller.activeThread, isNull);
    });
  }

  test('dispose drops already queued text without notifying either channel',
      () async {
    final repository = _MemoryRepository();
    final turn = _TurnHarness();
    final controller = _controller(repository, start: turn.start);
    await controller.send('queued');
    turn.emit(const AgentTurnTextDelta('accepted'));
    await _flush();
    var notifications = 0;
    controller.addListener(() => notifications++);
    controller.streamingTextChanges.addListener(() => notifications++);
    turn.emit(const AgentTurnTextDelta('queued before disposal'));
    controller.dispose();
    turn.complete(const AgentTurnFailed(AgentTurnFailure.cancelled));
    await _flush();
    expect(controller.transientAssistantText, 'accepted');
    expect(notifications, 0);
  });

  test('the latest recent read owns its rows, error and loading state',
      () async {
    final repository = _MemoryRepository();
    final controller = _controller(repository, start: _TurnHarness().start);
    addTearDown(controller.dispose);
    await repository.seedConversation('a', 'first');
    await controller.load();
    final original = controller.recent;
    final oldGate = repository.nextRecentGate = Completer<void>();
    final old = controller.load();
    await repository.seedConversation('b', 'second');
    final newerGate = repository.nextRecentGate = Completer<void>();
    final newer = controller.load();

    oldGate.completeError(StateError('old read'));
    await old;
    expect(controller.recent, same(original));
    expect(controller.errorMessage, isNull);
    expect(controller.isLoading, isTrue);
    newerGate.completeError(StateError('current read'));
    await newer;
    expect(controller.recent, same(original));
    expect(controller.errorMessage, conversationReadSafeError);
    expect(controller.isLoading, isFalse);

    final retryGate = repository.nextRecentGate = Completer<void>();
    final retry = controller.load();
    expect(controller.errorMessage, isNull);
    await repository.seedConversation('c', 'third');
    await controller.load();
    expect(controller.isLoading, isFalse);
    retryGate.complete();
    await retry;
    expect(controller.recent.map((row) => row.conversationId), ['a', 'b', 'c']);
    expect(controller.errorMessage, isNull);
  });

  test('the first picker read includes files added since startup', () async {
    final repository = _MemoryRepository();
    final controller = _controller(
      repository,
      start: _TurnHarness().start,
    );
    addTearDown(controller.dispose);
    await controller.load();
    expect(controller.attachableFiles, isEmpty);

    repository.attachableFiles.add(
      const ConversationFileRef(
        fileId: 'file-new',
        displayName: 'new.txt',
        mimeType: 'text/plain',
        sizeBytes: 5,
      ),
    );

    expect(await controller.refreshAttachableFiles(), isTrue);
    expect(controller.attachableFiles.single.fileId, 'file-new');
    expect(controller.isRefreshingAttachableFiles, isFalse);
  });

  test(
      'a history reload preserves picker metadata, removals and selection order',
      () async {
    ConversationFileRef file(String id, String label) => ConversationFileRef(
        fileId: id, displayName: label, mimeType: 'text/plain', sizeBytes: 1);
    final original = file('a', 'old.txt');
    final renamed = file('a', 'new.txt');
    final second = file('b', 'second.txt');
    final repository = _MemoryRepository()
      ..attachableFiles.addAll([original, second]);
    final controller = _controller(repository, start: _TurnHarness().start);
    addTearDown(controller.dispose);
    expect(await controller.refreshAttachableFiles(), isTrue);
    expect(await controller.toggleFile('b'), isTrue);
    expect(await controller.toggleFile('a'), isTrue);
    final gate = repository.nextRecentGate = Completer<void>();
    final initial = controller.load();
    await repository.recentReadStarted.future;
    repository.attachableFiles
      ..clear()
      ..add(renamed);
    await controller.refreshAttachableFiles();
    expect(controller.selectedFiles, [second, renamed]);
    await controller.toggleFile('b');
    gate.complete();
    await initial;
    expect(controller.attachableFiles, [renamed]);
    expect(controller.selectedFiles, [renamed]);
    expect(await controller.toggleFile('b'), isFalse);
    expect(await controller.send('first'), isTrue);
    expect(repository.lastCreatedFileIds, ['a']);
  });

  test(
      'persists User before starting exact target and projects final Assistant',
      () async {
    final repository = _MemoryRepository();
    final turns = <_TurnHarness>[];
    final starts = <(String, String)>[];
    final controller = _controller(
      repository,
      start: ({required conversationId, required userMessageId}) {
        starts.add((conversationId, userMessageId));
        final turn = _TurnHarness();
        turns.add(turn);
        return turn.session;
      },
    );

    expect(await controller.send('first question'), isTrue);
    expect(repository.messages, hasLength(1));
    expect(repository.messages.single.role, ConversationMessageRole.user);
    expect(starts, <(String, String)>[
      ('conversation-1', repository.messages.single.messageId),
    ]);
    expect(controller.turnPhase, AssistantTurnPhase.thinking);

    turns.single.emit(const AgentTurnTextDelta('A'));
    turns.single.emit(const AgentTurnTextDelta('B'));
    await _flush();
    expect(controller.transientAssistantText, 'AB');
    expect(controller.activeThread!.messages, hasLength(1));

    final assistant = repository.persistAssistant('AB');
    turns.single.complete(AgentTurnSuccess(assistantMessage: assistant));
    await _flush();
    expect(controller.transientAssistantText, isEmpty);
    expect(controller.activeThread!.messages, hasLength(2));
    expect(controller.activeThread!.messages.last, assistant);
    expect(controller.turnPhase, AssistantTurnPhase.idle);
  });

  test('projects Web and local tool lifecycle without exposing payloads',
      () async {
    final repository = _MemoryRepository();
    final turn = _TurnHarness();
    final controller = _controller(repository, start: turn.start);

    await controller.send('study overview');
    turn.emit(
      const AgentTurnWebSearchEvent(AgentProviderWebSearchPhase.searching),
    );
    await _flush();
    expect(controller.turnPhase, AssistantTurnPhase.searchingWeb);
    expect(controller.turnStatusMessage, '正在搜索网页…');

    turn.emit(
      const AgentTurnToolCall(
        callId: 'private-call-id',
        name: 'get_study_overview',
      ),
    );
    await _flush();
    expect(controller.turnPhase, AssistantTurnPhase.usingLocalTool);
    expect(controller.turnStatusMessage, '正在读取学习概览…');
    expect(controller.turnStatusMessage, isNot(contains('private-call-id')));
  });

  group('older history', () {
    late _MemoryRepository repository;
    late ConversationController controller;
    late _TurnHarness turn;
    late bool disposed;

    setUp(() async {
      repository = _MemoryRepository(pageSize: 2);
      for (final id in ['a', 'b']) {
        await repository.seedConversation(id, '$id-1');
        for (var sequence = 2; sequence <= 5; sequence++) {
          await repository.appendMessage(
            conversationId: id,
            messageId: '$id-$sequence',
            role: ConversationMessageRole.user,
            content: 'Synthetic $sequence',
            createdAt: repository.tick(),
          );
        }
      }
      turn = _TurnHarness();
      controller = _controller(repository, start: turn.start);
      disposed = false;
      expect(await controller.openConversation('a'), isTrue);
    });
    tearDown(() {
      if (!disposed) controller.dispose();
    });

    ({Completer<void> gate, Future<void> done}) startPage() {
      final gate = repository.olderPageGate = Completer<void>();
      return (gate: gate, done: controller.loadOlderMessages());
    }

    Iterable<String> messageIds() =>
        controller.activeThread!.messages.map((m) => m.messageId);

    test('A failing while B is opening leaves both projections alone',
        () async {
      final a = startPage();
      final openGate = repository.openGate = Completer<void>();
      final opening = controller.openConversation('b');
      await controller.loadOlderMessages();
      expect(repository.olderReads, [('a', 4)]);
      a.gate.completeError(const ConversationException(
          ConversationFailure.conversationNotFound));
      await a.done;
      expect(messageIds(), ['a-4', 'a-5']);
      expect(controller.errorMessage, isNull);
      openGate.complete();
      expect(await opening, isTrue);
      expect(messageIds(), ['b-4', 'b-5']);
      expect(controller.errorMessage, isNull);
      expect(controller.isLoadingOlder, isFalse);
    });

    for (final lateResult in ['success', 'failure']) {
      test('late A $lateResult cannot settle the pending page of B', () async {
        final a = startPage();
        expect(await controller.openConversation('b'), isTrue);
        expect(controller.isLoadingOlder, isFalse);
        final b = startPage();
        final duplicate = controller.loadOlderMessages();
        expect(repository.olderReads, [('a', 4), ('b', 4)]);
        var notices = 0;
        controller.addListener(() => notices++);
        if (lateResult == 'success') {
          a.gate.complete();
        } else {
          a.gate.completeError(StateError('synthetic read detail'));
        }
        await a.done;
        expect(notices, 0);
        expect(controller.isLoadingOlder, isTrue);
        expect(controller.errorMessage, isNull);
        expect(messageIds(), ['b-4', 'b-5']);

        b.gate.complete();
        await Future.wait([b.done, duplicate]);
        expect(controller.isLoadingOlder, isFalse);
        expect(messageIds(), ['b-2', 'b-3', 'b-4', 'b-5']);
        final next = startPage();
        expect(repository.olderReads.last, ('b', 2));
        next.gate.complete();
        await next.done;
        expect(messageIds(), ['b-1', 'b-2', 'b-3', 'b-4', 'b-5']);
        expect(controller.activeThread!.hasMoreBefore, isFalse);
        expect(controller.isLoadingOlder, isFalse);
      });
    }

    test('failed navigation lets A retry the same cursor and its own error',
        () async {
      final old = startPage();
      expect(await controller.openConversation('missing'), isFalse);
      expect(messageIds(), ['a-4', 'a-5']);
      expect(controller.errorMessage, '对话已不存在');
      final retry = startPage();
      expect(repository.olderReads, [('a', 4), ('a', 4)]);
      old.gate.complete();
      await old.done;
      expect(controller.isLoadingOlder, isTrue);
      expect(messageIds(), ['a-4', 'a-5']);
      retry.gate.completeError(StateError('synthetic read detail'));
      await retry.done;
      expect(controller.errorMessage, conversationReadSafeError);
      expect(controller.isLoadingOlder, isFalse);
      final next = startPage();
      next.gate.complete();
      await next.done;
      expect(controller.errorMessage, isNull);
      expect(messageIds(), ['a-2', 'a-3', 'a-4', 'a-5']);
    });

    test('reopening A through B preserves the new A page error', () async {
      final old = startPage();
      expect(await controller.openConversation('b'), isTrue);
      expect(await controller.openConversation('a'), isTrue);
      final reopened = startPage();
      reopened.gate.completeError(
          const ConversationException(ConversationFailure.scopeUnavailable));
      await reopened.done;
      expect(controller.errorMessage, '原学习空间已删除');
      old.gate.completeError(StateError('synthetic stale detail'));
      await old.done;
      expect(controller.errorMessage, '原学习空间已删除');
      expect(messageIds(), ['a-4', 'a-5']);
      expect(controller.isLoadingOlder, isFalse);
    });

    test('draft and disposed owner ignore late page completion', () async {
      final a = startPage();
      expect(controller.startNew(), isTrue);
      controller.composer.text = 'draft input';
      a.gate.completeError(StateError('synthetic stale detail'));
      await a.done;
      expect(controller.isDraft, isTrue);
      expect(controller.composer.text, 'draft input');
      expect(controller.errorMessage, isNull);

      expect(await controller.openConversation('a'), isTrue);
      final before = controller.activeThread;
      final pending = startPage();
      var notices = 0;
      controller.addListener(() => notices++);
      controller.dispose();
      disposed = true;
      pending.gate.complete();
      await pending.done;
      await controller.loadOlderMessages();
      expect(repository.olderReads, [('a', 4), ('a', 4)]);
      expect(controller.activeThread, same(before));
      expect(controller.isLoadingOlder, isFalse);
      expect(controller.errorMessage, isNull);
      expect(notices, 0);
    });

    for (final change in [
      'attachment',
      'message',
      'move',
      'project deletion'
    ]) {
      test('$change gives the revised thread its own page', () async {
        final scope = ConversationScope.learningSpace('space');
        if (change == 'project deletion') {
          expect(await controller.moveActiveConversation(scope), isTrue);
        }
        final old = startPage();
        switch (change) {
          case 'attachment':
            expect(await controller.toggleFile('notes'), isTrue);
          case 'message':
            expect(await controller.send('synthetic new message'), isTrue);
          case 'move':
            expect(await controller.moveActiveConversation(scope), isTrue);
          case 'project deletion':
            repository.orphanConversation('a');
            await controller.refreshAfterProjectDeleted('space');
        }
        final revised = controller.activeThread!;
        expect(controller.isLoadingOlder, isFalse);
        final fresh = startPage();
        expect(repository.olderReads, [('a', 4), ('a', 4)]);
        old.gate.complete();
        await old.done;
        expect(controller.activeThread, same(revised));
        expect(controller.isLoadingOlder, isTrue);
        expect(controller.errorMessage, isNull);
        fresh.gate.complete();
        await fresh.done;
        expect(messageIds(),
            ['a-2', 'a-3', ...revised.messages.map((m) => m.messageId)]);
        expect(controller.selectedFiles, revised.files);
        expect(controller.currentScope, revised.conversation.scope);
        expect(controller.isLoadingOlder, isFalse);
      });
    }
  });

  group('send target during settings preflight', () {
    for (final lateTarget in ['history-b', 'missing']) {
      test('late open of $lateTarget leaves failed input and resend in A',
          () async {
        final repository = _MemoryRepository();
        await repository.seedConversation('history-a', 'seed-a');
        await repository.seedConversation('history-b', 'seed-b');
        final store = _ConfigStore(null, null);
        final starts = <String>[];
        final controller = _controller(repository, settingsStore: store,
            start: ({required conversationId, required userMessageId}) {
          starts.add(conversationId);
          return _TurnHarness().session;
        });
        await controller.openConversation('history-a');
        controller.composer.text = 'input for A';
        repository.openGate = Completer<void>();
        final opening = controller.openConversation(lateTarget);
        expect(await controller.send(controller.composer.text), isFalse);
        final failure = controller.errorMessage;
        expect(controller.turnFailure, AgentTurnFailure.agentUnconfigured);
        expect(controller.isSending, isFalse);
        repository.openGate!.complete();
        expect(await opening, isFalse);
        expect(
            controller.activeThread!.conversation.conversationId, 'history-a');
        expect(controller.errorMessage, failure);
        expect(controller.composer.text, 'input for A');
        expect(repository.messages, hasLength(2));

        await store.writeAgentConfig(_ConfigStore.readyConfig);
        expect(await controller.send(controller.composer.text), isTrue);
        expect(starts, ['history-a']);
        expect(repository.messages.last.content, 'input for A');
        expect(repository.messages.last.conversationId, 'history-a');
        expect(controller.composer.text, isEmpty);
      });
    }

    for (final removing in [false, true]) {
      test('send waits for same-conversation ${removing ? "detach" : "attach"}',
          () async {
        final repository = _MemoryRepository();
        await repository.seedConversation('history', 'seed');
        var ordinaryTurns = 0;
        var retrievalTurns = 0;
        final controller = _controller(repository,
            start: ({required conversationId, required userMessageId}) {
          ordinaryTurns++;
          return _TurnHarness().session;
        }, retrievalStart: (
                {required conversationId,
                required userMessageId,
                required approval}) {
          retrievalTurns++;
          return _TurnHarness().session;
        });
        await controller.openConversation('history');
        if (removing) {
          await controller.toggleFile('notes');
          controller.setRetrievalApproval(true);
        }
        repository.attachGate = Completer<void>();
        final write = controller.toggleFile('notes');
        expect(controller.isUpdatingAttachments, isTrue);
        final movedScope = ConversationScope.learningSpace('new-space');
        expect(await controller.moveActiveConversation(movedScope), isFalse);
        expect(repository.moveCalls, 0);
        controller.composer.text = 'question';
        expect(await controller.send(controller.composer.text), isFalse);
        expect(repository.messages, hasLength(1));
        expect(controller.composer.text, 'question');
        expect(ordinaryTurns, 0);
        expect(retrievalTurns, 0);
        controller.setRetrievalApproval(true);
        expect(controller.retrievalApprovedForNextTurn, isFalse);
        repository.attachGate!.complete();
        expect(await write, isTrue);
        expect(controller.isUpdatingAttachments, isFalse);
        repository.moveCompleter = Completer<void>();
        final moving = controller.moveActiveConversation(movedScope);
        expect(await controller.toggleFile('notes'), isFalse);
        repository.moveCompleter!.complete();
        expect(await moving, isTrue);
        expect(controller.currentScope, movedScope);
        final ids =
            controller.selectedFiles.map((file) => file.fileId).toList();
        expect(ids, removing ? isEmpty : ['notes']);
        expect(await controller.send(controller.composer.text), isTrue);
        final stored = await controller.service
            .loadConversation(conversationId: 'history');
        expect(stored.conversation.scope, movedScope);
        expect(stored.files.map((file) => file.fileId), ids);
        expect(stored.messages.last.content, 'question');
        expect(ordinaryTurns, 1);
        expect(retrievalTurns, 0);
      });
    }

    test('history and new-draft switches cannot redirect a pending send',
        () async {
      final repository = _MemoryRepository();
      await repository.seedConversation('history-a', 'seed-a');
      await repository.seedConversation('history-b', 'seed-b');
      final settings = Completer<void>();
      final turn = _TurnHarness(cancelCompletes: true);
      final starts = <(String, String)>[];
      final controller = _controller(
        repository,
        settingsGate: settings,
        start: ({required conversationId, required userMessageId}) {
          starts.add((conversationId, userMessageId));
          return turn.session;
        },
      );
      await controller.openConversation('history-a');
      final sending = controller.send('for A');
      expect(controller.isSending, isTrue);
      expect(controller.hasActiveTurn, isFalse);
      expect(await controller.openConversation('history-b'), isFalse);
      expect(controller.startNew(), isFalse);
      expect(await controller.send('duplicate'), isFalse);
      expect(await controller.refreshAttachableFiles(), isTrue);
      expect(repository.messages, hasLength(2));

      settings.complete();
      expect(await sending, isTrue);
      final message = repository.messages.last;
      expect(repository.messages, hasLength(3));
      expect((message.conversationId, message.content), ('history-a', 'for A'));
      expect(starts, [('history-a', message.messageId)]);
      expect(controller.activeThread!.messages.last, message);
      controller.cancelActiveTurn();
      await turn.session.result;
      await _flush();
      expect(await controller.openConversation('history-b'), isTrue);
      expect(controller.activeThread!.messages.single.messageId, 'seed-b');
    });

    test('draft scope, attached ids and per-turn consent belong to the click',
        () async {
      final repository = _MemoryRepository();
      await repository.seedConversation('history', 'seed');
      repository.attachableFiles.add(const ConversationFileRef(
        fileId: 'selected',
        displayName: 'selected.txt',
        mimeType: 'text/plain',
        sizeBytes: 1,
      ));
      final settings = Completer<void>();
      final turn = _TurnHarness();
      final grants = <(String, String, List<String>)>[];
      final controller = _controller(
        repository,
        settingsGate: settings,
        start: ({required conversationId, required userMessageId}) =>
            fail('expected the explicitly approved turn'),
        retrievalStart: (
            {required conversationId,
            required userMessageId,
            required approval}) {
          grants.add((conversationId, userMessageId, approval.approvedFileIds));
          return turn.session;
        },
      );
      final scope = ConversationScope.learningSpace('space-a');
      controller.startNew(scope: scope);
      expect(await controller.refreshAttachableFiles(), isTrue);
      expect(await controller.toggleFile('selected'), isTrue);
      controller.setRetrievalApproval(true);
      final sending = controller.send('from draft A');
      expect(await controller.openConversation('history'), isFalse);
      expect(controller.startNew(), isFalse);
      controller.selectDraftScope(ConversationScope.global());
      expect(await controller.toggleFile('other'), isFalse);
      controller.setRetrievalApproval(false);
      expect(controller.currentScope, scope);
      expect(controller.retrievalApprovedForNextTurn, isTrue);
      // A legitimate catalog refresh can change the visible page of candidates.
      repository.attachableFiles.clear();
      expect(await controller.refreshAttachableFiles(), isTrue);
      expect(controller.attachableFiles, isEmpty);
      expect(controller.selectedFiles.single.fileId, 'selected');
      settings.complete();
      expect(await sending, isTrue);
      final message = repository.messages.last;
      expect(repository.conversation!.scope, scope);
      expect(repository.lastCreatedFileIds, ['selected']);
      expect(grants.single.$1, message.conversationId);
      expect(grants.single.$2, message.messageId);
      expect(grants.single.$3, ['selected']);
      expect(controller.retrievalApprovedForNextTurn, isFalse);
    });

    test('deletion already in progress invalidates the pending history target',
        () async {
      final repository = _MemoryRepository();
      await repository.seedConversation('history', 'seed');
      final settings = Completer<void>();
      final controller = _controller(
        repository,
        settingsGate: settings,
        start: ({required conversationId, required userMessageId}) =>
            fail('a deleted target must never start a turn'),
      );
      await controller.openConversation('history');
      repository.deleteGate = Completer<void>();
      final removing = controller.deleteActiveConversation();
      final sending = controller.send('for removed history');
      repository.deleteGate!.complete();
      expect(await removing, isTrue);
      settings.complete();
      expect(await sending, isFalse);
      expect(repository.messages, isEmpty);
      expect(repository.conversation, isNull);
      expect(controller.isDraft, isTrue);
      expect(controller.isSending, isFalse);
      expect(controller.canRetry, isFalse);
    });

    test('deletion during retry preflight cannot start another Turn', () async {
      final repository = _MemoryRepository();
      final store = _ConfigStore(_ConfigStore.readyConfig, null);
      final first = _TurnHarness();
      final targets = <String>[];
      final controller = _controller(repository, settingsStore: store,
          start: ({required conversationId, required userMessageId}) {
        targets.add(userMessageId);
        return first.session;
      });
      expect(await controller.send('original'), isTrue);
      first.complete(
          const AgentTurnFailed(AgentTurnFailure.temporarilyUnavailable));
      await _flush();
      expect(controller.canRetry, isTrue);
      repository.deleteGate = Completer<void>();
      final deleting = controller.deleteActiveConversation();
      store.readGate = Completer<void>();
      final retrying = controller.retryLastTurn();
      repository.deleteGate!.complete();
      expect(await deleting, isTrue);
      store.readGate!.complete();
      expect(await retrying, isFalse);
      expect(targets, ['message-1']);
      expect(repository.messages, isEmpty);
      expect(controller.isDraft, isTrue);
    });

    test(
        'older navigation and attachment completions cannot replace the selected turn',
        () async {
      final repository = _MemoryRepository();
      await repository.seedConversation('history-a', 'seed-a');
      await repository.seedConversation('history-b', 'seed-b');
      final settings = Completer<void>();
      final turn = _TurnHarness();
      final controller = _controller(
        repository,
        settingsGate: settings,
        start: turn.start,
      );
      await controller.openConversation('history-b');
      repository.attachGate = Completer<void>();
      final attaching = controller.toggleFile('file-b');
      await controller.openConversation('history-a');
      repository.openGate = Completer<void>();
      final opening = controller.openConversation('history-b');
      final sending = controller.send('for A');
      settings.complete();
      expect(await sending, isTrue);
      repository.openGate!.complete();
      expect(await opening, isFalse);
      repository.attachGate!.complete();
      expect(await attaching, isTrue);
      expect(controller.activeThread!.conversation.conversationId, 'history-a');
      expect(controller.activeThread!.files, isEmpty);
      expect(controller.activeThread!.messages.last.content, 'for A');
    });

    test('a changed stored scope suppresses the turn for the saved message',
        () async {
      final repository = _MemoryRepository();
      await repository.seedConversation('history', 'seed');
      final settings = Completer<void>();
      final starts = <String>[];
      final controller = _controller(repository, settingsGate: settings,
          start: ({required conversationId, required userMessageId}) {
        starts.add(conversationId);
        return _TurnHarness().session;
      });
      await controller.openConversation('history');
      await controller.loadProjectConversations('project');
      await controller.loadProjectConversations('unrelated');
      repository.projectReads.clear();
      final sending = controller.send('from previous scope');
      final newScope = ConversationScope.learningSpace('project');
      await repository.moveConversation(
          conversationId: 'history',
          targetScope: newScope,
          movedAt: repository.tick());
      settings.complete();
      expect(await sending, isTrue);
      expect(starts, isEmpty);
      expect(controller.currentScope, newScope);
      expect(controller.activeThread!.messages.last.content,
          'from previous scope');
      expect(controller.canRetry, isFalse);
      expect(controller.errorMessage, contains('对话范围已变更'));
      expect(repository.projectReads, ['project']);
      expect(controller.projectConversations['project'], controller.recent);
    });

    test('dispose during the first write prevents a late agent turn', () async {
      final repository = _MemoryRepository();
      final controller = _controller(repository,
          start: ({required conversationId, required userMessageId}) =>
              fail('disposed controller must not start a turn'));
      repository.createGate = Completer<void>();
      final sending = controller.send('already saving');
      await repository.createStarted.future;
      controller.dispose();
      repository.createGate!.complete();
      expect(await sending, isFalse);
      expect(repository.messages.single.content, 'already saving');
      expect(controller.activeThread, isNull);
      expect(controller.hasActiveTurn, isFalse);
    });
  });

  test('failure retry targets same User and never appends a duplicate User',
      () async {
    final repository = _MemoryRepository();
    final turns = <_TurnHarness>[];
    final targets = <String>[];
    final controller = _controller(
      repository,
      start: ({required conversationId, required userMessageId}) {
        targets.add(userMessageId);
        final turn = _TurnHarness();
        turns.add(turn);
        return turn.session;
      },
    );

    await controller.send('retry me');
    turns[0].emit(const AgentTurnTextDelta('partial'));
    turns[0].complete(
      const AgentTurnFailed(AgentTurnFailure.temporarilyUnavailable),
    );
    await _flush();
    expect(controller.canRetry, isTrue);
    expect(controller.transientAssistantText, 'partial');
    expect(repository.messages.where(_isUser), hasLength(1));

    expect(await controller.retryLastTurn(), isTrue);
    expect(targets, <String>[targets.first, targets.first]);
    expect(repository.messages.where(_isUser), hasLength(1));

    final assistant = repository.persistAssistant('final');
    turns[1].complete(AgentTurnSuccess(assistantMessage: assistant));
    await _flush();
    expect(controller.activeThread!.messages.where(_isUser), hasLength(1));
    expect(controller.activeThread!.messages.where(_isAssistant), hasLength(1));
  });

  test('cancel retains User and never promotes partial text to history',
      () async {
    final repository = _MemoryRepository();
    final turn = _TurnHarness(cancelCompletes: true);
    final controller = _controller(repository, start: turn.start);

    await controller.send('cancel me');
    turn.emit(const AgentTurnTextDelta('partial'));
    await _flush();
    controller.cancelActiveTurn();
    await _flush();

    expect(turn.cancelled, isTrue);
    expect(repository.messages.where(_isUser), hasLength(1));
    expect(repository.messages.where(_isAssistant), isEmpty);
    expect(controller.activeThread!.messages.where(_isAssistant), isEmpty);
    expect(controller.transientAssistantText, 'partial');
    expect(controller.turnPhase, AssistantTurnPhase.cancelled);
  });

  test('already-completed result never duplicates persisted Assistant in UI',
      () async {
    final repository = _MemoryRepository();
    final turn = _TurnHarness();
    final controller = _controller(repository, start: turn.start);

    await controller.send('once');
    final assistant = repository.persistAssistant('done');
    turn.complete(AgentTurnAlreadyCompleted(assistantMessage: assistant));
    await _flush();
    expect(controller.activeThread!.messages.where(_isAssistant), hasLength(1));

    // The same terminal identity cannot produce a second bubble.
    expect(controller.activeThread!.messages.where(_isAssistant), hasLength(1));
  });

  test('unconfigured Agent blocks pre-persist send with a safe settings hint',
      () async {
    final repository = _MemoryRepository();
    var providerStarts = 0;
    final controller = _controller(
      repository,
      configured: false,
      start: ({required conversationId, required userMessageId}) {
        providerStarts++;
        return _TurnHarness().session;
      },
    );

    expect(await controller.send('do not persist'), isFalse);
    expect(repository.messages, isEmpty);
    expect(repository.conversation, isNull);
    expect(providerStarts, 0);
    expect(controller.turnFailure, AgentTurnFailure.agentUnconfigured);
    expect(controller.needsAgentSettings, isTrue);
    expect(controller.errorMessage, isNot(contains('Exception')));
  });

  test('typed deletion and unavailable-scope failures map to safe UX',
      () async {
    final repository = _MemoryRepository();
    final turns = <_TurnHarness>[];
    final controller = _controller(
      repository,
      start: ({required conversationId, required userMessageId}) {
        final turn = _TurnHarness();
        turns.add(turn);
        return turn.session;
      },
    );

    await controller.send('deleted');
    turns[0].complete(
      const AgentTurnFailed(AgentTurnFailure.conversationUnavailable),
    );
    await _flush();
    expect(controller.errorMessage, '对话已删除，回复未保存');

    await controller.retryLastTurn();
    turns[1].complete(
      const AgentTurnFailed(AgentTurnFailure.scopeUnavailable),
    );
    await _flush();
    expect(controller.errorMessage, '学习空间已删除，无法保存回复');
    expect(repository.messages.where(_isAssistant), isEmpty);
  });

  group('W0 proposal approval', () {
    test(
        'staged event projects the card and approve stays disabled while the '
        'turn is active', () async {
      final repository = _MemoryRepository();
      final turns = <_TurnHarness>[];
      final persistence = _FakeProposalPersistence();
      final service = AgentWriteProposalService(persistence);
      final controller = _controller(
        repository,
        start: ({required conversationId, required userMessageId}) {
          final turn = _TurnHarness();
          turns.add(turn);
          return turn.session;
        },
        proposalService: service,
      );

      expect(await controller.send('question'), isTrue);
      final proposal = await _stagePendingProposal(turns, persistence, service);

      expect(controller.hasProposalCard, isTrue);
      expect(controller.proposalId, proposal.id);
      expect(controller.proposalOutcome, AgentWriteProposalOutcome.pending);
      expect(controller.canApproveProposal, isFalse);
      expect(controller.canRejectProposal, isTrue);

      await _completeTurn(turns, controller);
      expect(controller.canApproveProposal, isTrue);
    });

    test('approve submits only the proposal identity and reports committed',
        () async {
      final repository = _MemoryRepository();
      final turns = <_TurnHarness>[];
      final persistence = _FakeProposalPersistence();
      final service = AgentWriteProposalService(persistence);
      final controller = _controller(
        repository,
        start: ({required conversationId, required userMessageId}) {
          final turn = _TurnHarness();
          turns.add(turn);
          return turn.session;
        },
        proposalService: service,
      );

      expect(await controller.send('question'), isTrue);
      await _stagePendingProposal(turns, persistence, service);
      await _completeTurn(turns, controller);

      await controller.approveProposal();

      expect(controller.proposalOutcome, AgentWriteProposalOutcome.committed);
      expect(persistence.commitCalls, hasLength(1));
      expect(
        persistence.commitCalls.single.proposedAnswer,
        ContentAnswer(content: _w0Text('answer')),
      );
    });

    test('late approval result never overwrites a newer staged proposal',
        () async {
      final repository = _MemoryRepository();
      final turns = <_TurnHarness>[];
      final commitBarrier = Completer<void>();
      final persistence = _FakeProposalPersistence()
        ..commitBarrier = commitBarrier;
      final service = AgentWriteProposalService(persistence);
      final controller = _controller(
        repository,
        start: ({required conversationId, required userMessageId}) {
          final turn = _TurnHarness();
          turns.add(turn);
          return turn.session;
        },
        proposalService: service,
      );

      expect(await controller.send('first question'), isTrue);
      final proposalA =
          await _stagePendingProposal(turns, persistence, service);
      await _completeTurn(turns, controller);

      final approvalA = controller.approveProposal();
      await _waitUntil(() => persistence.commitCalls.length == 1);
      expect(controller.proposalActionPending, isTrue);

      expect(await controller.send('second question'), isTrue);
      final stagedB = await service.stageProposal(
        admissionRequest: AgentWriteAdmissionRequest(
          sourceConversationId: 'conversation-1',
          sourceMessageId: 'message-2',
          scope: ConversationScope.global(),
          targetStorageId: 'a3f9c2e4-5b6d-4e7f-8a9b-0c1d2e3f4a5b',
        ),
        proposedAnswer: ContentAnswer(content: _w0Text('second answer')),
      );
      final proposalB = (stagedB as AgentWriteStageResultStaged).proposal;
      turns[1].emit(
        AgentTurnProposalStaged(
          proposalId: proposalB.id,
          outcome: 'pending',
          preview: _proposalPreviewMap(),
        ),
      );
      await _flush();
      expect(proposalB.id, isNot(proposalA.id));
      expect(controller.proposalId, proposalB.id);
      expect(controller.proposalOutcome, AgentWriteProposalOutcome.pending);

      commitBarrier.complete();
      await approvalA;

      expect(persistence.commitCalls, hasLength(1));
      expect(persistence.commitCalls.single.sourceMessageId, 'message-1');
      expect(controller.proposalId, proposalB.id);
      expect(controller.proposalOutcome, AgentWriteProposalOutcome.pending);

      turns[1].complete(
        AgentTurnSuccess(
          assistantMessage: ConversationMessage(
            messageId: 'assistant-2',
            conversationId: 'conversation-1',
            sequence: 3,
            role: ConversationMessageRole.assistant,
            content: 'ok',
            createdAt: DateTime.fromMillisecondsSinceEpoch(3, isUtc: true),
          ),
        ),
      );
      await _waitUntil(() => !controller.hasActiveTurn);
      expect(controller.proposalId, proposalB.id);
      expect(controller.proposalOutcome, AgentWriteProposalOutcome.pending);
      expect(controller.canApproveProposal, isTrue);
    });

    test('reject reports rejected with zero formal writes', () async {
      final repository = _MemoryRepository();
      final turns = <_TurnHarness>[];
      final persistence = _FakeProposalPersistence();
      final service = AgentWriteProposalService(persistence);
      final controller = _controller(
        repository,
        start: ({required conversationId, required userMessageId}) {
          final turn = _TurnHarness();
          turns.add(turn);
          return turn.session;
        },
        proposalService: service,
      );

      expect(await controller.send('question'), isTrue);
      await _stagePendingProposal(turns, persistence, service);
      await _completeTurn(turns, controller);

      controller.rejectProposal();

      expect(controller.proposalOutcome, AgentWriteProposalOutcome.rejected);
      expect(persistence.commitCalls, isEmpty);
    });

    test('natural-language agreement never triggers a commit', () async {
      final repository = _MemoryRepository();
      final turns = <_TurnHarness>[];
      final persistence = _FakeProposalPersistence();
      final service = AgentWriteProposalService(persistence);
      final controller = _controller(
        repository,
        start: ({required conversationId, required userMessageId}) {
          final turn = _TurnHarness();
          turns.add(turn);
          return turn.session;
        },
        proposalService: service,
      );

      expect(await controller.send('\u597d\u7684'), isTrue);
      await _completeTurn(turns, controller);

      expect(controller.hasProposalCard, isFalse);
      expect(persistence.commitCalls, isEmpty);
    });

    test('commit failures project safe stale and unknown outcomes', () async {
      final stalePersistence = _FakeProposalPersistence()
        ..commitError = const TypedAnswerMutationException(
          TypedAnswerMutationFailure.stale,
        );
      final staleService = AgentWriteProposalService(stalePersistence);
      final staleTurns = <_TurnHarness>[];
      final staleController = _controller(
        _MemoryRepository(),
        start: ({required conversationId, required userMessageId}) {
          final turn = _TurnHarness();
          staleTurns.add(turn);
          return turn.session;
        },
        proposalService: staleService,
      );
      expect(await staleController.send('question'), isTrue);
      await _stagePendingProposal(staleTurns, stalePersistence, staleService);
      await _completeTurn(staleTurns, staleController);
      await staleController.approveProposal();
      expect(
        staleController.proposalOutcome,
        AgentWriteProposalOutcome.stale,
      );
      expect(staleController.proposalStatusText, isNotNull);

      final ambiguousPersistence = _FakeProposalPersistence()
        ..commitError = const TypedAnswerMutationException(
          TypedAnswerMutationFailure.transactionFailed,
        );
      final ambiguousService = AgentWriteProposalService(ambiguousPersistence);
      final ambiguousTurns = <_TurnHarness>[];
      final ambiguousController = _controller(
        _MemoryRepository(),
        start: ({required conversationId, required userMessageId}) {
          final turn = _TurnHarness();
          ambiguousTurns.add(turn);
          return turn.session;
        },
        proposalService: ambiguousService,
      );
      expect(await ambiguousController.send('question'), isTrue);
      await _stagePendingProposal(
        ambiguousTurns,
        ambiguousPersistence,
        ambiguousService,
      );
      await _completeTurn(ambiguousTurns, ambiguousController);
      await ambiguousController.approveProposal();
      expect(
        ambiguousController.proposalOutcome,
        AgentWriteProposalOutcome.unknownOutcome,
      );
      expect(ambiguousController.proposalStatusText, isNotNull);
    });
  });

  group('W0 proposal passive-dismissal restoration', () {
    test(
      'switching away and back restores the exact pending proposal and '
      'preview',
      () async {
        final repository = _MemoryRepository();
        final turns = <_TurnHarness>[];
        final persistence = _FakeProposalPersistence();
        final service = AgentWriteProposalService(persistence);
        final controller = _controller(
          repository,
          start: ({required conversationId, required userMessageId}) {
            final turn = _TurnHarness();
            turns.add(turn);
            return turn.session;
          },
          proposalService: service,
        );
        await repository.seedConversation(
          'conversation-other',
          'message-seed',
        );

        expect(await controller.send('question'), isTrue);
        final proposal =
            await _stagePendingProposal(turns, persistence, service);
        await _completeTurn(turns, controller);
        expect(controller.proposalId, proposal.id);

        expect(await controller.openConversation('conversation-other'), isTrue);
        expect(controller.hasProposalCard, isFalse);

        expect(await controller.openConversation('conversation-1'), isTrue);
        expect(controller.proposalId, proposal.id);
        expect(controller.proposalOutcome, AgentWriteProposalOutcome.pending);
        expect(controller.proposalPreview['bank_name'], 'w0_u1_synthetic_bank');
        expect(controller.proposalPreview['proposed_answer'], isA<Map>());
        expect(controller.canApproveProposal, isTrue);
      },
    );

    test(
      'rejected and committed outcomes restore accurately when previously '
      'bound',
      () async {
        final rejectedRepository = _MemoryRepository();
        final rejectedTurns = <_TurnHarness>[];
        final rejectedPersistence = _FakeProposalPersistence();
        final rejectedService = AgentWriteProposalService(rejectedPersistence);
        final rejectedController = _controller(
          rejectedRepository,
          start: ({required conversationId, required userMessageId}) {
            final turn = _TurnHarness();
            rejectedTurns.add(turn);
            return turn.session;
          },
          proposalService: rejectedService,
        );
        await rejectedRepository.seedConversation(
          'conversation-other',
          'message-seed',
        );
        await rejectedController.send('question');
        final rejectedProposal = await _stagePendingProposal(
          rejectedTurns,
          rejectedPersistence,
          rejectedService,
        );
        await _completeTurn(rejectedTurns, rejectedController);
        rejectedController.rejectProposal();
        expect(
          rejectedController.proposalOutcome,
          AgentWriteProposalOutcome.rejected,
        );
        await rejectedController.openConversation('conversation-other');
        await rejectedController.openConversation('conversation-1');
        expect(rejectedController.proposalId, rejectedProposal.id);
        expect(
          rejectedController.proposalOutcome,
          AgentWriteProposalOutcome.rejected,
        );

        final committedRepository = _MemoryRepository();
        final committedTurns = <_TurnHarness>[];
        final committedPersistence = _FakeProposalPersistence();
        final committedService =
            AgentWriteProposalService(committedPersistence);
        final committedController = _controller(
          committedRepository,
          start: ({required conversationId, required userMessageId}) {
            final turn = _TurnHarness();
            committedTurns.add(turn);
            return turn.session;
          },
          proposalService: committedService,
        );
        await committedRepository.seedConversation(
          'conversation-other',
          'message-seed',
        );
        await committedController.send('question');
        final committedProposal = await _stagePendingProposal(
          committedTurns,
          committedPersistence,
          committedService,
        );
        await _completeTurn(committedTurns, committedController);
        await committedController.approveProposal();
        expect(
          committedController.proposalOutcome,
          AgentWriteProposalOutcome.committed,
        );
        await committedController.openConversation('conversation-other');
        await committedController.openConversation('conversation-1');
        expect(committedController.proposalId, committedProposal.id);
        expect(
          committedController.proposalOutcome,
          AgentWriteProposalOutcome.committed,
        );
      },
    );

    test(
      'superseded and stale outcomes restore accurately when previously '
      'bound',
      () async {
        final supersededRepository = _MemoryRepository();
        final supersededTurns = <_TurnHarness>[];
        final supersededPersistence = _FakeProposalPersistence();
        final supersededService =
            AgentWriteProposalService(supersededPersistence);
        final supersededController = _controller(
          supersededRepository,
          start: ({required conversationId, required userMessageId}) {
            final turn = _TurnHarness();
            supersededTurns.add(turn);
            return turn.session;
          },
          proposalService: supersededService,
        );
        await supersededRepository.seedConversation(
          'conversation-other',
          'message-seed',
        );
        await supersededController.send('question');
        final boundProposal = await _stagePendingProposal(
          supersededTurns,
          supersededPersistence,
          supersededService,
        );
        await _completeTurn(supersededTurns, supersededController);
        // A different payload on the same source turn supersedes the bound
        // proposal before any new event is projected.
        final superseding = (await supersededService.stageProposal(
          admissionRequest: AgentWriteAdmissionRequest(
            sourceConversationId: 'conversation-1',
            sourceMessageId: 'message-1',
            scope: ConversationScope.global(),
            targetStorageId: 'a3f9c2e4-5b6d-4e7f-8a9b-0c1d2e3f4a5b',
          ),
          proposedAnswer: ContentAnswer(content: _w0Text('second answer')),
        )) as AgentWriteStageResultStaged;
        expect(superseding.proposal.id, isNot(boundProposal.id));
        expect(
          supersededService.proposalById(boundProposal.id).outcome,
          AgentWriteProposalOutcome.superseded,
        );
        await supersededController.openConversation('conversation-other');
        await supersededController.openConversation('conversation-1');
        expect(supersededController.proposalId, boundProposal.id);
        expect(
          supersededController.proposalOutcome,
          AgentWriteProposalOutcome.superseded,
        );
        expect(supersededController.canApproveProposal, isFalse);

        final staleRepository = _MemoryRepository();
        final staleTurns = <_TurnHarness>[];
        final stalePersistence = _FakeProposalPersistence()
          ..commitError = const TypedAnswerMutationException(
            TypedAnswerMutationFailure.stale,
          );
        final staleService = AgentWriteProposalService(stalePersistence);
        final staleController = _controller(
          staleRepository,
          start: ({required conversationId, required userMessageId}) {
            final turn = _TurnHarness();
            staleTurns.add(turn);
            return turn.session;
          },
          proposalService: staleService,
        );
        await staleRepository.seedConversation(
          'conversation-other',
          'message-seed',
        );
        await staleController.send('question');
        final staleProposal = await _stagePendingProposal(
          staleTurns,
          stalePersistence,
          staleService,
        );
        await _completeTurn(staleTurns, staleController);
        await staleController.approveProposal();
        expect(
          staleController.proposalOutcome,
          AgentWriteProposalOutcome.stale,
        );
        await staleController.openConversation('conversation-other');
        await staleController.openConversation('conversation-1');
        expect(staleController.proposalId, staleProposal.id);
        expect(
          staleController.proposalOutcome,
          AgentWriteProposalOutcome.stale,
        );
      },
    );

    test(
      'different conversations restore their own exact proposal ids without '
      'collapsing to one per-Conversation rule',
      () async {
        final repository = _MemoryRepository();
        final turns = <_TurnHarness>[];
        final targets = <(String, String)>[];
        final persistence = _FakeProposalPersistence();
        final service = AgentWriteProposalService(persistence);
        final controller = _controller(
          repository,
          start: ({required conversationId, required userMessageId}) {
            targets.add((conversationId, userMessageId));
            final turn = _TurnHarness();
            turns.add(turn);
            return turn.session;
          },
          proposalService: service,
        );

        expect(await controller.send('question in A'), isTrue);
        final proposalA =
            await _stagePendingProposal(turns, persistence, service);
        await _completeTurn(turns, controller);

        await repository.seedConversation(
          'conversation-2',
          'message-seed-2',
        );
        expect(await controller.openConversation('conversation-2'), isTrue);
        expect(await controller.send('question in B'), isTrue);
        final (conversationB, messageB) = targets[1];
        final proposalB = await _stageProposalOn(
          turns[1],
          persistence,
          service,
          conversationId: conversationB,
          messageId: messageB,
        );
        await _completeTurnOn(turns[1], controller);
        expect(proposalB.id, isNot(proposalA.id));
        expect(controller.proposalId, proposalB.id);

        expect(await controller.openConversation('conversation-1'), isTrue);
        expect(controller.proposalId, proposalA.id);
        expect(controller.proposalOutcome, AgentWriteProposalOutcome.pending);

        expect(await controller.openConversation('conversation-2'), isTrue);
        expect(controller.proposalId, proposalB.id);
        expect(controller.proposalOutcome, AgentWriteProposalOutcome.pending);
      },
    );

    test(
      'different source turns in one conversation remain reachable in '
      'deterministic order',
      () async {
        final repository = _MemoryRepository();
        final turns = <_TurnHarness>[];
        final targets = <(String, String)>[];
        final persistence = _FakeProposalPersistence();
        final service = AgentWriteProposalService(persistence);
        final controller = _controller(
          repository,
          start: ({required conversationId, required userMessageId}) {
            targets.add((conversationId, userMessageId));
            final turn = _TurnHarness();
            turns.add(turn);
            return turn.session;
          },
          proposalService: service,
        );

        expect(await controller.send('first question'), isTrue);
        final proposalA =
            await _stagePendingProposal(turns, persistence, service);
        await _completeTurn(turns, controller);

        expect(await controller.send('second question'), isTrue);
        expect(controller.proposalId, proposalA.id);
        final (conversationId, messageId) = targets[1];
        final proposalB = await _stageProposalOn(
          turns[1],
          persistence,
          service,
          conversationId: conversationId,
          messageId: messageId,
        );
        await _completeTurnOn(turns[1], controller);

        expect(proposalB.id, isNot(proposalA.id));
        expect(controller.proposalId, proposalA.id);
        expect(service.proposalById(proposalA.id).outcome,
            AgentWriteProposalOutcome.pending);
        expect(service.proposalById(proposalB.id).outcome,
            AgentWriteProposalOutcome.pending);

        final projectedProposalIds = <String?>[];
        void recordProjection() {
          projectedProposalIds.add(controller.proposalId);
        }

        controller.addListener(recordProjection);
        await controller.approveProposal();
        controller.removeListener(recordProjection);

        expect(service.proposalById(proposalA.id).outcome,
            AgentWriteProposalOutcome.committed);
        expect(controller.proposalId, proposalB.id);
        expect(controller.proposalOutcome, AgentWriteProposalOutcome.pending);
        expect(controller.canApproveProposal, isTrue);
        expect(
          projectedProposalIds,
          contains(proposalB.id),
          reason: 'Presentation listeners must observe the controller advance '
              'to the next pending proposal after async approval.',
        );
      },
    );

    test(
      'a superseded semantic replay cannot hide the current pending proposal '
      'for the same source turn',
      () async {
        final repository = _MemoryRepository();
        final turns = <_TurnHarness>[];
        final persistence = _FakeProposalPersistence();
        final service = AgentWriteProposalService(persistence);
        final controller = _controller(
          repository,
          start: ({required conversationId, required userMessageId}) {
            final turn = _TurnHarness();
            turns.add(turn);
            return turn.session;
          },
          proposalService: service,
        );
        await repository.seedConversation(
          'conversation-other',
          'message-seed',
        );

        expect(await controller.send('question'), isTrue);
        final proposalA =
            await _stagePendingProposal(turns, persistence, service);
        final request = AgentWriteAdmissionRequest(
          sourceConversationId: proposalA.sourceConversationId,
          sourceMessageId: proposalA.sourceMessageId,
          scope: proposalA.scope,
          targetStorageId: proposalA.targetStorageId,
        );
        final answerB = ContentAnswer(content: _w0Text('second answer'));
        final stagedB = await service.stageProposal(
          admissionRequest: request,
          proposedAnswer: answerB,
        );
        final proposalB = (stagedB as AgentWriteStageResultStaged).proposal;
        turns.single.emit(
          AgentTurnProposalStaged(
            proposalId: proposalB.id,
            outcome: 'pending',
            preview: _proposalPreviewMap(),
          ),
        );
        await _flush();

        expect(
          service.proposalById(proposalA.id).outcome,
          AgentWriteProposalOutcome.superseded,
        );
        expect(proposalB.outcome, AgentWriteProposalOutcome.pending);
        expect(controller.proposalId, proposalB.id);

        final replayed = await service.stageProposal(
          admissionRequest: request,
          proposedAnswer: proposalA.proposedAnswer,
        );
        final replayedA = (replayed as AgentWriteStageResultStaged).proposal;
        turns.single.emit(
          AgentTurnProposalStaged(
            proposalId: replayedA.id,
            outcome: 'superseded',
            preview: _proposalPreviewMap(),
          ),
        );
        await _flush();

        expect(replayedA.id, proposalA.id);
        expect(replayedA.outcome, AgentWriteProposalOutcome.superseded);
        expect(controller.proposalId, proposalB.id);
        expect(controller.proposalOutcome, AgentWriteProposalOutcome.pending);

        await _completeTurn(turns, controller);
        expect(await controller.openConversation('conversation-other'), isTrue);
        expect(await controller.openConversation('conversation-1'), isTrue);

        expect(controller.proposalId, proposalB.id);
        expect(controller.proposalOutcome, AgentWriteProposalOutcome.pending);
        expect(controller.canApproveProposal, isTrue);

        await controller.approveProposal();

        expect(controller.proposalOutcome, AgentWriteProposalOutcome.committed);
        expect(persistence.commitCalls, hasLength(1));
        expect(persistence.commitCalls.single.proposedAnswer, answerB);
      },
    );

    test(
      'deleting the source conversation drops the binding; a fresh service '
      'restores nothing',
      () async {
        final repository = _MemoryRepository();
        final turns = <_TurnHarness>[];
        final persistence = _FakeProposalPersistence();
        final service = AgentWriteProposalService(persistence);
        final controller = _controller(
          repository,
          start: ({required conversationId, required userMessageId}) {
            final turn = _TurnHarness();
            turns.add(turn);
            return turn.session;
          },
          proposalService: service,
        );
        await controller.send('question');
        await _stagePendingProposal(turns, persistence, service);
        await _completeTurn(turns, controller);
        expect(controller.hasProposalCard, isTrue);

        // Process/service replacement analogue: a fresh controller and a
        // fresh in-memory service know no proposal identity.
        final freshController = _controller(
          repository,
          start: ({required conversationId, required userMessageId}) {
            return _TurnHarness().session;
          },
          proposalService:
              AgentWriteProposalService(_FakeProposalPersistence()),
        );
        await freshController.openConversation('conversation-1');
        expect(freshController.hasProposalCard, isFalse);

        expect(await controller.deleteActiveConversation(), isTrue);
        expect(controller.hasProposalCard, isFalse);
        await controller.openConversation('conversation-1');
        expect(controller.hasProposalCard, isFalse);
      },
    );
  });

  group('CONV-MOVE conversation controller', () {
    test(
        'successful move rebuilds only Conversation metadata, preserving messages and files',
        () async {
      final repository = _MemoryRepository();
      final controller = _controller(repository, start: _TurnHarness().start);
      await repository.seedConversation('conv-1', 'msg-1');
      await controller.openConversation('conv-1');
      expect(controller.activeThread!.messages, hasLength(1));
      final originalMessageId =
          controller.activeThread!.messages.first.messageId;

      final success = await controller.moveActiveConversation(
        ConversationScope.learningSpace('project-1'),
      );

      expect(success, isTrue);
      expect(controller.currentScope,
          ConversationScope.learningSpace('project-1'));
      expect(controller.activeThread!.conversation.scope,
          ConversationScope.learningSpace('project-1'));
      expect(controller.activeThread!.messages, hasLength(1));
      expect(
          controller.activeThread!.messages.first.messageId, originalMessageId);
      expect(controller.errorMessage, isNull);
    });

    test('successful move clears canRetry and retrievalApprovedForNextTurn',
        () async {
      final repository = _MemoryRepository();
      final turn = _TurnHarness();
      final controller = _controller(repository, start: turn.start);
      await controller.send('Question that will fail');
      controller.retrievalApprovedForNextTurn = true;
      turn.complete(const AgentTurnFailed(AgentTurnFailure.profileUnavailable));
      await _flush();

      expect(controller.canRetry, isTrue);
      expect(controller.retrievalApprovedForNextTurn, isTrue);

      final success = await controller.moveActiveConversation(
        ConversationScope.learningSpace('project-1'),
      );

      expect(success, isTrue);
      expect(controller.canRetry, isFalse);
      expect(controller.retrievalApprovedForNextTurn, isFalse);
    });

    test(
        'active Agent turn or sending state blocks move with safe error message',
        () async {
      final repository = _MemoryRepository();
      final turn = _TurnHarness();
      final controller = _controller(repository, start: turn.start);
      await controller.send('Running question');
      expect(controller.hasActiveTurn, isTrue);

      final success = await controller.moveActiveConversation(
        ConversationScope.learningSpace('project-1'),
      );

      expect(success, isFalse);
      expect(controller.errorMessage, '请先停止当前生成');
      expect(controller.currentScope, ConversationScope.global());
    });

    test('duplicate move while pending invokes Application once', () async {
      final repository = _MemoryRepository();
      final controller = _controller(repository, start: _TurnHarness().start);
      await repository.seedConversation('conv-1', 'msg-1');
      await controller.openConversation('conv-1');

      controller.isMovingConversation = true;
      final success = await controller.moveActiveConversation(
        ConversationScope.learningSpace('project-1'),
      );

      expect(success, isFalse);
      expect(repository.moveCalls, 0);
    });

    test('failed move preserves activeThread and displays safe error',
        () async {
      final repository = _MemoryRepository();
      final controller = _controller(repository, start: _TurnHarness().start);
      await repository.seedConversation('conv-1', 'msg-1');
      await controller.openConversation('conv-1');
      final originalThread = controller.activeThread;

      repository.moveFailure = ConversationFailure.projectNotFound;
      final success = await controller.moveActiveConversation(
        ConversationScope.learningSpace('missing-project'),
      );

      expect(success, isFalse);
      expect(controller.activeThread, same(originalThread));
      expect(controller.errorMessage, '目标学习空间已不存在，请刷新后重试');
    });

    test('Recent and loaded project conversation caches refreshed on move',
        () async {
      final repository = _MemoryRepository();
      final controller = _controller(repository, start: _TurnHarness().start);
      await repository.seedConversation('conv-1', 'msg-1');
      await controller.openConversation('conv-1');

      // Preload a project cache
      controller.projectConversations['project-1'] = <Conversation>[];

      final success = await controller.moveActiveConversation(
        ConversationScope.learningSpace('project-1'),
      );

      expect(success, isTrue);
      expect(controller.recent, isNotEmpty);
      expect(controller.projectConversations.containsKey('project-1'), isTrue);
    });

    test('P2-1: durable move succeeds even if subsequent cache refresh throws',
        () async {
      final repository = _MemoryRepository();
      final turn = _TurnHarness();
      final controller = _controller(repository, start: turn.start);
      await controller.send('Initial question');
      controller.retrievalApprovedForNextTurn = true;
      turn.complete(const AgentTurnFailed(AgentTurnFailure.profileUnavailable));
      await _flush();

      expect(controller.canRetry, isTrue);
      expect(controller.retrievalApprovedForNextTurn, isTrue);

      repository.listRecentThrows = true;

      final success = await controller.moveActiveConversation(
        ConversationScope.learningSpace('project-1'),
      );

      expect(success, isTrue);
      expect(controller.activeThread!.conversation.scope,
          ConversationScope.learningSpace('project-1'));
      expect(controller.canRetry, isFalse);
      expect(controller.retrievalApprovedForNextTurn, isFalse);
      expect(controller.errorMessage, conversationReadSafeError);
    });

    test('P2-2: no new turn or retry while relocation is pending', () async {
      final repository = _MemoryRepository();
      final turn = _TurnHarness();
      final controller = _controller(repository, start: turn.start);
      await repository.seedConversation('conv-1', 'msg-1');
      await controller.openConversation('conv-1');

      controller.send('Question that fails');
      turn.complete(const AgentTurnFailed(AgentTurnFailure.profileUnavailable));
      await _flush();
      expect(controller.canRetry, isTrue);

      final moveCompleter = Completer<void>();
      repository.moveCompleter = moveCompleter;

      final moveFuture = controller.moveActiveConversation(
        ConversationScope.learningSpace('project-1'),
      );
      await Future<void>.delayed(Duration.zero);
      expect(controller.isMovingConversation, isTrue);

      // Attempt send while move is pending
      final sendSuccess = await controller.send('Another question');
      expect(sendSuccess, isFalse);
      expect(controller.errorMessage, '请等待对话移动完成');

      // Attempt retry while move is pending
      final retrySuccess = await controller.retryLastTurn();
      expect(retrySuccess, isFalse);

      // Release move
      moveCompleter.complete();
      final moveSuccess = await moveFuture;

      expect(moveSuccess, isTrue);
      expect(controller.isMovingConversation, isFalse);
      expect(controller.activeThread!.conversation.scope,
          ConversationScope.learningSpace('project-1'));
      expect(controller.canRetry, isFalse);
    });

    test(
        'stale active-thread guard: opening another conversation while move pending blocks and preserves safe state',
        () async {
      final repository = _MemoryRepository();
      final controller = _controller(repository, start: _TurnHarness().start);
      await repository.seedConversation('conv-1', 'msg-1');
      await repository.seedConversation('conv-2', 'msg-2');
      await controller.openConversation('conv-1');

      final moveCompleter = Completer<void>();
      repository.moveCompleter = moveCompleter;

      final moveFuture = controller.moveActiveConversation(
        ConversationScope.learningSpace('project-1'),
      );
      await Future<void>.delayed(Duration.zero);
      expect(controller.isMovingConversation, isTrue);

      final openSuccess = await controller.openConversation('conv-2');
      expect(openSuccess, isFalse);
      expect(controller.errorMessage, '请等待对话移动完成');

      moveCompleter.complete();
      await moveFuture;
      expect(controller.activeThread!.conversation.conversationId, 'conv-1');
      expect(controller.activeThread!.conversation.scope,
          ConversationScope.learningSpace('project-1'));
    });
  });

  group('U1-LIFECYCLE-UX Conversation delete closure audit', () {
    for (final writeCommitted in [false, true]) {
      test(
          'deleted project invalidates the turn when file edit is ${writeCommitted ? "refreshing lists" : "still writing"}',
          () async {
        final repository = _MemoryRepository();
        await repository.seedConversation('history', 'seed');
        final turn = _TurnHarness(cancelCompletes: true);
        final controller = _controller(repository, start: turn.start);
        await controller.openConversation('history');
        await controller
            .moveActiveConversation(ConversationScope.learningSpace('space'));
        await controller.send('previous');
        controller.cancelActiveTurn();
        await turn.session.result;
        await _flush();
        expect(controller.canRetry, isTrue);
        controller.composer.text = 'unsent';
        final gate = Completer<void>();
        if (writeCommitted) {
          repository.nextRecentGate = gate;
        } else {
          repository.attachGate = gate;
        }
        final editing = controller.toggleFile('notes');
        if (writeCommitted) await repository.recentReadStarted.future;
        expect(controller.isUpdatingAttachments, isTrue);
        final orphan = repository.orphanConversation('history');
        final reads = repository.threadReads;
        await controller.refreshAfterProjectDeleted('space');
        expect(repository.threadReads, reads + 1);
        expect(controller.activeThread!.conversation, orphan);
        gate.complete();
        expect(await editing, isTrue);
        expect(controller.isUpdatingAttachments, isFalse);
        expect(controller.currentScope.isUnavailableLearningSpace, isTrue);
        expect(controller.selectedFiles.single.fileId, 'notes');
        expect(
            controller.recent.single.scope.isUnavailableLearningSpace, isTrue);
        expect(controller.composer.text, 'unsent');
        expect(controller.retrievalApprovedForNextTurn, isFalse);
        expect(controller.canRetry, isFalse);
        expect(await controller.retryLastTurn(), isFalse);
        expect(await controller.send('old scope'), isFalse);
        final stored = await controller.service
            .loadConversation(conversationId: 'history');
        expect(controller.activeThread!.files, stored.files);
        expect(stored.messages, hasLength(2));
      });
    }

    test('late lifecycle reload leaves a newly opened conversation selected',
        () async {
      final repository = _MemoryRepository();
      await repository.seedConversation('a', 'seed-a');
      await repository.seedConversation('b', 'seed-b');
      final controller = _controller(repository, start: _TurnHarness().start);
      await controller.openConversation('a');
      await controller
          .moveActiveConversation(ConversationScope.learningSpace('space'));
      repository.orphanConversation('a');
      final gate = Completer<void>();
      repository.openGate = gate;
      final deleting = controller.refreshAfterProjectDeleted('space');
      expect(controller.currentScope.isUnavailableLearningSpace, isTrue);
      repository.openGate = null;
      expect(await controller.openConversation('b'), isTrue);
      gate.complete();
      await deleting;
      expect(controller.activeThread!.conversation.conversationId, 'b');
      expect(controller.activeThread!.messages.single.messageId, 'seed-b');
    });

    test('delete while active turn rejected at controller authority', () async {
      final repository = _MemoryRepository();
      final turn = _TurnHarness();
      final controller = _controller(repository, start: turn.start);
      await repository.seedConversation('conv-1', 'msg-1');
      await controller.openConversation('conv-1');

      // Start an active turn
      await controller.send('active query');
      expect(controller.hasActiveTurn, isTrue);

      final success = await controller.deleteActiveConversation();
      expect(success, isFalse);
      expect(controller.errorMessage, '请先停止当前生成');
      expect(controller.activeThread, isNotNull);
      expect(controller.activeThread!.conversation.conversationId, 'conv-1');

      turn.complete(
        AgentTurnSuccess(
          assistantMessage: repository.persistAssistant('answer'),
        ),
      );
      await _flush();
    });

    test('delete while sending rejected at controller authority', () async {
      final repository = _MemoryRepository();
      final turn = _TurnHarness();
      final controller = _controller(repository, start: turn.start);
      await repository.seedConversation('conv-1', 'msg-1');
      await controller.openConversation('conv-1');

      controller.isSending = true;

      final success = await controller.deleteActiveConversation();
      expect(success, isFalse);
      expect(controller.errorMessage, '请先停止当前生成');
      expect(controller.activeThread, isNotNull);
    });

    test('delete while moving rejected at controller authority', () async {
      final repository = _MemoryRepository();
      final controller = _controller(repository, start: _TurnHarness().start);
      await repository.seedConversation('conv-1', 'msg-1');
      await controller.openConversation('conv-1');

      controller.isMovingConversation = true;

      final success = await controller.deleteActiveConversation();
      expect(success, isFalse);
      expect(controller.errorMessage, '请等待对话移动完成');
      expect(controller.activeThread, isNotNull);
    });

    test('durable delete succeeds even if projection refresh throws', () async {
      final repository = _MemoryRepository();
      final turn = _TurnHarness();
      final controller = _controller(repository, start: turn.start);
      await repository.seedConversation('conv-1', 'msg-1');
      await controller.openConversation('conv-1');

      repository.listRecentThrows = true;

      final success = await controller.deleteActiveConversation();
      expect(success, isTrue);
      expect(controller.activeThread, isNull);
      expect(controller.errorMessage, conversationReadSafeError);
    });

    test('successful delete clears active thread / retry / retrieval approval',
        () async {
      final repository = _MemoryRepository();
      final turn = _TurnHarness();
      final controller = _controller(repository, start: turn.start);
      await controller.send('Initial question');
      controller.retrievalApprovedForNextTurn = true;
      turn.complete(const AgentTurnFailed(AgentTurnFailure.profileUnavailable));
      await _flush();

      expect(controller.canRetry, isTrue);
      expect(controller.retrievalApprovedForNextTurn, isTrue);

      final success = await controller.deleteActiveConversation();
      expect(success, isTrue);
      expect(controller.activeThread, isNull);
      expect(controller.canRetry, isFalse);
      expect(controller.retrievalApprovedForNextTurn, isFalse);
      expect(controller.draftScope, ConversationScope.global());
    });

    test('failed delete preserves active state', () async {
      final repository = _MemoryRepository();
      final controller = _controller(repository, start: _TurnHarness().start);
      await repository.seedConversation('conv-1', 'msg-1');
      await controller.openConversation('conv-1');

      repository.deleteThrows = true;

      final success = await controller.deleteActiveConversation();
      expect(success, isFalse);
      expect(controller.activeThread, isNotNull);
      expect(controller.activeThread!.conversation.conversationId, 'conv-1');
      expect(controller.errorMessage, isNotNull);
    });
  });

  group('OBS-1 agent diagnostic presentation', () {
    test('failed turn exposes the stable diagnostic number and whitelist copy',
        () async {
      final repository = _MemoryRepository();
      final turn = _TurnHarness(diagnosticId: 'OBS-7Q2M-92KD');
      final controller = _controller(repository, start: turn.start);

      await controller.send('secret question content');
      turn.complete(
        const AgentTurnFailed(AgentTurnFailure.toolLimitExceeded),
      );
      await _flush();

      expect(controller.turnPhase, AssistantTurnPhase.failed);
      expect(controller.turnDiagnosticId, 'OBS-7Q2M-92KD');
      final copy = controller.diagnosticCopyText;
      expect(copy, isNotNull);
      expect(copy, contains('diagnosticId=OBS-7Q2M-92KD'));
      expect(copy, contains('operation=agent_turn'));
      expect(copy, contains('failure=toolLimitExceeded'));
      expect(copy, isNot(contains('secret question content')));
    });

    test('runtime-provided summary enriches the diagnostic copy', () async {
      final repository = _MemoryRepository();
      final turn = _TurnHarness(diagnosticId: 'OBS-7Q2M-92KD');
      final controller = _controller(repository, start: turn.start);

      await controller.send('question');
      turn.complete(
        AgentTurnFailed(
          AgentTurnFailure.toolLimitExceeded,
          summary: const DiagnosticSummary(
            diagnosticId: 'OBS-7Q2M-92KD',
            operation: 'agent_turn',
            failure: 'tool_round_limit_exceeded',
            providerRounds: 5,
            toolCalls: 6,
            lastTool: 'get_study_overview',
            durationMs: 10324,
          ),
        ),
      );
      await _flush();

      final copy = controller.diagnosticCopyText!;
      expect(copy, contains('failure=tool_round_limit_exceeded'));
      expect(copy, contains('providerRounds=5'));
      expect(copy, contains('lastTool=get_study_overview'));
    });

    test('session without diagnostic id fails without diagnostic UI', () async {
      final repository = _MemoryRepository();
      final turn = _TurnHarness();
      final controller = _controller(repository, start: turn.start);

      await controller.send('question');
      turn.complete(const AgentTurnFailed(AgentTurnFailure.timeout));
      await _flush();

      expect(controller.turnPhase, AssistantTurnPhase.failed);
      expect(controller.turnDiagnosticId, isNull);
      expect(controller.diagnosticCopyText, isNull);
      expect(controller.errorMessage, isNot(contains('OBS-')));
    });

    test('malformed diagnostic id never surfaces the diagnostic affordance',
        () async {
      final repository = _MemoryRepository();
      final turn = _TurnHarness(diagnosticId: 'OBS-<SENTINEL>!bad id');
      final controller = _controller(repository, start: turn.start);

      await controller.send('secret question');
      turn.complete(const AgentTurnFailed(AgentTurnFailure.timeout));
      await _flush();

      expect(controller.turnFailure, AgentTurnFailure.timeout);
      expect(controller.turnDiagnosticId, isNull);
      expect(controller.diagnosticCopyText, isNull);
      expect(controller.errorMessage, isNot(contains('SENTINEL')));
    });
  });

  group('Conversation relocation mutation symmetry', () {
    test(
        'A: move pending -> approveProposal() -> zero proposal service calls, remains pending',
        () async {
      final repository = _MemoryRepository();
      final turns = <_TurnHarness>[];
      final persistence = _FakeProposalPersistence();
      final service = AgentWriteProposalService(persistence);
      final controller = _controller(
        repository,
        start: ({required conversationId, required userMessageId}) {
          final turn = _TurnHarness();
          turns.add(turn);
          return turn.session;
        },
        proposalService: service,
      );

      expect(await controller.send('question'), isTrue);
      await _stagePendingProposal(turns, persistence, service);
      await _completeTurn(turns, controller);

      expect(controller.canApproveProposal, isTrue);

      final moveCompleter = Completer<void>();
      repository.moveCompleter = moveCompleter;

      final moveFuture = controller.moveActiveConversation(
        ConversationScope.learningSpace('project-1'),
      );
      await _flush();

      expect(controller.isMovingConversation, isTrue);
      expect(controller.canApproveProposal, isFalse);

      await controller.approveProposal();

      expect(persistence.commitCalls, isEmpty);
      expect(controller.proposalOutcome, AgentWriteProposalOutcome.pending);
      expect(controller.proposalActionPending, isFalse);

      moveCompleter.complete();
      final moveSuccess = await moveFuture;
      expect(moveSuccess, isTrue);
      expect(controller.isMovingConversation, isFalse);
    });

    test(
        'B: move pending -> rejectProposal() -> zero proposal service calls, remains pending',
        () async {
      final repository = _MemoryRepository();
      final turns = <_TurnHarness>[];
      final persistence = _FakeProposalPersistence();
      final service = AgentWriteProposalService(persistence);
      final controller = _controller(
        repository,
        start: ({required conversationId, required userMessageId}) {
          final turn = _TurnHarness();
          turns.add(turn);
          return turn.session;
        },
        proposalService: service,
      );

      expect(await controller.send('question'), isTrue);
      final proposal = await _stagePendingProposal(turns, persistence, service);
      await _completeTurn(turns, controller);

      expect(controller.canRejectProposal, isTrue);

      final moveCompleter = Completer<void>();
      repository.moveCompleter = moveCompleter;

      final moveFuture = controller.moveActiveConversation(
        ConversationScope.learningSpace('project-1'),
      );
      await _flush();

      expect(controller.isMovingConversation, isTrue);
      expect(controller.canRejectProposal, isFalse);

      controller.rejectProposal();

      expect(controller.proposalOutcome, AgentWriteProposalOutcome.pending);
      expect(controller.proposalActionPending, isFalse);
      expect(service.proposalById(proposal.id).outcome,
          AgentWriteProposalOutcome.pending);

      moveCompleter.complete();
      final moveSuccess = await moveFuture;
      expect(moveSuccess, isTrue);
      expect(controller.isMovingConversation, isFalse);
    });

    test(
        'C: move pending -> initiateAdoptStudyPlan() -> zero study plan command calls, remains pending',
        () async {
      final repository = _MemoryRepository();
      final turns = <_TurnHarness>[];
      final draftService = _makeDraftService();
      final persistence = _FakeStudyPlanPersistencePort();
      final cmdService = _makeCommandService(draftService, persistence);
      final controller = _controller(
        repository,
        start: ({required conversationId, required userMessageId}) {
          final turn = _TurnHarness();
          turns.add(turn);
          return turn.session;
        },
        studyPlanDraftService: draftService,
        studyPlanCommandService: cmdService,
      );

      expect(await controller.send('question'), isTrue);
      await _stagePendingStudyPlan(
        turns,
        draftService,
        conversationId: 'conversation-1',
        messageId: 'message-1',
      );
      await _completeTurn(turns, controller);

      expect(controller.canAdoptStudyPlan, isTrue);

      final moveCompleter = Completer<void>();
      repository.moveCompleter = moveCompleter;

      final moveFuture = controller.moveActiveConversation(
        ConversationScope.learningSpace('project-1'),
      );
      await _flush();

      expect(controller.isMovingConversation, isTrue);
      expect(controller.canAdoptStudyPlan, isFalse);

      await controller.initiateAdoptStudyPlan();

      expect(persistence.adoptCalls, 0);
      expect(controller.studyPlanOutcome, StudyPlanDraftOutcome.pending);
      expect(controller.studyPlanActionPending, isFalse);

      moveCompleter.complete();
      final moveSuccess = await moveFuture;
      expect(moveSuccess, isTrue);
      expect(controller.isMovingConversation, isFalse);
    });

    test(
        'D: move pending -> rejectStudyPlan() -> zero draft reject calls, remains pending',
        () async {
      final repository = _MemoryRepository();
      final turns = <_TurnHarness>[];
      final draftService = _makeDraftService();
      final controller = _controller(
        repository,
        start: ({required conversationId, required userMessageId}) {
          final turn = _TurnHarness();
          turns.add(turn);
          return turn.session;
        },
        studyPlanDraftService: draftService,
      );

      expect(await controller.send('question'), isTrue);
      final draft = await _stagePendingStudyPlan(
        turns,
        draftService,
        conversationId: 'conversation-1',
        messageId: 'message-1',
      );
      await _completeTurn(turns, controller);

      expect(controller.canRejectStudyPlan, isTrue);

      final moveCompleter = Completer<void>();
      repository.moveCompleter = moveCompleter;

      final moveFuture = controller.moveActiveConversation(
        ConversationScope.learningSpace('project-1'),
      );
      await _flush();

      expect(controller.isMovingConversation, isTrue);
      expect(controller.canRejectStudyPlan, isFalse);

      controller.rejectStudyPlan();

      expect(controller.studyPlanOutcome, StudyPlanDraftOutcome.pending);
      expect(controller.studyPlanActionPending, isFalse);
      expect(draftService.draftById(draft.draftId).outcome,
          StudyPlanDraftOutcome.pending);

      moveCompleter.complete();
      final moveSuccess = await moveFuture;
      expect(moveSuccess, isTrue);
      expect(controller.isMovingConversation, isFalse);
    });

    test(
        'E: UI capability gates: isMovingConversation == true disables all 4 mutation capabilities',
        () async {
      final repository = _MemoryRepository();
      final turns = <_TurnHarness>[];
      final persistence = _FakeProposalPersistence();
      final service = AgentWriteProposalService(persistence);
      final draftService = _makeDraftService();
      final controller = _controller(
        repository,
        start: ({required conversationId, required userMessageId}) {
          final turn = _TurnHarness();
          turns.add(turn);
          return turn.session;
        },
        proposalService: service,
        studyPlanDraftService: draftService,
      );

      expect(await controller.send('question'), isTrue);
      await _stagePendingProposal(turns, persistence, service);
      await _stagePendingStudyPlan(
        turns,
        draftService,
        conversationId: 'conversation-1',
        messageId: 'message-1',
      );
      await _completeTurn(turns, controller);

      expect(controller.canApproveProposal, isTrue);
      expect(controller.canRejectProposal, isTrue);
      expect(controller.canAdoptStudyPlan, isTrue);
      expect(controller.canRejectStudyPlan, isTrue);

      controller.isMovingConversation = true;

      expect(controller.canApproveProposal, isFalse);
      expect(controller.canRejectProposal, isFalse);
      expect(controller.canAdoptStudyPlan, isFalse);
      expect(controller.canRejectStudyPlan, isFalse);
    });

    test(
        'F: existing reverse gate preserved: proposalActionPending or studyPlanActionPending rejects move without repository mutation',
        () async {
      final repository = _MemoryRepository();
      final controller = _controller(repository, start: _TurnHarness().start);
      await repository.seedConversation('conv-1', 'msg-1');
      await controller.openConversation('conv-1');

      // proposal action pending blocks move
      controller.proposalActionPending = true;
      final moveResult1 = await controller.moveActiveConversation(
        ConversationScope.learningSpace('project-1'),
      );
      expect(moveResult1, isFalse);
      expect(repository.moveCalls, 0);

      // studyPlan action pending blocks move
      controller.proposalActionPending = false;
      controller.studyPlanActionPending = true;
      final moveResult2 = await controller.moveActiveConversation(
        ConversationScope.learningSpace('project-1'),
      );
      expect(moveResult2, isFalse);
      expect(repository.moveCalls, 0);
    });
  });
  test(
      'AR-R8 compatibility facade forwards one artifact owner and notifications',
      () async {
    final repository = _MemoryRepository();
    final turns = <_TurnHarness>[];
    final persistence = _FakeProposalPersistence();
    final proposals = AgentWriteProposalService(persistence);
    final controller = _controller(repository,
        start: ({required conversationId, required userMessageId}) {
      final turn = _TurnHarness();
      turns.add(turn);
      return turn.session;
    }, proposalService: proposals);
    addTearDown(controller.dispose);
    final owner = controller.artifacts;
    await controller.send('question');
    final proposal = await _stagePendingProposal(turns, persistence, proposals);
    await _completeTurn(turns, controller);
    expect(controller.artifacts, same(owner));
    expect(owner.proposalId, proposal.id);
    controller.proposalActionMessage = 'safe message';
    expect(owner.proposalActionMessage, 'safe message');
    owner.proposalActionMessage = null;
    expect(controller.proposalActionMessage, isNull);
    final seen = <AgentWriteProposalOutcome?>[];
    controller.addListener(() => seen.add(controller.proposalOutcome));
    await controller.approveProposal();
    expect(seen, contains(AgentWriteProposalOutcome.committed));
    expect(persistence.commitCalls, hasLength(1));
    controller.startNew();
    expect(owner.hasProposalCard, isFalse);
    await controller.openConversation('conversation-1');
    expect(controller.artifacts, same(owner));
    expect(controller.proposalId, proposal.id);
    expect(controller.proposalOutcome, AgentWriteProposalOutcome.committed);
  });

  test('AR-R8 dispose ignores late turn events and completion', () async {
    final repository = _MemoryRepository();
    final turn = _TurnHarness();
    final persistence = _FakeProposalPersistence();
    final proposals = AgentWriteProposalService(persistence);
    final controller =
        _controller(repository, start: turn.start, proposalService: proposals);
    await controller.send('question');
    final proposal = await _primeProposal(persistence, proposals);
    var notifications = 0;
    controller.addListener(() => notifications++);
    controller.dispose();
    turn.emit(AgentTurnProposalStaged(
        proposalId: proposal.id,
        outcome: 'pending',
        preview: _proposalPreviewMap()));
    turn.complete(const AgentTurnFailed(AgentTurnFailure.cancelled));
    await _flush();
    expect(turn.cancelled, isTrue);
    expect(controller.hasActiveTurn, isFalse);
    expect(controller.hasProposalCard, isFalse);
    expect(notifications, 0);
    expect(persistence.commitCalls, isEmpty);
    expect(proposals.proposalById(proposal.id).outcome,
        AgentWriteProposalOutcome.pending);
  });
}

ConversationController _controller(
  _MemoryRepository repository, {
  required AgentTurnStarter start,
  AgentRetrievalTurnStarter? retrievalStart,
  Completer<void>? settingsGate,
  _ConfigStore? settingsStore,
  bool configured = true,
  AgentWriteProposalService? proposalService,
  StudyPlanDraftService? studyPlanDraftService,
  StudyPlanCommandService? studyPlanCommandService,
}) {
  final configStore = settingsStore ??
      _ConfigStore(
        configured ? _ConfigStore.readyConfig : null,
        settingsGate,
      );
  return ConversationController(
    ConversationService(
      repository: repository,
      conversationIdFactory: () => 'conversation-1',
      messageIdFactory: repository.nextMessageId,
      clock: repository.tick,
    ),
    agentSettingsService: AgentSettingsService(
      configStore: configStore,
      profileCatalog: _Profiles(),
    ),
    startAgentTurn: start,
    startRetrievalTurn: retrievalStart,
    proposalService: proposalService,
    studyPlanDraftService: studyPlanDraftService,
    studyPlanCommandService: studyPlanCommandService,
  );
}

bool _isUser(ConversationMessage message) =>
    message.role == ConversationMessageRole.user;
bool _isAssistant(ConversationMessage message) =>
    message.role == ConversationMessageRole.assistant;
Future<void> _flush() => Future<void>.delayed(Duration.zero);

final class _TurnHarness {
  _TurnHarness({this.cancelCompletes = false, this.diagnosticId});

  final bool cancelCompletes;
  final String? diagnosticId;
  final StreamController<AgentTurnEvent> _events =
      StreamController<AgentTurnEvent>.broadcast();
  final Completer<AgentTurnResult> _result = Completer<AgentTurnResult>();
  bool cancelled = false;

  late final AgentTurnSession session = AgentTurnSession(
    events: _events.stream,
    result: _result.future,
    cancel: () {
      cancelled = true;
      if (cancelCompletes && !_result.isCompleted) {
        complete(const AgentTurnFailed(AgentTurnFailure.cancelled));
      }
    },
    diagnosticId: diagnosticId,
  );

  AgentTurnSession start({
    required String conversationId,
    required String userMessageId,
  }) =>
      session;

  void emit(AgentTurnEvent event) => _events.add(event);

  void complete(AgentTurnResult result) {
    if (_result.isCompleted) return;
    _result.complete(result);
    unawaited(_events.close());
  }
}

final class _FakeProposalPersistence implements AgentWritePersistencePort {
  _FakeProposalPersistence({AgentWriteAdmissionResult? admissionResult})
      : admissionResult = admissionResult ??
            AgentWriteAdmissionGranted(
              AgentWriteAdmittedTarget(
                storageId: 'a3f9c2e4-5b6d-4e7f-8a9b-0c1d2e3f4a5b',
                bankName: 'w0_u1_synthetic_bank',
                draft: _w0Draft(),
              ),
            );

  AgentWriteAdmissionResult admissionResult;
  Object? commitError;
  Completer<void>? commitBarrier;
  final commitCalls = <AgentWriteCommitRequest>[];

  @override
  Future<AgentWriteAdmissionResult> admitStagingTarget(
    AgentWriteAdmissionRequest request,
  ) async {
    return admissionResult;
  }

  @override
  Future<void> commitApproved(AgentWriteCommitRequest request) async {
    commitCalls.add(request);
    final barrier = commitBarrier;
    if (barrier != null) await barrier.future;
    final failure = commitError;
    if (failure != null) throw failure;
  }
}

RichContent _w0Text(String text) {
  return RichContent(nodes: <ContentNode>[TextNode(text)]);
}

QuestionDraftV2 _w0Draft() {
  return QuestionDraftV2(
    questionId: 'w0_u1_content_q',
    kind: QuestionKind.shortAnswer,
    questionNumber: 1,
    stem: _w0Text('Stem.'),
    explanation: _w0Text('Explanation.'),
  );
}

/// Structured preview mirroring the Application-owned tool contract.
Map<String, Object?> _proposalPreviewMap() {
  return <String, Object?>{
    'bank_name': 'w0_u1_synthetic_bank',
    'stem': <Map<String, Object?>>[
      <String, Object?>{'type': 'text', 'text': 'Stem.'},
    ],
    'options': <Map<String, Object?>>[
      <String, Object?>{
        'label': 'A',
        'content': <Map<String, Object?>>[
          <String, Object?>{'type': 'text', 'text': 'first'},
        ],
      },
    ],
    'proposed_answer': <String, Object?>{
      'kind': 'content',
      'nodes': <Map<String, Object?>>[
        <String, Object?>{'type': 'text', 'text': 'answer'},
      ],
    },
  };
}

Future<AgentWriteProposal> _primeProposal(
  _FakeProposalPersistence persistence,
  AgentWriteProposalService service,
) async {
  final staged = await service.stageProposal(
    admissionRequest: AgentWriteAdmissionRequest(
      sourceConversationId: 'conversation-1',
      sourceMessageId: 'message-1',
      scope: ConversationScope.global(),
      targetStorageId: 'a3f9c2e4-5b6d-4e7f-8a9b-0c1d2e3f4a5b',
    ),
    proposedAnswer: ContentAnswer(content: _w0Text('answer')),
  );
  return (staged as AgentWriteStageResultStaged).proposal;
}

Future<AgentWriteProposal> _stagePendingProposal(
  List<_TurnHarness> turns,
  _FakeProposalPersistence persistence,
  AgentWriteProposalService service,
) async {
  final proposal = await _primeProposal(persistence, service);
  turns.single.emit(
    AgentTurnProposalStaged(
      proposalId: proposal.id,
      outcome: 'pending',
      preview: _proposalPreviewMap(),
    ),
  );
  await _flush();
  return proposal;
}

Future<AgentWriteProposal> _stageProposalOn(
  _TurnHarness turn,
  _FakeProposalPersistence persistence,
  AgentWriteProposalService service, {
  required String conversationId,
  required String messageId,
}) async {
  final staged = await service.stageProposal(
    admissionRequest: AgentWriteAdmissionRequest(
      sourceConversationId: conversationId,
      sourceMessageId: messageId,
      scope: ConversationScope.global(),
      targetStorageId: 'a3f9c2e4-5b6d-4e7f-8a9b-0c1d2e3f4a5b',
    ),
    proposedAnswer: ContentAnswer(content: _w0Text('answer')),
  );
  final proposal = (staged as AgentWriteStageResultStaged).proposal;
  turn.emit(
    AgentTurnProposalStaged(
      proposalId: proposal.id,
      outcome: 'pending',
      preview: _proposalPreviewMap(),
    ),
  );
  await _flush();
  return proposal;
}

final class _FakeStudyPlanPlanningPort implements StudyPlanPlanningPort {
  @override
  Future<StudyPlanPlanningAdmission> loadPlanningContext({
    required ConversationScope sourceScope,
    required String bankName,
    required DateTime now,
  }) async {
    return StudyPlanPlanningAdmitted(
      StudyPlanPlanningContext(
        bankName: bankName,
        questionCount: 100,
        masteredCount: 30,
        dueCount: 20,
        weakCount: 10,
        newCount: 40,
      ),
    );
  }
}

final class _FakeStudyPlanPersistencePort implements StudyPlanPersistencePort {
  ActiveStudyPlan? currentActivePlan;
  int adoptCalls = 0;
  Completer<StudyPlanPersistenceCommitResult>? adoptCompleter;
  StudyPlanPersistenceCommitResult nextAdoptResult =
      const StudyPlanPersistenceCommitStaleScope();

  @override
  Future<ActiveStudyPlan?> loadActivePlan() async => currentActivePlan;

  @override
  Future<StudyPlanPersistenceCommitResult> commitAdoption({
    required String planId,
    required String bankName,
    String? goal,
    required int dailyTarget,
    required StudyPlanPriority priority,
    int? horizonDays,
    String? sourceConversationId,
    String? sourceUserMessageId,
    required ConversationScope sourceScope,
    required DateTime adoptedAt,
    String? expectedActivePlanId,
    required bool replacementConfirmed,
  }) async {
    adoptCalls++;
    if (adoptCompleter != null) {
      return adoptCompleter!.future;
    }
    return nextAdoptResult;
  }

  @override
  Future<StudyPlanPersistenceStopResult> stopActivePlan({
    required String expectedPlanId,
  }) async {
    return const StudyPlanPersistenceStopSuccess();
  }
}

StudyPlanDraftService _makeDraftService() {
  var seq = 0;
  return StudyPlanDraftService(
    planningPort: _FakeStudyPlanPlanningPort(),
    draftIdFactory: () => 'draft-${++seq}',
    clock: () => DateTime.utc(2026, 8, 16),
  );
}

StudyPlanCommandService _makeCommandService(
  StudyPlanDraftService draftService,
  StudyPlanPersistencePort persistencePort,
) {
  var seq = 0;
  return StudyPlanCommandService(
    draftService: draftService,
    persistencePort: persistencePort,
    planIdFactory: () => 'plan-${++seq}',
    clock: () => DateTime.utc(2026, 8, 16),
  );
}

Future<StudyPlanDraft> _stagePendingStudyPlan(
  List<_TurnHarness> turns,
  StudyPlanDraftService draftService, {
  required String conversationId,
  required String messageId,
}) async {
  final result = await draftService.stage(
    sourceScope: ConversationScope.global(),
    sourceConversationId: conversationId,
    sourceMessageId: messageId,
    bankName: 'synthetic-bank',
    dailyTarget: 10,
    priority: StudyPlanPriority.dueFirst,
  );
  final draft = (result as StudyPlanStageResultStaged).draft;
  turns.single.emit(
    AgentTurnStudyPlanDraftStaged(
      draftId: draft.draftId,
      outcome: 'pending',
      preview: <String, Object?>{
        'bank_name': 'synthetic-bank',
        'daily_target': 10,
        'priority': 'due_first',
        'question_count': 100,
        'mastered_count': 30,
        'due_count': 20,
        'weak_count': 10,
        'new_count': 40,
        'estimated_days': 10,
      },
    ),
  );
  await _flush();
  return draft;
}

Future<void> _completeTurn(
  List<_TurnHarness> turns,
  ConversationController controller,
) async {
  turns.single.complete(
    AgentTurnSuccess(
      assistantMessage: ConversationMessage(
        messageId: 'assistant-1',
        conversationId: 'conversation-1',
        sequence: 2,
        role: ConversationMessageRole.assistant,
        content: 'ok',
        createdAt: DateTime.fromMillisecondsSinceEpoch(2, isUtc: true),
      ),
    ),
  );
  await _waitUntil(() => !controller.hasActiveTurn);
}

Future<void> _completeTurnOn(
  _TurnHarness turn,
  ConversationController controller,
) async {
  turn.complete(
    AgentTurnSuccess(
      assistantMessage: ConversationMessage(
        messageId: 'assistant-turn',
        conversationId: controller.activeThread!.conversation.conversationId,
        sequence: 2,
        role: ConversationMessageRole.assistant,
        content: 'ok',
        createdAt: DateTime.fromMillisecondsSinceEpoch(2, isUtc: true),
      ),
    ),
  );
  await _waitUntil(() => !controller.hasActiveTurn);
}

Future<void> _waitUntil(bool Function() condition) async {
  for (var attempt = 0; attempt < 50 && !condition(); attempt++) {
    await _flush();
  }
  expect(condition(), isTrue);
}

final class _ConfigStore implements AgentConfigStorePort {
  _ConfigStore(this.encoded, this.readGate);

  static final readyConfig = const AgentConfigCodec().encode(
    AgentConfig(
        providerKind: AgentProviderKind.deepSeekResponses,
        mainProfileId: 'profile-1'),
  );

  String? encoded;
  Completer<void>? readGate;

  @override
  Future<String?> readAgentConfig() async {
    if (readGate != null) await readGate!.future;
    return encoded;
  }

  @override
  Future<void> writeAgentConfig(String encodedConfig) async {
    encoded = encodedConfig;
  }
}

final class _Profiles with InMemoryAgentProfiles {
  @override
  List<AgentProfileSummary> get profiles => <AgentProfileSummary>[
        AgentProfileSummary(
          profileId: 'profile-1',
          displayName: 'Main',
          modelName: 'deepseek-v4-flash',
        ),
      ];
}

final class _MemoryRepository extends Fake
    implements ConversationRepositoryPort {
  _MemoryRepository({this.pageSize});

  final int? pageSize;
  bool appendThrows = false;
  Completer<void>? olderPageGate;
  final olderReads = <(String, int)>[];
  final List<ConversationFileRef> attachableFiles = <ConversationFileRef>[];
  List<String> lastCreatedFileIds = const [];
  Completer<void>? deleteGate;
  Completer<void>? openGate;
  int threadReads = 0;
  int recentReads = 0;
  final projectReads = <String>[];
  final nextProjectGates = <String, Completer<void>>{};
  Completer<void>? nextRecentGate;
  final recentReadStarted = Completer<void>();
  Completer<void>? attachGate;
  Completer<void>? createGate;
  final createStarted = Completer<void>();
  Conversation? conversation;
  final Map<String, Conversation> _conversationsById = <String, Conversation>{};
  final Map<String, List<ConversationFileRef>> _filesByConversation = {};
  final List<ConversationMessage> messages = <ConversationMessage>[];
  var _messageCounter = 0;
  var _milliseconds = 1;

  String nextMessageId() => 'message-${++_messageCounter}';
  DateTime tick() =>
      DateTime.fromMillisecondsSinceEpoch(_milliseconds++, isUtc: true);

  Conversation orphanConversation(String id) {
    final orphan = _conversationsById[id]!.withScope(
        scope: ConversationScope.unavailableLearningSpace(), updatedAt: tick());
    _conversationsById[id] = orphan;
    return orphan;
  }

  Future<void> seedConversation(String conversationId, String messageId,
      {ConversationScope? scope}) {
    return createWithFirstMessage(
      conversation: Conversation(
        conversationId: conversationId,
        scope: scope ?? ConversationScope.global(),
        title: 'Synthetic $conversationId',
        createdAt: tick(),
        updatedAt: tick(),
      ),
      firstMessage: ConversationMessage(
        messageId: messageId,
        conversationId: conversationId,
        sequence: 1,
        role: ConversationMessageRole.user,
        content: 'seeded',
        createdAt: tick(),
      ),
      fileIds: const <String>[],
      attachedAt: tick(),
    );
  }

  @override
  Future<ConversationThreadSlice> createWithFirstMessage({
    required Conversation conversation,
    required ConversationMessage firstMessage,
    required List<String> fileIds,
    required DateTime attachedAt,
  }) async {
    if (createGate != null) {
      createStarted.complete();
      await createGate!.future;
    }
    _conversationsById[conversation.conversationId] = conversation;
    this.conversation = conversation;
    lastCreatedFileIds = List.of(fileIds);
    messages.add(firstMessage);
    return _sliceFor(conversation.conversationId);
  }

  @override
  Future<AppendMessageResult> appendMessage({
    required String conversationId,
    required String messageId,
    required ConversationMessageRole role,
    required String content,
    required DateTime createdAt,
  }) async {
    if (appendThrows) {
      throw const ConversationException(
          ConversationFailure.temporarilyUnavailable);
    }
    final current = _conversationsById[conversationId];
    if (current == null) {
      throw const ConversationException(
          ConversationFailure.conversationNotFound);
    }
    final message = ConversationMessage(
      messageId: messageId,
      conversationId: conversationId,
      sequence: messages
              .where((message) => message.conversationId == conversationId)
              .length +
          1,
      role: role,
      content: content,
      createdAt: createdAt,
    );
    messages.add(message);
    conversation = current.withUpdatedAt(createdAt);
    _conversationsById[conversationId] = conversation!;
    return AppendMessageResult(conversation: conversation!, message: message);
  }

  ConversationMessage persistAssistant(String content) {
    final conversationId = conversation!.conversationId;
    final message = ConversationMessage(
      messageId: nextMessageId(),
      conversationId: conversationId,
      sequence: messages
              .where((message) => message.conversationId == conversationId)
              .length +
          1,
      role: ConversationMessageRole.assistant,
      content: content,
      createdAt: tick(),
    );
    messages.add(message);
    return message;
  }

  @override
  Future<ConversationThreadSlice> loadConversation({
    required String conversationId,
    required int limit,
    int? beforeSequence,
  }) async {
    threadReads++;
    if (beforeSequence == null && openGate != null) await openGate!.future;
    if (!_conversationsById.containsKey(conversationId)) {
      throw const ConversationException(
        ConversationFailure.conversationNotFound,
      );
    }
    final page = _sliceFor(conversationId,
        beforeSequence: beforeSequence, limit: pageSize ?? limit);
    if (beforeSequence != null) {
      olderReads.add((conversationId, beforeSequence));
      final gate = olderPageGate;
      if (gate != null) await gate.future;
    }
    return page;
  }

  int moveCalls = 0;
  ConversationFailure? moveFailure;
  Completer<void>? moveCompleter;
  bool listRecentThrows = false;
  bool deleteThrows = false;

  @override
  Future<AppendFileResult> attachFile({
    required String conversationId,
    required String fileId,
    required DateTime attachedAt,
  }) async {
    if (attachGate != null) await attachGate!.future;
    final file = ConversationFileRef(
        fileId: fileId,
        displayName: fileId,
        mimeType: 'text/plain',
        sizeBytes: 1);
    (_filesByConversation[conversationId] ??= []).add(file);
    return AppendFileResult(
      conversation: _conversationsById[conversationId]!,
      file: file,
      attached: true,
    );
  }

  @override
  Future<DetachFileResult> detachFile({
    required String conversationId,
    required String fileId,
    required DateTime detachedAt,
  }) async {
    if (attachGate != null) await attachGate!.future;
    _filesByConversation[conversationId]!
        .removeWhere((file) => file.fileId == fileId);
    return DetachFileResult(
        conversation: _conversationsById[conversationId]!,
        fileId: fileId,
        detached: true);
  }

  @override
  Future<MoveConversationResult> moveConversation({
    required String conversationId,
    required ConversationScope targetScope,
    required DateTime movedAt,
  }) async {
    moveCalls++;
    final failure = moveFailure;
    if (failure != null) {
      throw ConversationException(failure);
    }
    final completer = moveCompleter;
    if (completer != null) {
      await completer.future;
    }
    final current = _conversationsById[conversationId];
    if (current == null) {
      throw const ConversationException(
          ConversationFailure.conversationNotFound);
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
    _conversationsById[conversationId] = updated;
    conversation = updated;
    return MoveConversationResult(conversation: updated, moved: true);
  }

  @override
  Future<void> deleteConversation(String conversationId) async {
    if (deleteGate != null) await deleteGate!.future;
    if (deleteThrows) {
      throw const ConversationException(
          ConversationFailure.temporarilyUnavailable);
    }
    _conversationsById.remove(conversationId);
    messages.removeWhere(
      (message) => message.conversationId == conversationId,
    );
    if (conversation?.conversationId == conversationId) {
      conversation = null;
    }
  }

  @override
  Future<List<Conversation>> listRecentConversations(
      {required int limit}) async {
    recentReads++;
    if (listRecentThrows) {
      throw const ConversationException(
          ConversationFailure.temporarilyUnavailable);
    }
    final snapshot = _conversationsById.values.toList();
    final gate = nextRecentGate;
    if (gate != null) {
      nextRecentGate = null;
      if (!recentReadStarted.isCompleted) recentReadStarted.complete();
      await gate.future;
    }
    return snapshot;
  }

  @override
  Future<List<Conversation>> listConversationsForProject({
    required String projectId,
    required int limit,
  }) async {
    projectReads.add(projectId);
    if (listRecentThrows) {
      throw const ConversationException(
          ConversationFailure.temporarilyUnavailable);
    }
    final snapshot = _conversationsById.values
        .where((conv) => conv.scope.projectId == projectId)
        .toList();
    final gate = nextProjectGates.remove(projectId);
    if (gate != null) await gate.future;
    return snapshot;
  }

  @override
  Future<List<ConversationFileRef>> listAttachableFiles(
          {required int limit}) async =>
      attachableFiles.take(limit).toList(growable: false);

  ConversationThreadSlice _sliceFor(String conversationId,
      {int? beforeSequence, int? limit}) {
    final eligible = messages
        .where((message) =>
            message.conversationId == conversationId &&
            (beforeSequence == null || message.sequence < beforeSequence))
        .toList();
    final start =
        limit != null && eligible.length > limit ? eligible.length - limit : 0;
    return ConversationThreadSlice(
      conversation: _conversationsById[conversationId]!,
      messages: eligible.sublist(start),
      files: List.of(_filesByConversation[conversationId] ?? const []),
      hasMoreBefore: start > 0,
      nextBeforeSequence: start > 0 ? eligible[start].sequence : null,
    );
  }
}
