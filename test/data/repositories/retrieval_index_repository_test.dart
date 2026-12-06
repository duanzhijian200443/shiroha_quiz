import 'package:flutter_test/flutter_test.dart';
import 'package:shiroha_quiz/application/backup/backup_restore_gate.dart';
import 'package:shiroha_quiz/application/retrieval/retrieval.dart';
import 'package:shiroha_quiz/application/retrieval/retrieval_ports.dart';
import 'package:shiroha_quiz/core/database/database_helper.dart';
import 'package:shiroha_quiz/core/database/retrieval_v21_schema.dart';
import 'package:shiroha_quiz/data/repositories/retrieval_index_repository.dart';
import 'package:shiroha_quiz/domain/backup/backup_failure.dart';
import 'package:shiroha_quiz/domain/backup/backup_manifest.dart';
import 'package:shiroha_quiz/domain/retrieval/retrieval_chunk.dart';
import 'package:shiroha_quiz/domain/source/source_ref.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/retrieval_index_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });
  setUp(DatabaseHelper.resetRuntimeProfileForTesting);
  tearDown(DatabaseHelper.resetRuntimeProfileForTesting);

  for (final count in [0, 255, 256, 257, 512, 513]) {
    test('build batches and exact reuse reads for $count chunks', () async {
      final probe = _observeRuntime();
      final db = await openSyntheticRetrievalDatabase();
      addTearDown(db.close);
      final repo = SqliteRetrievalIndexRepository();
      final chunks = syntheticRetrievalChunks(paragraphs: count);
      final snapshot = syntheticRetrievalSnapshot();
      probe.reset();
      expect(await _ensure(repo, snapshot, chunks),
          RetrievalBuildEffect.derivedCache);
      expect(probe.individualChunkCalls, 0);
      expect(probe.chunkInserts, count);
      final pageSizes = [
        for (var offset = 0; offset < count; offset += 256)
          (count - offset).clamp(0, 256)
      ];
      expect(probe.chunkBatchSizes, pageSizes);
      expect(probe.batchNoResults, everyElement(isTrue));
      final rows = await db.query('retrieval_chunks', orderBy: 'ordinal');
      expect(rows.length, count);
      for (var i = 0; i < count; i++) {
        final chunk = chunks[i];
        expect(rows[i], containsPair('chunk_id', chunk.chunkId));
        expect(rows[i], containsPair('safe_content', chunk.content));
        expect(rows[i], containsPair('content_hash', chunk.contentHash));
        expect(rows[i], containsPair('part_ordinal', chunk.partOrdinal));
        expect(rows[i], containsPair('window_ordinal', chunk.windowOrdinal));
        expect(rows[i],
            containsPair('page_number', chunk.sourceRef.start?.pageNumber));
        expect(rows[i],
            containsPair('end_block_id', chunk.sourceRef.end?.blockId));
      }
      final before = await _search(repo, snapshot);
      expect(before.sourceChangedFileIds, isEmpty);
      expect(before.hits.length, count);
      for (var i = 1; i < before.hits.length; i++) {
        expect(before.hits[i - 1].lexicalScore,
            greaterThanOrEqualTo(before.hits[i].lexicalScore));
        if (before.hits[i - 1].score == before.hits[i].score) {
          expect(before.hits[i - 1].partOrdinal,
              lessThan(before.hits[i].partOrdinal));
        }
      }
      for (final hit in before.hits) {
        final chunk = chunks[hit.partOrdinal];
        expect(hit.chunkId, chunk.chunkId);
        expect(hit.content, chunk.content);
        expect(hit.sourceRef, chunk.sourceRef);
        expect(hit.nearestHeading, chunk.heading);
        expect(hit.score, hit.lexicalScore);
        expect(hit.embeddingScore, isNull);
      }
      probe.reset();
      expect(await _ensure(repo, snapshot, chunks),
          RetrievalBuildEffect.unchanged);
      expect(probe.chunkInserts, 0);
      final checkPageSizes = count == 0 ? [0] : pageSizes;
      expect(probe.chunkCheckPageSizes, checkPageSizes);
      if (count > 256) {
        await db
            .delete('retrieval_chunks', where: 'ordinal = ?', whereArgs: [256]);
        expect(await _ensure(repo, snapshot, chunks),
            RetrievalBuildEffect.derivedCache);
        expect(
            (await _search(repo, snapshot))
                .hits
                .map(retrievalHitValues)
                .toList(),
            before.hits.map(retrievalHitValues).toList());
        expect(await _ensure(repo, snapshot, chunks),
            RetrievalBuildEffect.unchanged);
      }
      // Keep the advertised count and digest intact; only a tail read can
      // distinguish this build from the verified manifest.
      await db.execute('''
        INSERT INTO retrieval_chunks (chunk_id, build_id, ordinal, kind, locator,
          heading, body, safe_content, content_hash, part_ordinal, window_ordinal)
        SELECT 'surplus', build_id, ?, 'paragraph', 'extra', '', 'extra',
          'extra', ?, 0, 0 FROM retrieval_index_heads WHERE file_id = ?
      ''', [count + 5, 'e' * 64, snapshot.fileId]);
      probe.reset();
      expect(await _ensure(repo, snapshot, chunks),
          RetrievalBuildEffect.derivedCache);
      expect(probe.chunkCheckPageSizes, [
        ...checkPageSizes.take(checkPageSizes.length - 1),
        checkPageSizes.last + 1,
      ]);
      expect(await _ensure(repo, snapshot, chunks),
          RetrievalBuildEffect.unchanged);
    });
  }

  test('cache reuse compares lexical columns and every source coordinate',
      () async {
    final db = await openSyntheticRetrievalDatabase();
    addTearDown(db.close);
    final repo = SqliteRetrievalIndexRepository();
    final snapshot = syntheticRetrievalSnapshot();
    final chunks = syntheticRetrievalChunks(paragraphs: 2);
    await _ensure(repo, snapshot, chunks);
    final original = await _cacheRows(db);
    final hits = (await _search(repo, snapshot)).hits.map(retrievalHitValues);
    for (final change in <String, Object?>{
      'heading': 'spurious',
      'safe_heading': null,
      'body': 'spurious',
      'part_ordinal': 7,
      'window_ordinal': 7,
      'page_number': 7,
      'block_id': null,
      'reading_order': 7,
      'end_page_number': 7,
      'end_block_id': null,
      'end_reading_order': 7,
    }.entries) {
      await db.update('retrieval_chunks', {change.key: change.value},
          where: 'chunk_id = ?', whereArgs: [chunks.last.chunkId]);
      expect(await _ensure(repo, snapshot, chunks),
          RetrievalBuildEffect.derivedCache,
          reason: change.key);
      expect(await _cacheRows(db), original, reason: change.key);
      expect((await _search(repo, snapshot)).hits.map(retrievalHitValues), hits,
          reason: change.key);
      expect(
          await db.rawQuery(
              'SELECT rowid FROM retrieval_chunks_fts WHERE retrieval_chunks_fts MATCH ?',
              ['"spurious"']),
          isEmpty,
          reason: change.key);
    }
    expect(
        await _ensure(repo, snapshot, chunks), RetrievalBuildEffect.unchanged);
  });

  test(
      'a raw strict candidate clipped by byte caps cannot start an assistant retry',
      () async {
    final probe = _observeRuntime();
    final db = await openSyntheticRetrievalDatabase();
    addTearDown(db.close);
    final repo = SqliteRetrievalIndexRepository();
    final file = syntheticRetrievalSnapshot();
    final built = await repo.ensureVisibleBuild(
        snapshot: file,
        chunkerVersion: 'rag1.chunk.v1',
        lexicalProjectionVersion: 'rag1.lexical.v1',
        chunks: syntheticRetrievalChunks(paragraphs: 2));
    var matches = 0, grants = 0;
    probe.inspectQuery = (sql) {
      if (sql.contains('retrieval_chunks_fts MATCH ?')) matches++;
    };
    final result = await repo.search(
        snapshots: [file],
        matchExpression: '"quadratic"',
        limit: 1,
        maxHitBytes: 6000,
        maxResultBytes: 0,
        assistantRetry: (
          access: AssistantLexicalRetryAccess(
              validateGrant: () async {
                grants++;
                return true;
              },
              isActive: () => true),
          expression: '"heading"',
          chunkerVersion: 'rag1.chunk.v1',
          verifiedBuildIds: {file.fileId: built.buildId}
        ));
    expect(result.hits, isEmpty);
    expect(grants, 0);
    expect(matches, 1);
  });

  test('later zero-token row needs its own FTS entry for reuse and cleanup',
      () async {
    final db = await openSyntheticRetrievalDatabase();
    addTearDown(db.close);
    final repo = SqliteRetrievalIndexRepository();
    final snapshot = syntheticRetrievalSnapshot();
    final chunks = [
      for (var i = 0; i < 257; i++)
        _chunk(
            id: 'punctuation-$i',
            artifact: snapshot.artifactId,
            revision: snapshot.revision,
            ordinal: i,
            heading: '',
            content: '…')
    ];
    expect(await _ensure(repo, snapshot, chunks),
        RetrievalBuildEffect.derivedCache);
    expect(await db.query('retrieval_chunks_fts_docsize'), hasLength(257));
    expect((await _search(repo, snapshot)).hits, isEmpty);
    expect(
        await _ensure(repo, snapshot, chunks), RetrievalBuildEffect.unchanged);
    await db.execute('''
      INSERT INTO retrieval_chunks_fts(retrieval_chunks_fts,rowid,heading,body)
      SELECT 'delete',rowid,heading,body FROM retrieval_chunks WHERE ordinal = 256
    ''');
    final before = await _cacheRows(db);
    await expectLater(
        _ensure(repo, snapshot, chunks),
        throwsA(isA<RetrievalException>().having(
            (e) => e.failure, 'failure', RetrievalFailure.internalError)));
    expect(await _cacheRows(db), before);
    expect(await db.query('retrieval_chunks_fts_docsize'), hasLength(256));
  });

  test(
      'later batch failure rolls back earlier chunks, FTS and head replacement',
      () async {
    final probe = _observeRuntime();
    final db = await openSyntheticRetrievalDatabase();
    addTearDown(db.close);
    final repo = SqliteRetrievalIndexRepository();
    final oldSnapshot = syntheticRetrievalSnapshot();
    await _ensure(repo, oldSnapshot, syntheticRetrievalChunks(paragraphs: 2));
    final oldRows = await _cacheRows(db);
    final oldFts = await db.rawQuery(
        'SELECT rowid FROM retrieval_chunks_fts WHERE retrieval_chunks_fts MATCH ? ORDER BY rowid',
        ['"quadratic"']);
    await db.update('parsed_artifacts', {
      'artifact_id': 'artifact-2',
      'revision': 2,
      'payload_sha256': '2' * 64
    });
    final snapshot = syntheticRetrievalSnapshot(revision: 2);
    final chunks = syntheticRetrievalChunks(revision: 2);
    await db.execute(
        '''CREATE TRIGGER synthetic_chunk_failure BEFORE INSERT ON retrieval_chunks
      WHEN NEW.ordinal = 300 BEGIN SELECT RAISE(ABORT, 'synthetic chunk failure'); END''');
    probe.reset();
    await expectLater(
        _ensure(repo, snapshot, chunks), throwsA(isA<DatabaseException>()));
    expect(probe.chunkBatchSizes, [256, 256]);
    expect(await _cacheRows(db), oldRows);
    expect(
        await db.rawQuery(
            'SELECT rowid FROM retrieval_chunks_fts WHERE retrieval_chunks_fts MATCH ? ORDER BY rowid',
            ['"quadratic"']),
        oldFts);
    expect((await _search(repo, snapshot)).hits, isEmpty);
    final stale = await _search(repo, oldSnapshot);
    expect(stale.hits, isEmpty);
    expect(stale.sourceChangedFileIds, ['file-1']);
    expect(BackupRestoreMutationGate.instance.activeMutationCount, 0);
    await db.execute('DROP TRIGGER synthetic_chunk_failure');
    expect(await _ensure(repo, snapshot, chunks),
        RetrievalBuildEffect.derivedCache);
    expect((await db.query('retrieval_index_builds')).single['artifact_id'],
        'artifact-2');
    expect(await db.query('retrieval_chunks'), hasLength(513));
    expect(
        await _ensure(repo, snapshot, chunks), RetrievalBuildEffect.unchanged);
  });

  test('one mutation lease spans all batches and drains before maintenance',
      () async {
    final probe = _observeRuntime();
    final db = await openSyntheticRetrievalDatabase();
    addTearDown(db.close);
    final gate = BackupRestoreMutationGate.instance;
    addTearDown(gate.exitQuiescence);
    final repo = SqliteRetrievalIndexRepository();
    final snapshot = syntheticRetrievalSnapshot();
    final chunks = syntheticRetrievalChunks();
    var drained = false;
    Future<void>? maintenance;
    Future<void>? queuedCheck;
    probe.reset();
    probe.afterChunkBatch = () {
      expect(gate.activeMutationCount, 1);
      expect(drained, isFalse);
      if (maintenance != null) return;
      maintenance = gate.enterQuiescence().then((_) => drained = true);
      queuedCheck = expectLater(
          _ensure(repo, snapshot, chunks),
          throwsA(isA<BackupException>().having((error) => error.failure,
              'failure', BackupFailure.restoreBlocked)));
    };
    expect(await _ensure(repo, snapshot, chunks),
        RetrievalBuildEffect.derivedCache);
    expect(probe.chunkBatchSizes, [256, 256, 1]);
    await maintenance;
    await queuedCheck;
    expect(drained, isTrue);
    expect(gate.activeMutationCount, 0);
    expect(await db.query('retrieval_chunks'), hasLength(513));
    gate.exitQuiescence();
    expect(
        await _ensure(repo, snapshot, chunks), RetrievalBuildEffect.unchanged);
  });

  test(
      'transaction evidence reports cache creation and reuse without schema changes',
      () async {
    final helper = DatabaseHelper.instance;
    final db = await helper.openPathForTesting(inMemoryDatabasePath);
    await _seedFileAndArtifact(db,
        artifact: 'artifact-1', revision: 1, digest: 'b' * 64);
    final schemaBefore =
        await db.rawQuery("SELECT name, sql FROM sqlite_master ORDER BY name");
    final repository = SqliteRetrievalIndexRepository(databaseHelper: helper);
    final snapshot = RetrievalArtifactSnapshot(
        fileId: 'file-1',
        artifactId: 'artifact-1',
        revision: 1,
        payloadDigest: 'b' * 64);
    final chunks = [
      _chunk(
          id: 'chunk-1',
          artifact: 'artifact-1',
          revision: 1,
          ordinal: 0,
          heading: 'heading',
          content: 'function')
    ];
    expect(
        await repository.ensureBuildWithEvidence(
            snapshot: snapshot,
            chunkerVersion: 'rag1.chunk.v1',
            lexicalProjectionVersion: 'rag1.lexical.v1',
            chunks: chunks),
        RetrievalBuildEffect.derivedCache);
    expect(
        await repository.ensureBuildWithEvidence(
            snapshot: snapshot,
            chunkerVersion: 'rag1.chunk.v1',
            lexicalProjectionVersion: 'rag1.lexical.v1',
            chunks: chunks),
        RetrievalBuildEffect.unchanged);
    expect(
        await db.rawQuery("SELECT name, sql FROM sqlite_master ORDER BY name"),
        schemaBefore);
    expect(await db.query('retrieval_index_builds'), hasLength(1));
  });

  test(
      'cache hit is idempotent, heading ranks first, and reparse removes old build',
      () async {
    final helper = DatabaseHelper.instance;
    final db = await helper.openPathForTesting(inMemoryDatabasePath);
    await _seedFileAndArtifact(db,
        artifact: 'artifact-1', revision: 1, digest: 'b' * 64);
    final repository = SqliteRetrievalIndexRepository(databaseHelper: helper);
    final first = RetrievalArtifactSnapshot(
        fileId: 'file-1',
        artifactId: 'artifact-1',
        revision: 1,
        payloadDigest: 'b' * 64,
        displayLabel: 'public.txt');
    final chunks = <RetrievalChunk>[
      _chunk(
          id: 'chunk-heading',
          artifact: 'artifact-1',
          revision: 1,
          ordinal: 0,
          heading: 'quadratic function',
          content: 'overview'),
      _chunk(
          id: 'chunk-body',
          artifact: 'artifact-1',
          revision: 1,
          ordinal: 1,
          heading: 'other',
          content: 'quadratic function',
          sourceRef: SourceRef.range(
              sourceId: 'artifact-1',
              displayLabel: 'public.txt',
              start: SourcePoint.block(
                  pageNumber: 2, blockId: 'b1', readingOrder: 0),
              end: SourcePoint.block(
                  pageNumber: 2, blockId: 'b2', readingOrder: 1))),
    ];
    await repository.ensureBuild(
        snapshot: first,
        chunkerVersion: 'rag1.chunk.v1',
        lexicalProjectionVersion: 'rag1.lexical.v1',
        chunks: chunks);
    await repository.ensureBuild(
        snapshot: first,
        chunkerVersion: 'rag1.chunk.v1',
        lexicalProjectionVersion: 'rag1.lexical.v1',
        chunks: chunks);
    expect(await db.query('retrieval_index_builds'), hasLength(1));
    expect(await db.query('retrieval_chunks'), hasLength(2));
    await db.update('retrieval_chunks', {'safe_content': 'corrupt'},
        where: 'chunk_id = ?', whereArgs: ['chunk-body']);
    await repository.ensureBuild(
        snapshot: first,
        chunkerVersion: 'rag1.chunk.v1',
        lexicalProjectionVersion: 'rag1.lexical.v1',
        chunks: chunks);
    expect(
        (await db.query('retrieval_chunks',
                columns: ['safe_content'],
                where: 'chunk_id = ?',
                whereArgs: ['chunk-body']))
            .single['safe_content'],
        'quadratic function');
    final searchResult = await repository.search(
        snapshots: [first],
        matchExpression: '"quadratic" AND "function"',
        limit: 8,
        maxHitBytes: 6000,
        maxResultBytes: 24000);
    final hits = searchResult.hits;
    expect(hits.first.chunkId, 'chunk-heading');
    expect(
        hits.first.lexicalScore, greaterThanOrEqualTo(hits.last.lexicalScore));
    final bodyHit = hits.singleWhere((hit) => hit.chunkId == 'chunk-body');
    expect(bodyHit.displayLabel, 'public.txt');
    expect(bodyHit.sourceRef.displayLabel, 'public.txt');
    expect(bodyHit.sourceRef.start?.blockId, 'b1');
    expect(bodyHit.sourceRef.end?.blockId, 'b2');

    await db.update(
        'parsed_artifacts',
        {
          'artifact_id': 'artifact-2',
          'revision': 2,
          'payload_sha256': 'c' * 64
        },
        where: 'file_id = ?',
        whereArgs: ['file-1']);
    final second = RetrievalArtifactSnapshot(
        fileId: 'file-1',
        artifactId: 'artifact-2',
        revision: 2,
        payloadDigest: 'c' * 64);
    await repository.ensureBuild(
        snapshot: second,
        chunkerVersion: 'rag1.chunk.v1',
        lexicalProjectionVersion: 'rag1.lexical.v1',
        chunks: [
          _chunk(
              id: 'chunk-new',
              artifact: 'artifact-2',
              revision: 2,
              ordinal: 0,
              heading: 'new',
              content: 'new function')
        ]);
    expect((await db.query('retrieval_index_builds')).single['artifact_id'],
        'artifact-2');
    expect(
        (await db.query('retrieval_chunks')).single['chunk_id'], 'chunk-new');
    final stale = await repository.search(
        snapshots: [first],
        matchExpression: '"quadratic"',
        limit: 8,
        maxHitBytes: 6000,
        maxResultBytes: 24000);
    expect(stale.hits, isEmpty);
    expect(stale.sourceChangedFileIds, ['file-1']);
    await db.close();
  });

  test('concurrent ensure converges to one exact build and remove cascades FTS',
      () async {
    final helper = DatabaseHelper.instance;
    final db = await helper.openPathForTesting(inMemoryDatabasePath);
    await _seedFileAndArtifact(db,
        artifact: 'artifact-1', revision: 1, digest: 'b' * 64);
    final repository = SqliteRetrievalIndexRepository(databaseHelper: helper);
    final snapshot = RetrievalArtifactSnapshot(
        fileId: 'file-1',
        artifactId: 'artifact-1',
        revision: 1,
        payloadDigest: 'b' * 64);
    final chunks = [
      for (var i = 0; i < 513; i++)
        _chunk(
            id: 'chunk-$i',
            artifact: 'artifact-1',
            revision: 1,
            ordinal: i,
            heading: '函数',
            content: '二次函数')
    ];
    final effects = await Future.wait([
      for (var i = 0; i < 5; i++)
        repository.ensureBuildWithEvidence(
            snapshot: snapshot,
            chunkerVersion: 'rag1.chunk.v1',
            lexicalProjectionVersion: 'rag1.lexical.v1',
            chunks: chunks)
    ]);
    expect(
        effects.where((effect) => effect == RetrievalBuildEffect.derivedCache),
        hasLength(1));
    expect(effects.where((effect) => effect == RetrievalBuildEffect.unchanged),
        hasLength(4));
    expect(await db.query('retrieval_index_builds'), hasLength(1));
    await repository
        .removeIndexGeneration(syntheticRetrievalSnapshot(revision: 2));
    expect(await db.query('retrieval_chunks'), hasLength(513));
    await repository.removeIndexGeneration(snapshot);
    expect(await db.query('retrieval_index_heads'), isEmpty);
    expect(
        await db.rawQuery(
            'SELECT rowid FROM retrieval_chunks_fts WHERE retrieval_chunks_fts MATCH ?',
            ['"二次"']),
        isEmpty);
    await repository.ensureBuild(
        snapshot: snapshot,
        chunkerVersion: 'rag1.chunk.v1',
        lexicalProjectionVersion: 'rag1.lexical.v1',
        chunks: chunks);
    await repository.removeIndex('file-1');
    expect(await db.query('retrieval_chunks'), isEmpty);
    expect(
        (await db
                .rawQuery('SELECT count(*) AS count FROM retrieval_chunks_fts'))
            .single['count'],
        0);
    await db.close();
  });

  test('ensure reports an authoritative generation mismatch as sourceChanged',
      () async {
    final helper = DatabaseHelper.instance;
    final db = await helper.openPathForTesting(inMemoryDatabasePath);
    await _seedFileAndArtifact(db,
        artifact: 'artifact-2', revision: 2, digest: 'c' * 64);
    final repository = SqliteRetrievalIndexRepository(databaseHelper: helper);
    final stale = RetrievalArtifactSnapshot(
        fileId: 'file-1',
        artifactId: 'artifact-1',
        revision: 1,
        payloadDigest: 'b' * 64);

    await expectLater(
      repository.ensureBuild(
          snapshot: stale,
          chunkerVersion: 'rag1.chunk.v1',
          lexicalProjectionVersion: 'rag1.lexical.v1',
          chunks: <RetrievalChunk>[
            _chunk(
                id: 'chunk-stale',
                artifact: 'artifact-1',
                revision: 1,
                ordinal: 0,
                heading: 'old',
                content: 'old function')
          ]),
      throwsA(
        isA<RetrievalException>().having(
          (error) => error.failure,
          'failure',
          RetrievalFailure.sourceChanged,
        ),
      ),
    );
    expect(await db.query('retrieval_index_builds'), isEmpty);
    await db.close();
  });

  test('old-only terms cannot match a new generation through an orphan FTS row',
      () async {
    final db = await openSyntheticRetrievalDatabase();
    addTearDown(db.close);
    final repo = SqliteRetrievalIndexRepository();
    final old = syntheticRetrievalSnapshot();
    final next = syntheticRetrievalSnapshot(revision: 2);
    final healthy = RetrievalArtifactSnapshot(
        fileId: 'healthy',
        artifactId: 'healthy-artifact',
        revision: 1,
        payloadDigest: 'a' * 64);
    await seedSyntheticRetrievalFile(db, healthy);
    RetrievalChunk chunk(RetrievalArtifactSnapshot file, String term,
            {int ordinal = 0}) =>
        _chunk(
            id: term,
            fileId: file.fileId,
            artifact: file.artifactId,
            revision: file.revision,
            ordinal: ordinal,
            heading: '',
            content: term);
    await _ensure(repo, healthy, [chunk(healthy, 'healthyword')]);
    await _ensure(repo, old,
        [chunk(old, 'retiredword'), chunk(old, 'survivingword', ordinal: 1)]);
    expect((await _search(repo, old, '"retiredword"')).hits.single.chunkId,
        'retiredword');
    await db.execute('DROP TRIGGER retrieval_chunks_ad');
    await db.delete('retrieval_chunks',
        where: 'chunk_id = ?', whereArgs: ['retiredword']);
    await db.execute(retrievalDeleteTriggerDdl);
    expect(await db.rawQuery('''
      SELECT d.id FROM retrieval_chunks_fts_docsize d
      LEFT JOIN retrieval_chunks c ON c.rowid = d.id WHERE c.rowid IS NULL
    '''), [
      {'id': 2}
    ]);
    await db.update(
        'parsed_artifacts',
        {
          'artifact_id': next.artifactId,
          'revision': next.revision,
          'payload_sha256': next.payloadDigest
        },
        where: 'file_id = ?',
        whereArgs: [next.fileId]);
    await db.update('parsed_artifact_heads', {'last_revision': next.revision},
        where: 'file_id = ?', whereArgs: [next.fileId]);
    final healthyHit =
        (await _search(repo, healthy, '"healthyword"')).hits.single;
    expect(await _ensure(repo, next, [chunk(next, 'currentword')]),
        RetrievalBuildEffect.derivedCache);
    expect((await _search(repo, next, '"retiredword"')).hits, isEmpty);
    final current = (await _search(repo, next, '"currentword"')).hits.single;
    expect((current.artifactId, current.revision, current.content),
        (next.artifactId, next.revision, 'currentword'));
    expect(current.lexicalScore, greaterThan(0));
    expect(
        retrievalHitValues(
            (await _search(repo, healthy, '"healthyword"')).hits.single),
        retrievalHitValues(healthyHit));
  });

  test('stale cache cannot be reused or unsafely cleaned for a new generation',
      () async {
    final db = await openSyntheticRetrievalDatabase();
    addTearDown(db.close);
    final repo = SqliteRetrievalIndexRepository();
    final old = syntheticRetrievalSnapshot();
    final oldChunks = syntheticRetrievalChunks(paragraphs: 2);
    await _ensure(repo, old, oldChunks);
    final next = syntheticRetrievalSnapshot(revision: 2);
    await db.update(
        'parsed_artifacts',
        {
          'artifact_id': next.artifactId,
          'revision': next.revision,
          'payload_sha256': next.payloadDigest
        },
        where: 'file_id = ?',
        whereArgs: [next.fileId]);
    await expectLater(
        _ensure(repo, old, oldChunks),
        throwsA(isA<RetrievalException>().having(
            (e) => e.failure, 'failure', RetrievalFailure.sourceChanged)));
    await db.execute('''
      INSERT INTO retrieval_chunks_fts(retrieval_chunks_fts, rowid, heading, body)
      SELECT 'delete', rowid, heading, body FROM retrieval_chunks WHERE chunk_id = ?
    ''', [oldChunks.last.chunkId]);
    final before = await _cacheRows(db);
    await expectLater(
        _ensure(
            repo, next, syntheticRetrievalChunks(paragraphs: 1, revision: 2)),
        throwsA(isA<RetrievalException>()));
    expect(await _cacheRows(db), before);
    expect((await _search(repo, next)).hits, isEmpty);
    expect((await _search(repo, old)).sourceChangedFileIds, [old.fileId]);
  });
}

