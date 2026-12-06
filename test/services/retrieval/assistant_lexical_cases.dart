import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shiroha_quiz/application/agent/agent_retrieval_tool.dart';
import 'package:shiroha_quiz/application/capabilities/capability.dart';
import 'package:shiroha_quiz/application/conversations/conversation_service.dart';
import 'package:shiroha_quiz/application/retrieval/retrieval.dart';
import 'package:shiroha_quiz/application/retrieval/retrieval_capability.dart';
import 'package:shiroha_quiz/application/retrieval/retrieval_egress_grant.dart';
import 'package:shiroha_quiz/application/retrieval/retrieval_service.dart';
import 'package:shiroha_quiz/application/retrieval/semantic_retrieval_service.dart';
import 'package:shiroha_quiz/core/database/database_helper.dart';
import 'package:shiroha_quiz/domain/conversations/conversation.dart';
import 'package:shiroha_quiz/domain/conversations/conversation_message.dart';
import 'package:shiroha_quiz/domain/retrieval/retrieval_chunk.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../data/repositories/support/retrieval_index_fixture.dart';
import 'assistant_lexical_candidate_study.dart';
import 'assistant_lexical_fixture.dart';
import 'lexical_quality_fixture.dart';
import 'semantic_quality_baseline.dart';

// #404's published complete candidate order at K=3. These source positions
// survive fresh F1 generations, chunk IDs and a fresh temporary database.
const _strictTop3 = {
  'zh-term': ['weather/1/0'],
  'natural-question': <String>[],
  'punctuated-question': ['weather/4/0'],
  'mixed-lru': ['cache/1/0', 'cache/2/0', 'catalog/3/0'],
  'heading': ['weather/0/0', 'weather/2/0', 'weather/1/0'],
  'body': ['weather/2/0'],
  'heading-to-body': ['weather/0/0', 'weather/2/0', 'weather/1/0'],
  'heading-to-cause': ['weather/0/0', 'weather/2/0', 'weather/1/0'],
  'formula': ['motion/1/0', 'motion/2/0', 'catalog/2/0'],
  'number-unit': ['motion/1/0', 'motion/2/0', 'catalog/2/0'],
  'synonym': <String>[],
  'mixed-paraphrase': ['catalog/5/0'],
  'mixed-fifo': ['cache/4/0'],
  'two-passages': ['weather/4/0', 'weather/0/0', 'weather/2/0'],
  'overlap': ['survey/1/1', 'survey/1/0'],
  'late-window': ['survey/1/1'],
  'absent-topic': <String>[],
  'absent-palette': ['catalog/4/0', 'cache/2/0'],
  'valid-200-scalars': <String>[],
  'valid-32-tokens': <String>[],
};

final _natural = judgedQueries.singleWhere((q) => q.id == 'natural-question');

