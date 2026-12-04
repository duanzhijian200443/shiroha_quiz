import 'package:flutter_test/flutter_test.dart';
import 'package:shiroha_quiz/application/retrieval/retrieval.dart';
import 'package:shiroha_quiz/application/retrieval/semantic_retrieval_service.dart';

import 'semantic_retrieval_fixture.dart';

Matcher _failsWith(SemanticFailure failure) => throwsA(
    isA<SemanticException>().having((e) => e.failure, 'failure', failure));

void _expectEffects(TeaFixture fixture,
    {required int documents,
    required int queries,
    int reads = 0,
    int releases = 0}) {
  expect(fixture.encoder.documents, hasLength(documents));
  expect(fixture.encoder.queries, hasLength(queries));
  expect(fixture.index.reads, reads);
  expect(
      fixture.deliveries.values.expand((calls) => calls), hasLength(releases));
}

void main() {
  group('verified projection and ranking', () {
    for (final reordered in [false, true]) {
      for (final limit in [2, 6]) {
        test('tea ranking for limit $limit and reordered replies $reordered',
            () async {
          final fixture = TeaFixture(withExcludedContent: ['B']);
          fixture.encoder.reverse = reordered;
          final result = await fixture.search(query: '  茗  ', limit: limit);

          expect(result.strategy, SemanticEffectiveStrategy.semantic);
          expect(result.fallbackReason, isNull);
          expect(
              result.frozenScope.files.map((file) => file.fileId), ['A', 'B']);
          expect(result.issues.map((issue) => (issue.fileId, issue.code)),
              [('B', RetrievalFileIssueCode.unsupportedContentExcluded)]);
          expect(fixture.encoder.documents.map((b) => b.texts), [
            ['红茶', '绿茶'],
            ['白茶', '乌龙'],
            ['清水', '岩石']
          ]);
          expect(fixture.encoder.queries.single.texts, ['茗']);
          expect(fixture.encoder.maxOutstanding, 1);
          expect(fixture.source.verified.toSet(), {'A', 'B'});
          _expectEffects(fixture, documents: 3, queries: 1);

          final order = [
            ('A', 0, '红茶', 1.0),
            ('A', 1, '绿茶', 1.0),
            ('B', 0, '白茶', 1.0),
            ('B', 1, '乌龙', 0.6),
            ('B', 2, '清水', 0.0),
            ('B', 3, '岩石', -1.0),
          ];
          expect(result.hits, hasLength(limit));
          for (var i = 0; i < limit; i++) {
            final hit = result.hits[i];
            final (file, ordinal, text, score) = order[i];
            expect((hit.chunk.fileId, hit.chunk.ordinal, hit.chunk.content),
                (file, ordinal, text));
            expect(hit.chunk.sourceRef.sourceId,
                fixture.source.snapshot(file).artifactId);
            expect(hit.chunk.locator, 'document/part:$ordinal/window:0');
            expect(hit.score, closeTo(score, 1e-15));
            expect(hit.embeddingScore, hit.score);
            expect(hit.lexicalScore, isNull);
          }
        });
      }
    }

    test('only raw content preserves exclusion and never sends or releases',
        () async {
      final fixture = TeaFixture(
          documents: {'A': []},
          fileIds: ['A'],
          withExcludedContent: ['A'],
          remote: true);
      fixture.authority.consents.clear();
      final result =
          await fixture.search(recipient: fixture.receiver('answer'));
      expect(result.hits, isEmpty);
      expect(result.issues.map((issue) => (issue.fileId, issue.code)),
          [('A', RetrievalFileIssueCode.unsupportedContentExcluded)]);
      _expectEffects(fixture, documents: 0, queries: 0);
    });

    test('empty scope fails without work', () async {
      final fixture = TeaFixture(fileIds: []);
      await expectLater(fixture.search(fallback: true),
          _failsWith(SemanticFailure.scopeEmpty));
      _expectEffects(fixture, documents: 0, queries: 0);
    });
  });

  test('a denied selection performs zero membership reads', () async {
    final fixture = TeaFixture(remote: true);
    fixture.authority.canReadSelection = false;
    await expectLater(fixture.search(fallback: true),
        _failsWith(SemanticFailure.accessDenied));
    expect(fixture.authority.membershipReads, 0);
    _expectEffects(fixture, documents: 0, queries: 0);
  });

  group('remote admission and release', () {
    for (final denied in [
      'document consent',
      'query consent',
      'embedding recipient',
    ]) {
      test('cold preflight rejects $denied before any input', () async {
        final fixture = TeaFixture(remote: true);
        switch (denied) {
          case 'document consent':
            fixture.authority.consents.remove(EmbeddingRole.document);
          case 'query consent':
            fixture.authority.consents.remove(EmbeddingRole.query);
          case 'embedding recipient':
            fixture.authority.consentFor = otherSpace;
        }
        await expectLater(
            fixture.search(
                fallback: true, recipient: fixture.receiver('answer')),
            _failsWith(SemanticFailure.accessDenied));
        _expectEffects(fixture, documents: 0, queries: 0);
      });
    }

    test(
        'every remote dispatch and final recipient obtains fresh verified files',
        () async {
      final fixture = TeaFixture(remote: true);
      // Start a new observation interval at every actual send.
      final verifiedAtSend = <Set<String>>[];
      fixture.encoder.onEntry = (_) {
        verifiedAtSend.add(fixture.source.verified.toSet());
        fixture.source.verified.clear();
      };
      final result =
          await fixture.search(recipient: fixture.receiver('answer'));
      expect(verifiedAtSend, List.filled(4, {'A', 'B'}));
      expect(fixture.source.verified.toSet(), {'A', 'B'});
      expect(fixture.deliveries.keys, ['answer']);
      final sent = fixture.deliveries['answer']!.single;
      expect(
          sent.map((h) => (h.fileId, h.chunkId, h.content, h.score)),
          result.hits.map((h) =>
              (h.chunk.fileId, h.chunk.chunkId, h.chunk.content, h.score)));
      _expectEffects(fixture, documents: 3, queries: 1, releases: 1);
    });

    test('local inputs require no remote embedding consents', () async {
      final fixture = TeaFixture();
      fixture.authority.consents.clear();
      final result = await fixture.search();
      expect(result.hits, hasLength(6));
      _expectEffects(fixture, documents: 3, queries: 1);
    });

    final revokeAfterFirst = <SemanticFailure, void Function(TeaFixture)>{
      SemanticFailure.accessDenied: (f) =>
          f.authority.consents.remove(EmbeddingRole.document),
      SemanticFailure.scopeChanged: (f) => f.authority.currentFiles.remove('A'),
      SemanticFailure.selectionChanged: (f) =>
          f.authority.selected = otherSpace,
      SemanticFailure.sourceChanged: (f) => f.source.put('A', ['红茶', '绿茶']),
      SemanticFailure.artifactCorrupt: (f) => f.source.corruptBytes('A'),
    };
    for (final change in revokeAfterFirst.entries) {
      test(
          'last asynchronous source check withholds next batch on ${change.key.name}',
          () async {
        final fixture = TeaFixture(remote: true);
        final lastRead = Checkpoint();
        fixture.source.afterVerify = (id) async {
          if (id == 'B' && fixture.encoder.documents.length == 1) {
            await lastRead.pause();
          }
        };
        final search = fixture.search(
            fallback: true, recipient: fixture.receiver('answer'));
        await lastRead.untilEntered(search);
        change.value(fixture);
        lastRead.release();
        await expectLater(search, _failsWith(change.key));
        _expectEffects(fixture, documents: 1, queries: 0);
      });
    }

    for (final completedDocuments in [1, 3]) {
      test(
          'same-tuple sidecar damage after D=$completedDocuments blocks next send',
          () async {
        final fixture = TeaFixture(remote: true);
        final frozen = fixture.source.snapshot('A');
        fixture.source.beforeRead = (id) {
          if (id == 'A' &&
              fixture.encoder.queries.isEmpty &&
              fixture.encoder.documents.length == completedDocuments) {
            fixture.source.corruptBytes('A');
          }
        };
        await expectLater(
            fixture.search(
                fallback: true, recipient: fixture.receiver('answer')),
            _failsWith(SemanticFailure.artifactCorrupt));
        expect(frozen.sameGeneration(fixture.source.snapshot('A')), isTrue);
        _expectEffects(fixture, documents: completedDocuments, queries: 0);
      });
    }

    test('query consent can be withdrawn during the final F1 await before Q',
        () async {
      final fixture = TeaFixture(remote: true);
      final lastRead = Checkpoint();
      fixture.source.afterVerify = (id) async {
        if (id == 'B' &&
            fixture.encoder.documents.length == 3 &&
            fixture.encoder.queries.isEmpty) {
          await lastRead.pause();
        }
      };
      final search =
          fixture.search(fallback: true, recipient: fixture.receiver('answer'));
      await lastRead.untilEntered(search);
      fixture.authority.consents.remove(EmbeddingRole.query);
      lastRead.release();
      await expectLater(search, _failsWith(SemanticFailure.accessDenied));
      _expectEffects(fixture, documents: 3, queries: 0);
    });

    test('revoked query consent during Q withholds all hit bodies', () async {
      final fixture = TeaFixture(remote: true);
      final query = Checkpoint();
      fixture.encoder.onEntry = (batch) async {
        if (batch.role == EmbeddingRole.query) await query.pause();
      };
      final search =
          fixture.search(fallback: true, recipient: fixture.receiver('answer'));
      await query.untilEntered(search);
      fixture.authority.consents.remove(EmbeddingRole.query);
      query.release();
      await expectLater(search, _failsWith(SemanticFailure.accessDenied));
      _expectEffects(fixture, documents: 3, queries: 1);
    });

    test(
        'embedding consents cannot release to a changed answer recipient after verification',
        () async {
      final fixture = TeaFixture(remote: true);
      final lastRead = Checkpoint();
      fixture.source.afterVerify = (id) async {
        if (id == 'B' && fixture.encoder.queries.isNotEmpty) {
          await lastRead.pause();
        }
      };
      final search =
          fixture.search(fallback: true, recipient: fixture.receiver('answer'));
      await lastRead.untilEntered(search);
      fixture.authority.allowedRecipient = 'different-answer';
      lastRead.release();
      await expectLater(search, _failsWith(SemanticFailure.accessDenied));
      _expectEffects(fixture, documents: 3, queries: 1);
    });

    test('a cancelled last source check cannot dispatch after resuming',
        () async {
      final fixture = TeaFixture(remote: true);
      final request = SemanticRequest();
      final lastRead = Checkpoint();
      fixture.source.afterVerify = (id) async {
        if (id == 'B' && fixture.encoder.documents.length == 1) {
          await lastRead.pause();
        }
      };
      final search = fixture.search(
          request: request,
          fallback: true,
          recipient: fixture.receiver('answer'));
      await lastRead.untilEntered(search);
      final assertion =
          expectLater(search, _failsWith(SemanticFailure.cancelled));
      var drained = false;
      final closed = request.close().then((_) => drained = true);
      await Future<void>.delayed(Duration.zero);
      expect(drained, isFalse);
      lastRead.release();
      await assertion;
      await closed;
      _expectEffects(fixture, documents: 1, queries: 0);
    });

    test('closing a paused document send joins it without starting more work',
        () async {
      final fixture = TeaFixture(remote: true);
      final request = SemanticRequest();
      final send = Checkpoint();
      fixture.encoder.onEntry = (_) => send.pause();
      final search = fixture.search(
          request: request,
          fallback: true,
          recipient: fixture.receiver('answer'));
      await send.untilEntered(search);
      final assertion =
          expectLater(search, _failsWith(SemanticFailure.cancelled));
      var drained = false;
      final close = request.close().then((_) => drained = true);
      final duplicateClose = request.close();
      await Future<void>.delayed(Duration.zero);
      expect(drained, isFalse);
      final readsAtClose = fixture.source.verified.length;
      send.release();
      await assertion;
      await Future.wait([close, duplicateClose]);
      expect(fixture.source.verified, hasLength(readsAtClose));
      _expectEffects(fixture, documents: 1, queries: 0);
    });

    test(
        'query settlement at the deadline releases no hits and starts no fallback',
        () async {
      final fixture = TeaFixture(remote: true);
      var now = DateTime.utc(2026);
      final deadline = now.add(const Duration(seconds: 5));
      final request = SemanticRequest(clock: () => now, deadline: deadline);
      final query = Checkpoint();
      fixture.encoder.onEntry = (batch) async {
        if (batch.role == EmbeddingRole.query) await query.pause();
      };
      final search = fixture.search(
          request: request,
          fallback: true,
          recipient: fixture.receiver('answer'));
      await query.untilEntered(search);
      now = deadline;
      query.release();
      await expectLater(search, _failsWith(SemanticFailure.deadlineExceeded));
      _expectEffects(fixture, documents: 3, queries: 1);
    });
  });

  group('fallback', () {
    test('the semantic entry defaults to no lexical fallback', () async {
      final fixture = TeaFixture(encoderAvailable: false);
      await expectLater(
          fixture.service.search(
              scope: fixture.scope,
              query: '红茶',
              space: teaSpace,
              request: SemanticRequest()),
          _failsWith(SemanticFailure.embeddingUnavailable));
      _expectEffects(fixture, documents: 0, queries: 0);
    });

    for (final failure in [
      SemanticFailure.embeddingUnavailable,
      SemanticFailure.embeddingTemporarilyUnavailable,
    ]) {
      for (final allow in [false, true]) {
        test(
            '${failure.name} with fallback $allow observes one settled decision',
            () async {
          final missing = failure == SemanticFailure.embeddingUnavailable;
          final fixture = TeaFixture(encoderAvailable: !missing, remote: true);
          fixture.encoder.onEntry = (_) => throw SemanticException(failure);
          final search = fixture.search(
              query: '  红茶 ',
              fallback: allow,
              recipient: fixture.receiver('answer'));
          if (allow) {
            final result = await search;
            expect(result.strategy, SemanticEffectiveStrategy.lexicalV1);
            expect(result.fallbackReason, failure);
            expect(
                result.hits.map((h) => (
                      h.chunk.content,
                      h.score,
                      h.lexicalScore,
                      h.embeddingScore
                    )),
                [('红茶', 2.0, 2.0, null)]);
            expect(fixture.index.expression, '("红茶")');
            final seen = fixture.index.searched!;
            expect(seen.map((s) => s.fileId), ['A', 'B']);
            expect(
                seen.every(
                    (s) => s.sameGeneration(fixture.source.snapshot(s.fileId))),
                isTrue);
          } else {
            await expectLater(search, _failsWith(failure));
          }
          _expectEffects(fixture,
              documents: missing ? 0 : 1,
              queries: 0,
              reads: allow ? 1 : 0,
              releases: allow ? 1 : 0);
        });
      }
    }

    test('temporary query failure retains earlier sends and may fallback once',
        () async {
      final fixture = TeaFixture(remote: true);
      fixture.encoder.onEntry = (batch) {
        if (batch.role == EmbeddingRole.query) {
          throw const SemanticException(
              SemanticFailure.embeddingTemporarilyUnavailable);
        }
      };
      final result = await fixture.search(query: '红茶', fallback: true);
      expect(result.fallbackReason,
          SemanticFailure.embeddingTemporarilyUnavailable);
      _expectEffects(fixture, documents: 3, queries: 1, reads: 1);
    });

    test(
        'post-admission unavailability and unknown egress never trigger fallback',
        () async {
      for (final failure in [
        SemanticFailure.embeddingUnavailable,
        SemanticFailure.outcomeUnknown
      ]) {
        final fixture = TeaFixture(remote: true);
        fixture.encoder.onEntry = (_) => throw SemanticException(failure);
        await expectLater(
            fixture.search(
                fallback: true, recipient: fixture.receiver('answer')),
            _failsWith(SemanticFailure.outcomeUnknown));
        _expectEffects(fixture, documents: 1, queries: 0);
      }
    });

    test('malformed documents and malformed query reject the complete search',
        () async {
      for (final bad in ['绿茶', '茗']) {
        final fixture = TeaFixture();
        fixture.encoder.vectorFor = (text) => text == bad ? [0, 0] : [1, 0];
        await expectLater(
            fixture.search(
                fallback: true, recipient: fixture.receiver('answer')),
            _failsWith(SemanticFailure.invalidEmbedding));
        _expectEffects(fixture,
            documents: bad == '茗' ? 3 : 1, queries: bad == '茗' ? 1 : 0);
      }
    });

    test('a missing current file before lexical entry cannot be provisioned',
        () async {
      final fixture = TeaFixture(encoderAvailable: false);
      fixture.source.remove('B');
      await expectLater(
          fixture.search(fallback: true, recipient: fixture.receiver('answer')),
          _failsWith(SemanticFailure.artifactMissing));
      _expectEffects(fixture, documents: 0, queries: 0);
    });

    test('authority loss when a temporary send settles blocks fallback entry',
        () async {
      final fixture = TeaFixture(remote: true);
      final send = Checkpoint();
      fixture.encoder.onEntry = (_) async {
        await send.pause();
        throw const SemanticException(
            SemanticFailure.embeddingTemporarilyUnavailable);
      };
      final search =
          fixture.search(fallback: true, recipient: fixture.receiver('answer'));
      await send.untilEntered(search);
      fixture.authority.currentFiles.remove('B');
      send.release();
      await expectLater(search, _failsWith(SemanticFailure.scopeChanged));
      _expectEffects(fixture, documents: 1, queries: 0);
    });

    final afterEntry = <SemanticFailure, void Function(TeaFixture)>{
      SemanticFailure.sourceChanged: (f) => f.source.put('B', ['新一代']),
      SemanticFailure.artifactCorrupt: (f) => f.source.corruptBytes('B'),
      SemanticFailure.accessDenied: (f) => f.authority.allowedRecipient = null,
      SemanticFailure.fallbackUnverified: (_) =>
          throw const SemanticException(SemanticFailure.fallbackUnverified),
      SemanticFailure.resourceLimit: (_) =>
          throw const SemanticException(SemanticFailure.resourceLimit),
    };
    for (final change in afterEntry.entries) {
      test(
          'after lexical entry ${change.key.name} causes one read and zero releases',
          () async {
        final fixture = TeaFixture(encoderAvailable: false);
        final read = Checkpoint();
        fixture.index.onRead = () async {
          await read.pause();
          change.value(fixture);
        };
        final search = fixture.search(
            query: '红茶', fallback: true, recipient: fixture.receiver('answer'));
        await read.untilEntered(search);
        expect(fixture.index.reads, 1);
        read.release();
        await expectLater(search, _failsWith(change.key));
        _expectEffects(fixture, documents: 0, queries: 0, reads: 1);
      });
    }
  });

  group('offline profile limits', () {
    test('pre-trim scalar bound counts supplementary characters once',
        () async {
      final text = '🍵' * 198;
      final fixture = TeaFixture();
      await fixture.search(query: ' $text ');
      expect(fixture.encoder.queries.single.texts, [text]);
      for (final (query, failure) in [
        (' $text  ', SemanticFailure.resourceLimit),
        (' \t ', SemanticFailure.invalidRequest),
      ]) {
        final rejected = TeaFixture();
        await expectLater(
            rejected.search(query: query, fallback: true), _failsWith(failure));
        _expectEffects(rejected, documents: 0, queries: 0);
      }
    });

    test('64 files are admitted and the 65th fails before encoding', () async {
      for (final count in [64, 65]) {
        final documents = {for (var i = 0; i < count; i++) 'f$i': <String>[]};
        final fixture =
            TeaFixture(documents: documents, fileIds: documents.keys.toList());
        final search = fixture.search(fallback: true);
        if (count == 64) {
          expect((await search).frozenScope.files, hasLength(64));
        } else {
          await expectLater(search, _failsWith(SemanticFailure.resourceLimit));
        }
        _expectEffects(fixture, documents: 0, queries: 0);
      }
    });

    test('17 chunks use batches of sixteen and one, with default top eight',
        () async {
      final fixture = TeaFixture(documents: {
        'A': List.generate(8, (i) => 'a$i'),
        'B': List.generate(9, (i) => 'b$i'),
      }, limits: const SemanticLimits(batchSize: 16));
      final result = await fixture.service.search(
          scope: fixture.scope,
          query: '茗',
          space: teaSpace,
          request: SemanticRequest());
      expect(fixture.encoder.documents.map((b) => b.texts.length), [16, 1]);
      expect(fixture.encoder.maxOutstanding, 1);
      expect(result.hits.map((hit) => hit.chunk.content),
          List.generate(8, (i) => 'a$i'));
      _expectEffects(fixture, documents: 2, queries: 1);
    });

    test('top-k admits limits 1 and 20 and rejects 0 and 21', () async {
      for (final limit in [1, 20, 0, 21]) {
        final fixture = TeaFixture(
            documents: {'A': List.filled(21, '同分')},
            fileIds: ['A'],
            limits: const SemanticLimits(batchSize: 16));
        final search = fixture.search(limit: limit, fallback: true);
        if (limit == 1 || limit == 20) {
          expect((await search).hits.map((hit) => hit.chunk.ordinal),
              List.generate(limit, (i) => i));
          _expectEffects(fixture, documents: 2, queries: 1);
        } else {
          await expectLater(search, _failsWith(SemanticFailure.invalidRequest));
          _expectEffects(fixture, documents: 0, queries: 0);
        }
      }
    });

    test('preflights 256 and 257 projected chunks across files', () async {
      for (final count in [256, 257]) {
        final fixture = TeaFixture(documents: {
          'A': List.filled(128, '甲'),
          'B': List.filled(count - 128, '乙'),
        }, limits: const SemanticLimits(batchSize: 16));
        final search = fixture.search(limit: 1, fallback: true);
        if (count == 256) {
          expect((await search).hits.single.chunk.content, '甲');
          _expectEffects(fixture, documents: 16, queries: 1);
        } else {
          await expectLater(search, _failsWith(SemanticFailure.resourceLimit));
          _expectEffects(fixture, documents: 0, queries: 0);
        }
      }
    });

    test('document-input bytes aggregate across files before the first encode',
        () async {
      for (final maxBytes in [12, 11]) {
        final fixture = TeaFixture(documents: {
          'A': ['红茶'],
          'B': ['绿茶']
        }, limits: SemanticLimits(batchSize: 2, maxDocumentBytes: maxBytes));
        final search = fixture.search(
            fallback: true, recipient: fixture.receiver('answer'));
        if (maxBytes == 12) {
          expect((await search).hits, hasLength(2));
          _expectEffects(fixture, documents: 1, queries: 1, releases: 1);
        } else {
          await expectLater(search, _failsWith(SemanticFailure.resourceLimit));
          _expectEffects(fixture, documents: 0, queries: 0);
        }
      }
    });

    test(
        'one MiB of document input is admitted and one extra byte sends nothing',
        () async {
      // 218 complete 4,800-byte paragraphs and 2,176 bytes in the last one.
      final paragraph = '🍵' * 1200;
      for (final suffix in ['', 'x']) {
        final fixture = TeaFixture(documents: {
          'A': List.filled(109, paragraph),
          'B': [...List.filled(109, paragraph), '${'🍵' * 544}$suffix'],
        }, limits: const SemanticLimits());
        final search = fixture.search(limit: 1, fallback: true);
        if (suffix.isEmpty) {
          expect((await search).hits.single.chunk.content, paragraph);
          _expectEffects(fixture, documents: 14, queries: 1);
        } else {
          await expectLater(search, _failsWith(SemanticFailure.resourceLimit));
          _expectEffects(fixture, documents: 0, queries: 0);
        }
      }
    });

    test('the default result byte cap releases all 24000 bytes or no prefix',
        () async {
      final paragraph = '🍵' * 1000;
      for (final suffix in ['', 'x']) {
        final fixture = TeaFixture(documents: {
          'A': List.filled(3, paragraph),
          'B': [paragraph, paragraph, '$paragraph$suffix'],
        }, limits: const SemanticLimits());
        final search = fixture.search(
            fallback: true, recipient: fixture.receiver('answer'));
        if (suffix.isEmpty) {
          expect((await search).hits, hasLength(6));
          _expectEffects(fixture, documents: 1, queries: 1, releases: 1);
        } else {
          await expectLater(search, _failsWith(SemanticFailure.resourceLimit));
          expect(fixture.index.reads, 0);
          expect(fixture.deliveries, isEmpty);
        }
      }
    });

    test('per-hit and aggregate UTF-8 caps release a complete top-k or zero',
        () async {
      for (final (perHit, total, succeeds) in [
        (6, 12, true),
        (5, 12, false),
        (6, 11, false)
      ]) {
        final fixture = TeaFixture(
            documents: {
              'A': ['红茶'],
              'B': ['绿茶']
            },
            limits: SemanticLimits(
                batchSize: 2, maxHitBytes: perHit, maxResultBytes: total));
        final search = fixture.search(
            fallback: true, recipient: fixture.receiver('answer'));
        if (succeeds) {
          expect((await search).hits.map((h) => h.chunk.content), ['红茶', '绿茶']);
          _expectEffects(fixture, documents: 1, queries: 1, releases: 1);
        } else {
          await expectLater(search, _failsWith(SemanticFailure.resourceLimit));
          expect(fixture.index.reads, 0);
          expect(fixture.deliveries, isEmpty);
        }
      }
    });
  });
}