RetrievalRuntimeProbe _observeRuntime() {
  final probe = RetrievalRuntimeProbe();
  databaseFactory = probe.wrap(databaseFactoryFfi);
  addTearDown(() async {
    await DatabaseHelper.resetRuntimeProfileForTesting();
    databaseFactory = databaseFactoryFfi;
  });
  return probe;
}

Future<RetrievalBuildEffect> _ensure(SqliteRetrievalIndexRepository repo,
        RetrievalArtifactSnapshot snapshot, List<RetrievalChunk> chunks) =>
    repo.ensureBuildWithEvidence(
        snapshot: snapshot,
        chunkerVersion: 'rag1.chunk.v1',
        lexicalProjectionVersion: 'rag1.lexical.v1',
        chunks: chunks);

Future<RetrievalIndexSearchResult> _search(
        SqliteRetrievalIndexRepository repo, RetrievalArtifactSnapshot snapshot,
        [String expression = '"quadratic"']) =>
    repo.search(
        snapshots: [snapshot],
        matchExpression: expression,
        limit: 1000,
        maxHitBytes: 10000,
        maxResultBytes: 2000000);

Future<List<Object?>> _cacheRows(Database db) async => [
      await db.query('retrieval_index_builds', orderBy: 'build_id'),
      await db.query('retrieval_index_heads', orderBy: 'file_id'),
      await db.query('retrieval_chunks', orderBy: 'ordinal')
    ];