void registerAssistantLexicalCases({
  required Future<void> Function(String id, String markdown) ingest,
  required Directory Function() directory,
  required RetrievalService Function() service,
  required ConversationService Function() conversations,
  required SemanticRetrievalService Function() semantic,
}) {
  group('built-in Chinese lexical retry', () {
    late _Turn turn;
    late RetrievalRuntimeProbe probe;
    var matches = 0;
    setUp(() async {
      // Create the schema before observing reads: its FTS availability probe
      // and expected constraint violations are separate from retrieval.
      final path =
          directory().uri.resolve(DatabaseHelper.databaseFileName).toFilePath();
      await (await DatabaseHelper.instance.openPathForTesting(path)).close();
      matches = 0;
      probe = RetrievalRuntimeProbe()
        ..inspectQuery = (sql) {
          if (sql.contains('retrieval_chunks_fts MATCH ?') &&
              sql.contains('AS raw_rank')) {
            matches++;
          }
        };
      databaseFactory = probe.wrap(databaseFactoryFfi);
      DatabaseHelper.configureRuntimeProfile(
          DatabaseRuntimeProfile.explicitFile,
          databasePath: directory().path);
      turn = _Turn(service(), conversations());
    });
    tearDown(() => databaseFactory = databaseFactoryFfi);

    Future<void> prepare(Map<String, String> docs) async {
      for (final entry in docs.entries) {
        await ingest(entry.key, entry.value);
      }
      await turn.attach(docs.keys.toList());
    }

    registerCandidateStudy(
        prepare: prepare,
        search: (query) async => (await turn.search(query)).output!,
        indexUnselected: (file, markdown, term) async {
          await ingest(file, markdown);
          final result = await service().retrieve(
              scope: RetrievalFilesScope([file]), query: term, limit: 1);
          expect(result.rankedHits.single.fileId, file);
        },
        probe: () => probe,
        matchCount: () => matches,
        strictOrder: _strictTop3);

    test(
        'retains the published strict ordering and improves the natural question',
        () async {
      await prepare(lexicalCorpus);
      var preserved = 0, top1 = 0, top3 = 0;
      var reciprocal = 0.0, recall = 0.0;
      for (final q in judgedQueries) {
        final strict = await service().retrieve(
            scope: RetrievalFilesScope(turn.files), query: q.text, limit: 3);
        final original = strict.rankedHits;
        expect(
            original
                .map((h) => '${h.fileId}/${h.partOrdinal}/${h.windowOrdinal}'),
            _strictTop3[q.id],
            reason: q.id);
        final before = matches;
        final result = await turn.search(q.text);
        expect(result.failure, isNull, reason: q.id);
        expect(result.receipt.knownEffect, CapabilityEffect.none);
        final hits = result.output!.rankedHits;
        expect(result.output!.perFileIssues, isEmpty);
        expect(matches - before, inInclusiveRange(1, 2), reason: q.id);
        if (original.isNotEmpty) {
          expect(matches - before, 1, reason: q.id);
          expect(hits.map(retrievalHitValues), original.map(retrievalHitValues),
              reason: q.id);
        }
        if (q.gold.isEmpty) {
          expect(hits.length, lessThanOrEqualTo(original.length), reason: q.id);
          continue;
        }
        final found = <GoldPassage>{};
        int? first;
        for (final (i, hit) in hits.indexed) {
          final gold = q.gold.where((p) =>
              p.fileId == hit.fileId &&
              hit.content.contains(p.excerpt) &&
              (!p.heading || hit.contentKind == RetrievalContentKind.heading));
          if (gold.isNotEmpty) {
            first ??= i + 1;
            found.addAll(gold);
          }
        }
        if (first != null) {
          top3++;
          if (first == 1) top1++;
          reciprocal += 1 / first;
        }
        recall += found.length / q.gold.length;
        if (q.id == 'natural-question') {
          expect(matches - before, 2);
          expect(first, inInclusiveRange(1, 3));
          expect(found, containsAll(q.gold));
          stdout.writeln(
              'ASSISTANT_LEXICAL natural first=$first evidence=${found.length}');
        } else if (original.isNotEmpty && first != null) {
          preserved++;
          expect(found, containsAll(q.gold), reason: q.id);
        }
      }
      expect(preserved, 13);
      final n = judgedQueries.where((q) => q.gold.isNotEmpty).length;
      stdout.writeln('ASSISTANT_LEXICAL answerable=$n top1=$top1 top3=$top3 '
          'mrr=${reciprocal / n} recall=${recall / n} preserved=$preserved');
      for (final query in invalidQueries.values) {
        final before = matches;
        expect((await turn.search(query)).failure,
            CapabilityFailure.invalidRequest);
        expect(matches, before);
      }
      final before = matches;
      final fallback = await semantic().search(
          scope: RetrievalFilesScope(turn.files),
          query: _natural.text,
          limit: 3,
          space: corpusFixtureSpace,
          request: SemanticRequest(),
          allowLexicalFallback: true);
      expect(fallback.strategy, SemanticEffectiveStrategy.lexicalV1);
      expect(fallback.hits, isEmpty);
      expect(matches - before, 1);
    });

    test(
        'held-out questions outrank near distractors and respect negative ceilings',
        () async {
      await prepare(heldOutDocuments);
      for (final q in heldOutAnswers) {
        final before = matches;
        final hits = (await turn.search(q.query)).output!.rankedHits;
        final first = hits.indexWhere(
            (h) => h.fileId == q.file && h.content.contains(q.excerpt));
        final distractor = hits.indexWhere((h) => h.fileId == q.distractor);
        expect(matches - before, 2);
        expect(first, inInclusiveRange(0, 2));
        expect(distractor == -1 || first < distractor, isTrue);
        stdout.writeln('ASSISTANT_LEXICAL holdout=${q.file} first=${first + 1} '
            'distractor=${distractor < 0 ? null : distractor + 1}');
      }
      for (final (i, q) in heldOutUnanswerable.indexed) {
        final hits = (await turn.search(q.query)).output!.rankedHits;
        expect(hits.length, lessThanOrEqualTo(q.allowedFiles.length));
        expect(hits.every((h) => q.allowedFiles.contains(h.fileId)), isTrue);
        stdout
            .writeln('ASSISTANT_LEXICAL negative=$i candidates=${hits.length}');
      }
    });

    test('a failed file suppresses retry across the healthy empty subset',
        () async {
      await prepare({'other': '纸张', 'weather': lexicalCorpus['weather']!});
      final db = await DatabaseHelper.instance.database;
      await db.execute(
          '''CREATE TRIGGER fixture_build_stop BEFORE INSERT ON retrieval_index_builds
          WHEN NEW.file_id = 'other' BEGIN SELECT RAISE(ABORT, 'fixture'); END''');
      final result = await turn.search(_natural.text);
      expect(matches, 1);
      expect(result.output!.rankedHits, isEmpty);
      expect(result.output!.perFileIssues.single.code,
          RetrievalFileIssueCode.indexBuildFailed);
      expect(result.receipt.knownEffect, CapabilityEffect.derivedCache);
    });

    test('a verified file with ordinary unsupported parts can still retry',
        () async {
      await prepare({
        'weather': '${lexicalCorpus['weather']}\n\n![excluded](data:,unused)'
      });
      final result = await turn.search(_natural.text);
      expect(matches, 2);
      expect(result.output!.rankedHits.first.content,
          contains(_natural.gold.single.excerpt));
      expect(result.output!.perFileIssues.single.code,
          RetrievalFileIssueCode.unsupportedContentExcluded);
    });

    test('cancellation at the last SQLite revision await blocks MATCH',
        () async {
      await prepare({'weather': lexicalCorpus['weather']!});
      final cancel = Completer<void>();
      final observe = probe.inspectQuery!;
      var revisions = 0;
      probe.inspectQuery = (sql) {
        observe(sql);
        if (sql == 'PRAGMA data_version' && ++revisions == 2) cancel.complete();
      };
      final result = await turn.search(_natural.text,
          cancellation: cancel.future, isCancelled: () => cancel.isCompleted);
      expect(revisions, 2);
      expect(result.failure, CapabilityFailure.cancelled);
      expect(result.output, isNull);
      expect(result.receipt.knownEffect, CapabilityEffect.derivedCache);
      await (await DatabaseHelper.instance.database)
          .transaction((txn) => txn.rawQuery('SELECT 1'));
      expect(matches, 1);
    });

    for (final cause in ['cancel', 'deadline', 'revoke']) {
      test(
          '$cause while the live SQLite grant is waiting blocks the second MATCH',
          () async {
        await prepare({'weather': lexicalCorpus['weather']!});
        final waiting = Completer<void>(), resume = Completer<void>();
        final cancel = Completer<void>(), settledGate = Completer<void>();
        final pending = turn.search(_natural.text,
            cancellation: cancel.future,
            deadline: cause == 'deadline'
                ? DateTime.now().add(const Duration(seconds: 4))
                : null, onRetryGrant: (allowed) async {
          waiting.complete();
          await resume.future;
          settledGate.complete();
          return allowed && cause != 'revoke';
        });
        await waiting.future.timeout(const Duration(seconds: 3));
        expect(matches, 1);
        if (cause == 'cancel') cancel.complete();
        if (cause == 'revoke') resume.complete();
        final result = await pending;
        expect(
            result.failure,
            switch (cause) {
              'cancel' => CapabilityFailure.cancelled,
              'deadline' => CapabilityFailure.deadlineExceeded,
              _ => CapabilityFailure.retrievalAccessDenied,
            });
        expect(result.output, isNull);
        expect(result.receipt.knownEffect, CapabilityEffect.derivedCache);
        if (!resume.isCompleted) resume.complete();
        await settledGate.future;
        // Drain the internal handler continuations after the outer Future.any
        // has returned, then put a real read behind any wrongly enqueued MATCH.
        await Future<void>.delayed(Duration.zero);
        await (await DatabaseHelper.instance.database)
            .transaction((txn) => txn.rawQuery('SELECT 1'));
        expect(matches, 1);
      });
    }

    for (final change in [
      'detach',
      'withdraw',
      'replace',
      'reparse',
      'unrelated'
    ]) {
      test('queued $change after a successful grant blocks the second MATCH',
          () async {
        // The mutation targets the other file, which has no matching body.
        await prepare({'weather': lexicalCorpus['weather']!, 'other': '纸张'});
        final db = await DatabaseHelper.instance.database;
        final holding = Completer<void>(), release = Completer<void>();
        final queued = Completer<void>();
        late Future<void> writer;
        var grantReturning = false;
        final pending = turn.search(_natural.text, isCancelled: () {
          if (grantReturning && !queued.isCompleted) queued.complete();
          return false;
        }, onRetryGrant: (allowed) async {
          expect(allowed, isTrue);
          writer = db.transaction((txn) async {
            holding.complete();
            await release.future;
            switch (change) {
              case 'detach':
                await txn.delete('conversation_files',
                    where: 'file_id = ?', whereArgs: ['other']);
              case 'withdraw':
                await txn.delete('retrieval_index_heads',
                    where: 'file_id = ?', whereArgs: ['other']);
              case 'replace':
                final build = Map<String, Object?>.of((await txn.query(
                        'retrieval_index_builds',
                        where: 'file_id = ?',
                        whereArgs: ['other']))
                    .single);
                await txn.delete('retrieval_index_builds',
                    where: 'file_id = ?', whereArgs: ['other']);
                build['build_id'] = 'other-visible-build';
                build['chunk_digest'] = 'b' * 64;
                build['chunk_count'] = 0;
                await txn.insert('retrieval_index_builds', build);
                await txn.insert('retrieval_index_heads',
                    {'file_id': 'other', 'build_id': build['build_id']});
              case 'reparse':
                await txn.update(
                    'parsed_artifacts', {'payload_sha256': 'f' * 64},
                    where: 'file_id = ?', whereArgs: ['other']);
              case 'unrelated':
                await txn.update('conversations', {'title': 'Other title'});
            }
          });
          await holding.future;
          grantReturning = true;
          return allowed;
        });
        try {
          await queued.future.timeout(const Duration(seconds: 5));
          // The retry has returned from the live gate and reached the database
          // queue. The writer holds the connection until after that checkpoint.
          expect(matches, 1);
        } finally {
          release.complete();
        }
        await writer;
        final result = await pending;
        expect(matches, 1);
        expect(result.receipt.knownEffect, CapabilityEffect.derivedCache);
        if (change == 'detach') {
          expect(result.failure, CapabilityFailure.accessDenied);
          expect(result.output, isNull);
        } else {
          expect(result.failure, isNull);
          expect(result.output!.rankedHits, isEmpty);
          final issues = result.output!.perFileIssues;
          if (change == 'unrelated') {
            expect(issues, isEmpty);
          } else {
            expect(issues.single.fileId, 'other');
            expect(
                issues.single.code,
                change == 'reparse'
                    ? RetrievalFileIssueCode.sourceChanged
                    : RetrievalFileIssueCode.indexBuildFailed);
          }
        }
      });
    }
  });
}

