import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:shiroha_quiz/application/retrieval/retrieval.dart';
import 'package:shiroha_quiz/application/retrieval/retrieval_ports.dart';
import 'package:shiroha_quiz/application/retrieval/retrieval_service.dart';
import 'package:shiroha_quiz/application/retrieval/semantic_embedding.dart';
import 'package:shiroha_quiz/application/retrieval/semantic_request.dart';
import 'package:shiroha_quiz/application/retrieval/strict_lexical_index.dart';
import 'package:shiroha_quiz/core/database/database_helper.dart';
import 'package:shiroha_quiz/data/repositories/retrieval_index_repository.dart';
import 'package:shiroha_quiz/domain/content/content_node.dart';
import 'package:shiroha_quiz/domain/content/rich_content.dart';
import 'package:shiroha_quiz/domain/retrieval/retrieval_chunk.dart';
import 'package:shiroha_quiz/domain/source/source_document.dart';
import 'package:shiroha_quiz/domain/source/source_part.dart';
import 'package:shiroha_quiz/domain/source/source_ref.dart';
import 'package:shiroha_quiz/services/retrieval/deterministic_source_chunker.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/retrieval_index_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(sqfliteFfiInit);

  late Database db;
  late RetrievalRuntimeProbe probe;
  late SqliteRetrievalIndexRepository index;
  final first = syntheticRetrievalSnapshot();
  final second = RetrievalArtifactSnapshot(
      fileId: 'file-2',
      artifactId: 'artifact-2',
      revision: 1,
      payloadDigest: '2' * 64,
      displayLabel: 'second.txt');
  const chunker = DeterministicSourceChunker();
  final match = buildLexicalMatchExpression('tea');
  final longBody = 'tea ${'茶' * 1150}';

  setUp(() async {
    await DatabaseHelper.resetRuntimeProfileForTesting();
    probe = RetrievalRuntimeProbe();
    databaseFactory = probe.wrap(databaseFactoryFfi);
    db = await DatabaseHelper.instance.database;
    await seedSyntheticRetrievalFile(db, first);
    await seedSyntheticRetrievalFile(db, second);
    index = SqliteRetrievalIndexRepository();
  });
  tearDown(() async {
    await DatabaseHelper.resetRuntimeProfileForTesting();
    databaseFactory = databaseFactoryFfi;
  });

  Future<List<RetrievalChunk>> indexBodies(
      RetrievalArtifactSnapshot file, List<String> bodies) async {
    final chunks = chunker
        .project(
          fileId: file.fileId,
          artifactId: file.artifactId,
          revision: file.revision,
          document: SourceDocument(
              sourceId: file.artifactId,
              displayLabel: file.displayLabel,
              parts: [
                for (var i = 0; i < bodies.length; i++)
                  SourceContentPart(
                      sourceRef: SourceRef.at(
                          sourceId: file.artifactId,
                          displayLabel: file.displayLabel,
                          point: SourcePoint.block(
                              pageNumber: 1,
                              blockId: 'part-$i',
                              readingOrder: i)),
                      role: SourceContentRole.paragraph,
                      content: RichContent(nodes: [TextNode(bodies[i])])),
              ]),
        )
        .chunks;
    await index.ensureBuild(
        snapshot: file,
        chunkerVersion: chunker.version,
        lexicalProjectionVersion: RetrievalService.lexicalProjectionVersion,
        chunks: chunks);
    return chunks;
  }

  Future<List<RetrievalHit>> strict(List<RetrievalArtifactSnapshot> files,
          Map<String, List<RetrievalChunk>> manifest,
          {StrictLexicalIndexPort? reader,
          int limit = 8,
          int hitBytes = RetrievalService.maxHitBytes,
          int resultBytes = RetrievalService.maxResultBytes,
          void Function()? check}) =>
      (reader ?? index).searchCompleteTopK(
          snapshots: files,
          chunksByFile: manifest,
          chunkerVersion: chunker.version,
          matchExpression: match,
          limit: limit,
          maxHitBytes: hitBytes,
          maxResultBytes: resultBytes,
          check: check ?? () {});

  for (final count in [6, 8]) {
    test('ordinary six-hit list with $count raw matches of 3454 bytes',
        () async {
      expect(utf8.encode(longBody), hasLength(3454));
      final a = await indexBodies(first, List.filled(3, longBody));
      final b = await indexBodies(second, List.filled(count - 3, longBody));
      final files = [second, first];
      final manifest = {first.fileId: a, second.fileId: b};
      final ordinary = await index.search(
          snapshots: files,
          matchExpression: match,
          limit: 8,
          maxHitBytes: 6000,
          maxResultBytes: 24000);
      expect(ordinary.hits, hasLength(6));
      if (count == 6) {
        final complete = await strict(files, manifest);
        expect(complete.map(retrievalHitValues),
            ordinary.hits.map(retrievalHitValues));
        expect(complete.map((hit) => hit.chunkId),
            [...a, ...b].map((chunk) => chunk.chunkId));
        expect(await strict(files, manifest, resultBytes: 20724), hasLength(6));
        await expectLater(strict(files, manifest, resultBytes: 20723),
            _fails(SemanticFailure.resourceLimit));
      } else {
        await expectLater(
            strict(files, manifest), _fails(SemanticFailure.resourceLimit));
        expect(await strict(files, manifest, limit: 6), hasLength(6));
        final legacy = _CountingLegacyIndex(index);
        var releases = 0;
        await expectLater(
            strict(files, manifest, reader: UnattestedLexicalIndex(legacy))
                .then((_) => releases++),
            _fails(SemanticFailure.fallbackUnverified));
        expect((legacy.reads, legacy.returnedHits, releases), (1, 6, 0));
      }
    });
  }

  test('a multibyte body must fit its per-hit cap before release', () async {
    final a = await indexBodies(first, [longBody]);
    final manifest = {first.fileId: a};
    final complete = await strict([first], manifest, hitBytes: 3454);
    expect(complete.single.content, longBody);
    final clipped = await index.search(
        snapshots: [first],
        matchExpression: match,
        limit: 8,
        maxHitBytes: 3453,
        maxResultBytes: 24000);
    expect(clipped.hits.single.content, isNot(longBody));
    await expectLater(strict([first], manifest, hitBytes: 3453),
        _fails(SemanticFailure.resourceLimit));
  });

  test('a zero-row file needs a matching visible zero-row build', () async {
    final a = await indexBodies(first, ['tea']);
    final manifest = {first.fileId: a, second.fileId: <RetrievalChunk>[]};
    await expectLater(strict([first, second], manifest),
        _fails(SemanticFailure.fallbackUnverified));
    await indexBodies(second, []);
    expect(
        (await strict([first, second], manifest)).single.fileId, first.fileId);
    expect(await strict([second], {second.fileId: []}), isEmpty);
  });

  test('an absent LIVE handle does not open or migrate a database', () async {
    await DatabaseHelper.resetRuntimeProfileForTesting();
    probe.reset();
    await expectLater(strict([first], {first.fileId: []}),
        _fails(SemanticFailure.fallbackUnverified));
    expect(probe.calls, 0);
  });

  for (final (label, fault, failure) in <(String, String, SemanticFailure)>[
    (
      'F1 payload tuple',
      "UPDATE parsed_artifacts SET payload_sha256 = printf('%064d',3) WHERE file_id = 'file-2'",
      SemanticFailure.sourceChanged
    ),
    (
      'visible head',
      "DELETE FROM retrieval_index_heads WHERE file_id = 'file-2'",
      SemanticFailure.fallbackUnverified
    ),
    (
      'lexical version',
      "UPDATE retrieval_index_builds SET lexical_projection_version = 'other' WHERE file_id = 'file-2'",
      SemanticFailure.fallbackUnverified
    ),
    (
      'manifest digest',
      "UPDATE retrieval_index_builds SET chunk_digest = printf('%064d',3) WHERE file_id = 'file-2'",
      SemanticFailure.fallbackUnverified
    ),
    (
      'lexical terms',
      "UPDATE retrieval_chunks SET body = 'tea' WHERE safe_content = 'water'",
      SemanticFailure.fallbackUnverified
    ),
    (
      'ordinal',
      "UPDATE retrieval_chunks SET ordinal = 700 WHERE safe_content = 'water'",
      SemanticFailure.fallbackUnverified
    ),
    (
      'source coordinate',
      "UPDATE retrieval_chunks SET end_block_id = 'wrong' WHERE safe_content = 'water'",
      SemanticFailure.fallbackUnverified
    ),
    (
      'indexed row',
      """INSERT INTO retrieval_chunks_fts(retrieval_chunks_fts,rowid,heading,body)
        SELECT 'delete',rowid,heading,body FROM retrieval_chunks WHERE safe_content = 'water'""",
      SemanticFailure.fallbackUnverified
    ),
  ]) {
    test('nonmatching file with changed $label invalidates the whole read',
        () async {
      final manifest = {
        first.fileId: await indexBodies(first, ['tea']),
        second.fileId:
            await indexBodies(second, [...List.filled(256, 'cold'), 'water'])
      };
      expect(await strict([first, second], manifest), hasLength(1));
      await db.execute(fault);
      await expectLater(strict([first, second], manifest), _fails(failure));
    });
  }

  test('deadline reached while comparing a page prevents the next SELECT',
      () async {
    final chunks = await indexBodies(first, List.filled(257, 'tea'));
    var now = DateTime.utc(2026);
    final deadline = now.add(const Duration(seconds: 1));
    final request = SemanticRequest(deadline: deadline, clock: () => now);
    probe.onLastCheckRowRead = () => now = deadline;
    var rankedQueries = 0;
    probe.inspectQuery = (sql) {
      if (sql.contains('retrieval_chunks_fts MATCH ?')) rankedQueries++;
    };

    await expectLater(
        request.run(() =>
            strict([first], {first.fileId: chunks}, check: request.check)),
        _fails(SemanticFailure.deadlineExceeded));
    expect(now, deadline);
    expect(probe.chunkCheckPageSizes, [256]);
    expect(rankedQueries, 0);
  });

  test(
      'one read transaction covers every admitted query and withdrawal stops subsequent reads',
      () async {
    final a = await indexBodies(first, ['tea']);
    final b = await indexBodies(second, List.filled(513, 'water'));
    final manifest = {first.fileId: a, second.fileId: b};
    final files = [first, second];
    final transactions = <int?>[];
    probe.afterQuery = transactions.add;
    expect(await strict(files, manifest), hasLength(1));
    expect(probe.chunkCheckPageSizes, [1, 256, 256, 1]);
    expect(transactions, isNotEmpty);
    expect(transactions.first, isNotNull);
    expect(transactions.toSet(), hasLength(1));
    final queryCount = transactions.length;
    for (var withdrawAfter = 0; withdrawAfter <= queryCount; withdrawAfter++) {
      var observed = 0;
      probe.afterQuery = (_) => observed++;
      await expectLater(
          strict(files, manifest, check: () {
            if (observed >= withdrawAfter) {
              throw const SemanticException(SemanticFailure.cancelled);
            }
          }),
          _fails(SemanticFailure.cancelled));
      expect(observed, withdrawAfter);
    }
    probe.afterQuery = null;
    for (final failure in [
      SemanticFailure.accessDenied,
      SemanticFailure.deadlineExceeded
    ]) {
      probe.reset();
      await expectLater(
          strict(files, manifest, check: () {
            if (probe.chunkCheckPageSizes.length == 3) {
              throw SemanticException(failure);
            }
          }),
          _fails(failure));
      expect(probe.chunkCheckPageSizes, [1, 256, 256]);
    }
  });
}

Matcher _fails(SemanticFailure expected) => throwsA(isA<SemanticException>()
    .having((error) => error.failure, 'failure', expected));

final class _CountingLegacyIndex extends Fake implements RetrievalIndexPort {
  _CountingLegacyIndex(this.index);
  final RetrievalIndexPort index;
  int reads = 0;
  int returnedHits = 0;

  @override
  Future<RetrievalIndexSearchResult> search(
      {required List<RetrievalArtifactSnapshot> snapshots,
      required String matchExpression,
      required int limit,
      required int maxHitBytes,
      required int maxResultBytes}) async {
    reads++;
    final result = await index.search(
        snapshots: snapshots,
        matchExpression: matchExpression,
        limit: limit,
        maxHitBytes: maxHitBytes,
        maxResultBytes: maxResultBytes);
    returnedHits = result.hits.length;
    return result;
  }
}