RetrievalChunk _chunk(
        {required String id,
        String fileId = 'file-1',
        required String artifact,
        required int revision,
        required int ordinal,
        required String heading,
        required String content,
        SourceRef? sourceRef}) =>
    RetrievalChunk(
        chunkId: id,
        fileId: fileId,
        artifactId: artifact,
        revision: revision,
        sourceId: artifact,
        ordinal: ordinal,
        kind: RetrievalContentKind.paragraph,
        locator: 'part:$ordinal',
        partOrdinal: ordinal,
        windowOrdinal: 0,
        content: content,
        contentHash: 'd' * 64,
        heading: heading,
        sourceRef: sourceRef ?? SourceRef.document(sourceId: artifact));

Future<void> _seedFileAndArtifact(Database db,
    {required String artifact,
    required int revision,
    required String digest}) async {
  await db.insert('library_files', {
    'file_id': 'file-1',
    'display_name': 'public.txt',
    'mime_type': 'text/plain',
    'size_bytes': 1,
    'sha256': 'a' * 64,
    'storage_key': 'library/file-1',
    'created_at': 1
  });
  await db.insert('parsed_artifact_heads',
      {'file_id': 'file-1', 'last_revision': revision});
  await db.insert('parsed_artifacts', {
    'file_id': 'file-1',
    'artifact_id': artifact,
    'revision': revision,
    'source_sha256': 'a' * 64,
    'cache_key_version': 1,
    'cache_fingerprint': 'cache',
    'parser_route': 'txt',
    'parser_version': '1',
    'options_schema_version': 1,
    'payload_schema_version': 1,
    'storage_key': 'artifacts/$artifact.json',
    'payload_sha256': digest,
    'size_bytes': 1,
    'published_at': 1
  });
}