final class _Turn {
  _Turn(this.service, this.conversations);
  final RetrievalService service;
  final ConversationService conversations;
  late final List<String> files;
  late final RetrievalEgressGrant grant;

  Future<void> attach(List<String> ids) async {
    files = ids;
    final slice = await conversations.startWithUserMessage(
        scope: ConversationScope.global(),
        content: 'fixture request',
        fileIds: files);
    grant = RetrievalEgressGrant(
        agentTurnRequestId: 'fixture-turn',
        conversationId: slice.conversation.conversationId,
        sourceUserMessageId: slice.messages.single.messageId,
        providerProfileId: 'fixture-provider',
        approvedFileIds: files);
  }

  Future<CapabilityResult<RetrievalResult>> search(
    String query, {
    Future<bool> Function(bool allowed)? onRetryGrant,
    Future<void>? cancellation,
    bool Function()? isCancelled,
    DateTime? deadline,
  }) {
    final executor = CapabilityExecutor(
        ApplicationCapabilityRegistry([retrievalCapability(service)]));
    var liveChecks = 0;
    Future<bool> liveGrant() async {
      liveChecks++;
      final latest = await conversations.loadConversation(
          conversationId: grant.conversationId);
      final current = await AgentRetrievalToolProjection(retrieval: service)
          .effectiveFileIds(
              scope: latest.conversation.scope,
              conversationFileIds: latest.files.map((f) => f.fileId).toList());
      final lastUser = latest.messages
          .lastWhere((m) => m.role == ConversationMessageRole.user);
      final allowed = grant.permits(
          turnRequestId: grant.agentTurnRequestId,
          conversationId: latest.conversation.conversationId,
          sourceUserMessageId: lastUser.messageId,
          providerProfileId: 'fixture-provider',
          currentFileIds: current);
      return liveChecks == 2 && onRetryGrant != null
          ? onRetryGrant(allowed)
          : allowed;
    }

    return executor.execute(
        retrieveFileContent,
        RetrieveFileContentInput(query: query, fileIds: files, limit: 3),
        CapabilityContext(
            principal: CapabilityPrincipal.builtInAgent,
            capabilities: [retrieveFileContent],
            permissions: [CapabilityPermission.read],
            scope: ConversationScope.global(),
            authorizedScope: ConversationScope.global(),
            turnRequestId: grant.agentTurnRequestId,
            sourceConversationId: grant.conversationId,
            sourceMessageId: grant.sourceUserMessageId,
            providerProfileId: grant.providerProfileId,
            retrievalGrant: grant,
            currentFileIds: files,
            serializationAllowed: liveGrant,
            cancellationSignal: cancellation,
            isCancelled: isCancelled,
            deadline: deadline));
  }
}
