library;

// ignore_for_file: depend_on_referenced_packages

import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../../application/retrieval/retrieval.dart';
import '../../application/retrieval/retrieval_ports.dart';
import '../../application/retrieval/retrieval_service.dart';
import '../../application/retrieval/semantic_embedding.dart';
import '../../application/retrieval/strict_lexical_index.dart';
import '../../application/backup/backup_restore_gate.dart';
import '../../core/database/database_helper.dart';
import '../../core/database/sqflite_runtime.dart';
import '../../domain/retrieval/retrieval_chunk.dart';
import '../../domain/source/source_ref.dart';

final class SqliteRetrievalIndexRepository
    implements
        RetrievalIndexPort,
        RetrievalIndexEvidencePort,
        StrictLexicalIndexPort {
  SqliteRetrievalIndexRepository({DatabaseHelper? databaseHelper})
      : _databaseHelper = databaseHelper ?? DatabaseHelper.instance;
  final DatabaseHelper _databaseHelper;
  final Map<String, Future<void>> _ensureChains = <String, Future<void>>{};
  static const int _chunkInsertBatchSize = 256;

  @override
  Future<void> ensureBuild(
          {required RetrievalArtifactSnapshot snapshot,
          required String chunkerVersion,
          required String lexicalProjectionVersion,
          required List<RetrievalChunk> chunks}) =>
      ensureBuildWithEvidence(
              snapshot: snapshot,
              chunkerVersion: chunkerVersion,
              lexicalProjectionVersion: lexicalProjectionVersion,
              chunks: chunks)
          .then<void>((_) {});

  @override
  Future<RetrievalBuildEffect> ensureBuildWithEvidence(
      {required RetrievalArtifactSnapshot snapshot,
      required String chunkerVersion,
      required String lexicalProjectionVersion,
      required List<RetrievalChunk> chunks}) {
    final previous = _ensureChains[snapshot.fileId] ?? Future<void>.value();
    final result = previous.then((_) => BackupRestoreMutationGate.instance
        .runMutation(() => _ensure(
            snapshot, chunkerVersion, lexicalProjectionVersion, chunks)));
    final tail = result.then<void>((_) {}, onError: (_) {});
    _ensureChains[snapshot.fileId] = tail;
    tail.whenComplete(() {
      if (identical(_ensureChains[snapshot.fileId], tail)) {
        _ensureChains.remove(snapshot.fileId);
      }
    });
    return result;
  }

  Future<RetrievalBuildEffect> _ensure(
      RetrievalArtifactSnapshot snapshot,
      String chunkerVersion,
      String lexicalProjectionVersion,
      List<RetrievalChunk> chunks) async {
    final db = await _databaseHelper.database;
    if (chunks.asMap().entries.any((entry) =>
        entry.key != entry.value.ordinal ||
        entry.value.fileId != snapshot.fileId ||
        entry.value.artifactId != snapshot.artifactId ||
        entry.value.revision != snapshot.revision)) {
      throw const RetrievalException(RetrievalFailure.internalError);
    }
    final chunkDigest = _chunkDigest(chunks);
    final buildId = _buildId(
        snapshot, chunkerVersion, lexicalProjectionVersion, chunkDigest);
    final changed = await db.transaction<bool>((txn) async {
      final hit = await txn.rawQuery('''
        SELECT b.build_id, b.chunk_count, b.chunk_digest FROM retrieval_index_heads h
        JOIN retrieval_index_builds b ON b.build_id = h.build_id
        WHERE h.file_id = ? AND b.artifact_id = ? AND b.revision = ?
          AND b.payload_digest = ? AND b.chunker_version = ? AND b.lexical_projection_version = ?
      ''', <Object?>[
        snapshot.fileId,
        snapshot.artifactId,
        snapshot.revision,
        snapshot.payloadDigest,
        chunkerVersion,
        lexicalProjectionVersion
      ]);
      if (hit.isNotEmpty) {
        final storedChunks = await txn.query('retrieval_chunks',
            columns: <String>[
              'chunk_id',
              'ordinal',
              'safe_content',
              'content_hash',
              'safe_heading',
              'kind',
              'locator'
            ],
            where: 'build_id = ?',
            whereArgs: <Object?>[hit.single['build_id']],
            orderBy: 'ordinal ASC');
        final storedDigest = sha256
            .convert(utf8
                .encode(storedChunks.map((row) => row['chunk_id']).join('\n')))
            .toString();
        final ftsRows = await txn.rawQuery('''
          SELECT count(*) AS count FROM retrieval_chunks_fts f
          JOIN retrieval_chunks c ON c.rowid = f.rowid
          WHERE c.build_id = ?
        ''', <Object?>[hit.single['build_id']]);
        final rowsMatch = storedChunks.length == chunks.length &&
            storedChunks.asMap().entries.every((entry) {
              final expected = chunks[entry.key];
              final row = entry.value;
              return row['chunk_id'] == expected.chunkId &&
                  row['ordinal'] == expected.ordinal &&
                  row['safe_content'] == expected.content &&
                  row['content_hash'] == expected.contentHash &&
                  row['safe_heading'] == expected.heading &&
                  row['kind'] == expected.kind.name &&
                  row['locator'] == expected.locator;
            });
        if (hit.single['chunk_count'] == chunks.length &&
            hit.single['chunk_digest'] == chunkDigest &&
            rowsMatch &&
            storedDigest == chunkDigest &&
            ftsRows.single['count'] == chunks.length) {
          return false;
        }
        await txn.delete('retrieval_index_builds',
            where: 'build_id = ?',
            whereArgs: <Object?>[hit.single['build_id']]);
      }
      final current = await txn.query('parsed_artifacts',
          columns: <String>['artifact_id', 'revision', 'payload_sha256'],
          where: 'file_id = ?',
          whereArgs: <Object?>[snapshot.fileId],
          limit: 1);
      if (current.isEmpty ||
          current.single['artifact_id'] != snapshot.artifactId ||
          current.single['revision'] != snapshot.revision ||
          current.single['payload_sha256'] != snapshot.payloadDigest) {
        throw const RetrievalException(RetrievalFailure.sourceChanged);
      }
      await txn.delete('retrieval_index_builds',
          where: 'build_id = ?', whereArgs: <Object?>[buildId]);
      await txn.insert(
          'retrieval_index_builds',
          <String, Object?>{
            'build_id': buildId,
            'file_id': snapshot.fileId,
            'artifact_id': snapshot.artifactId,
            'revision': snapshot.revision,
            'payload_digest': snapshot.payloadDigest,
            'chunker_version': chunkerVersion,
            'lexical_projection_version': lexicalProjectionVersion,
            'chunk_count': chunks.length,
            'chunk_digest': chunkDigest,
          },
          conflictAlgorithm: ConflictAlgorithm.abort);
      // Bound queued SQL/arguments while retaining the outer transaction and
      // mutation lease. Batch commit on txn does not publish a partial build;
      // any failed insert still rolls back all batches and the head replacement.
      var batch = txn.batch();
      for (final chunk in chunks) {
        batch.insert('retrieval_chunks', _chunkValues(buildId, chunk),
            conflictAlgorithm: ConflictAlgorithm.abort);
        if (batch.length == _chunkInsertBatchSize) {
          await batch.commit(noResult: true);
          batch = txn.batch();
        }
      }
      if (batch.length > 0) await batch.commit(noResult: true);
      await txn.insert('retrieval_index_heads',
          <String, Object?>{'file_id': snapshot.fileId, 'build_id': buildId},
          conflictAlgorithm: ConflictAlgorithm.replace);
      await txn.delete('retrieval_index_builds',
          where: 'file_id = ? AND build_id <> ?',
          whereArgs: <Object?>[snapshot.fileId, buildId]);
      return true;
    });
    return changed
        ? RetrievalBuildEffect.derivedCache
        : RetrievalBuildEffect.unchanged;
  }

  @override
  Future<RetrievalIndexSearchResult> search(
      {required List<RetrievalArtifactSnapshot> snapshots,
      required String matchExpression,
      required int limit,
      required int maxHitBytes,
      required int maxResultBytes}) async {
    if (snapshots.isEmpty) {
      return RetrievalIndexSearchResult(
          hits: const <RetrievalHit>[], sourceChangedFileIds: const <String>[]);
    }
    final db = await _databaseHelper.database;
    return db.transaction((txn) async {
      final validSnapshots = <RetrievalArtifactSnapshot>[];
      final changedFileIds = <String>[];
      for (final snapshot in snapshots) {
        final current = await txn.query('parsed_artifacts',
            columns: <String>['artifact_id', 'revision', 'payload_sha256'],
            where: 'file_id = ?',
            whereArgs: <Object?>[snapshot.fileId],
            limit: 1);
        if (current.isEmpty ||
            current.single['artifact_id'] != snapshot.artifactId ||
            current.single['revision'] != snapshot.revision ||
            current.single['payload_sha256'] != snapshot.payloadDigest) {
          changedFileIds.add(snapshot.fileId);
        } else {
          validSnapshots.add(snapshot);
        }
      }
      if (validSnapshots.isEmpty) {
        return RetrievalIndexSearchResult(
            hits: const <RetrievalHit>[], sourceChangedFileIds: changedFileIds);
      }
      final rows =
          await _rankedRows(txn, validSnapshots, matchExpression, limit);
      final hits = <RetrievalHit>[];
      final snapshotByFile = <String, RetrievalArtifactSnapshot>{
        for (final snapshot in validSnapshots) snapshot.fileId: snapshot
      };
      var bytes = 0;
      for (final row in rows) {
        final content = row['safe_content']! as String;
        final contentBytes = utf8.encode(content);
        final bounded = contentBytes.length <= maxHitBytes
            ? content
            : utf8.decode(contentBytes.take(maxHitBytes).toList(),
                allowMalformed: true);
        if (bytes + utf8.encode(bounded).length > maxResultBytes) break;
        bytes += utf8.encode(bounded).length;
        hits.add(_hitFromRow(row, bounded, snapshotByFile));
      }
      return RetrievalIndexSearchResult(
          hits: hits, sourceChangedFileIds: changedFileIds);
    });
  }

  @override
  Future<List<RetrievalHit>> searchCompleteTopK({
    required List<RetrievalArtifactSnapshot> snapshots,
    required Map<String, List<RetrievalChunk>> chunksByFile,
    required String matchExpression,
    required String chunkerVersion,
    required int limit,
    required int maxHitBytes,
    required int maxResultBytes,
    required void Function() check,
  }) async {
    check();
    if (snapshots.length > RetrievalService.maxFiles ||
        limit < 1 ||
        limit > RetrievalService.maxLimit ||
        maxHitBytes < 0 ||
        maxHitBytes > RetrievalService.maxHitBytes ||
        maxResultBytes < 0 ||
        maxResultBytes > RetrievalService.maxResultBytes) {
      throw const SemanticException(SemanticFailure.resourceLimit);
    }
    final files = {for (final file in snapshots) file.fileId: file};
    if (files.isEmpty ||
        files.length != snapshots.length ||
        files.length != chunksByFile.length ||
        !files.keys.every(chunksByFile.containsKey)) {
      throw const SemanticException(SemanticFailure.fallbackUnverified);
    }
    final manifest = {
      for (final file in files.values)
        file.fileId:
            List<RetrievalChunk>.unmodifiable(chunksByFile[file.fileId]!),
    };
    try {
      check();
      final db = _databaseHelper.alreadyOpenDatabase;
      // sqflite omits the physical BEGIN on connections opened readOnly.
      // Such a handle cannot attest one snapshot across these statements.
      if (db == null ||
          !db.isOpen ||
          DatabaseHelper.runtimeProfile ==
              DatabaseRuntimeProfile.explicitReadOnly) {
        throw const SemanticException(SemanticFailure.fallbackUnverified);
      }
      final hits = await db.readTransaction((txn) async {
        for (final file in files.values) {
          await _verifyExactBuild(
              txn, file, manifest[file.fileId]!, chunkerVersion, check);
        }
        check();
        final rows =
            await _rankedRows(txn, files.values, matchExpression, limit);
        check();
        var totalBytes = 0;
        final complete = <RetrievalHit>[];
        for (final row in rows) {
          final body = row['safe_content']! as String;
          final bodyBytes = utf8.encode(body).length;
          totalBytes += bodyBytes;
          if (bodyBytes > maxHitBytes || totalBytes > maxResultBytes) {
            throw const SemanticException(SemanticFailure.resourceLimit);
          }
          complete.add(_hitFromRow(row, body, files));
        }
        return List<RetrievalHit>.unmodifiable(complete);
      });
      check();
      return hits;
    } on DatabaseException {
      check();
      throw const SemanticException(SemanticFailure.fallbackUnverified);
    }
  }

  Future<void> _verifyExactBuild(
      Transaction txn,
      RetrievalArtifactSnapshot file,
      List<RetrievalChunk> chunks,
      String chunkerVersion,
      void Function() check) async {
    const lexicalVersion = RetrievalService.lexicalProjectionVersion;
    final digest = _chunkDigest(chunks);
    final buildId = _buildId(file, chunkerVersion, lexicalVersion, digest);
    check();
    final heads = await txn.rawQuery('''
      SELECT a.artifact_id, a.revision, a.payload_sha256,
             b.build_id, b.chunk_count, b.chunk_digest
      FROM parsed_artifacts a
      LEFT JOIN retrieval_index_heads h ON h.file_id = a.file_id
      LEFT JOIN retrieval_index_builds b ON b.build_id = h.build_id
        AND b.file_id = a.file_id AND b.artifact_id = a.artifact_id
        AND b.revision = a.revision AND b.payload_digest = a.payload_sha256
        AND b.chunker_version = ? AND b.lexical_projection_version = ?
      WHERE a.file_id = ?
    ''', [chunkerVersion, lexicalVersion, file.fileId]);
    check();
    if (heads.isEmpty ||
        heads.single['artifact_id'] != file.artifactId ||
        heads.single['revision'] != file.revision ||
        heads.single['payload_sha256'] != file.payloadDigest) {
      throw const SemanticException(SemanticFailure.sourceChanged);
    }
    if (heads.single['build_id'] != buildId ||
        heads.single['chunk_count'] != chunks.length ||
        heads.single['chunk_digest'] != digest) {
      throw const SemanticException(SemanticFailure.fallbackUnverified);
    }
    // An unconstrained FTS5 external-content SELECT reads the content table.
    // The v21 index uses the default columnsize table, which also records
    // indexed rows with zero tokens. Require each projected row to have one.
    check();
    final rows = await txn.rawQuery('''
      SELECT c.*, d.id AS indexed_rowid FROM retrieval_chunks c
      LEFT JOIN retrieval_chunks_fts_docsize d ON d.id = c.rowid
      WHERE c.build_id = ? ORDER BY c.ordinal ASC LIMIT ?
    ''', [buildId, chunks.length + 1]);
    check();
    if (rows.length != chunks.length) {
      throw const SemanticException(SemanticFailure.fallbackUnverified);
    }
    for (var i = 0; i < rows.length; i++) {
      final chunk = chunks[i];
      final row = rows[i];
      if (chunk.fileId != file.fileId ||
          chunk.artifactId != file.artifactId ||
          chunk.revision != file.revision ||
          chunk.sourceRef.sourceId != file.artifactId ||
          chunk.ordinal != i ||
          row['indexed_rowid'] == null ||
          !_chunkValues(buildId, chunk)
              .entries
              .every((e) => row[e.key] == e.value)) {
        throw const SemanticException(SemanticFailure.fallbackUnverified);
      }
    }
  }

  @override
  Future<void> removeIndex(String fileId) async {
    await BackupRestoreMutationGate.instance.runMutation(() async {
      final db = await _databaseHelper.database;
      await db.delete('retrieval_index_builds',
          where: 'file_id = ?', whereArgs: <Object?>[fileId]);
    });
  }

  @override
  Future<void> removeIndexGeneration(RetrievalArtifactSnapshot snapshot) async {
    await BackupRestoreMutationGate.instance.runMutation(() async {
      final db = await _databaseHelper.database;
      await db.delete(
        'retrieval_index_builds',
        where:
            'file_id = ? AND artifact_id = ? AND revision = ? AND payload_digest = ?',
        whereArgs: <Object?>[
          snapshot.fileId,
          snapshot.artifactId,
          snapshot.revision,
          snapshot.payloadDigest,
        ],
      );
    });
  }
}

String _chunkDigest(List<RetrievalChunk> chunks) => sha256
    .convert(utf8.encode(chunks.map((chunk) => chunk.chunkId).join('\n')))
    .toString();

String _buildId(RetrievalArtifactSnapshot file, String chunkerVersion,
        String lexicalVersion, String chunkDigest) =>
    sha256
        .convert(utf8.encode(<String>[
          file.fileId,
          file.artifactId,
          '${file.revision}',
          file.payloadDigest,
          chunkerVersion,
          lexicalVersion,
          chunkDigest,
        ].join('\n')))
        .toString();

Map<String, Object?> _chunkValues(String buildId, RetrievalChunk chunk) {
  final start = chunk.sourceRef.start;
  final end = chunk.sourceRef.end;
  return {
    'chunk_id': chunk.chunkId,
    'build_id': buildId,
    'ordinal': chunk.ordinal,
    'kind': chunk.kind.name,
    'locator': chunk.locator,
    'safe_heading': chunk.heading,
    'heading': lexicalProjection(chunk.heading ?? ''),
    'body': lexicalProjection(chunk.content),
    'safe_content': chunk.content,
    'content_hash': chunk.contentHash,
    'part_ordinal': chunk.partOrdinal,
    'window_ordinal': chunk.windowOrdinal,
    'page_number': start?.pageNumber,
    'block_id': start?.blockId,
    'reading_order': start?.readingOrder,
    'end_page_number': end?.pageNumber,
    'end_block_id': end?.blockId,
    'end_reading_order': end?.readingOrder,
  };
}

Future<List<Map<String, Object?>>> _rankedRows(
    Transaction txn,
    Iterable<RetrievalArtifactSnapshot> validSnapshots,
    String matchExpression,
    int limit) {
  final tupleClauses = List<String>.filled(validSnapshots.length,
          '(b.file_id = ? AND b.artifact_id = ? AND b.revision = ? AND b.payload_digest = ?)')
      .join(' OR ');
  final args = <Object?>[
    matchExpression,
    ...validSnapshots.expand(
        (s) => <Object?>[s.fileId, s.artifactId, s.revision, s.payloadDigest]),
    limit
  ];
  return txn.rawQuery('''
        SELECT b.file_id, b.artifact_id, b.revision, c.chunk_id, c.ordinal, c.kind, c.locator,
          c.safe_content, c.safe_heading, c.part_ordinal, c.window_ordinal, c.page_number, c.block_id, c.reading_order,
          c.end_page_number, c.end_block_id, c.end_reading_order,
          bm25(retrieval_chunks_fts, 4.0, 1.0) AS raw_rank
        FROM retrieval_chunks_fts
        JOIN retrieval_chunks c ON c.rowid = retrieval_chunks_fts.rowid
        JOIN retrieval_index_builds b ON b.build_id = c.build_id
        JOIN retrieval_index_heads h ON h.file_id = b.file_id AND h.build_id = b.build_id
        JOIN parsed_artifacts a ON a.file_id = b.file_id AND a.artifact_id = b.artifact_id AND a.revision = b.revision AND a.payload_sha256 = b.payload_digest
        WHERE retrieval_chunks_fts MATCH ? AND ($tupleClauses)
        ORDER BY raw_rank ASC, b.file_id ASC, c.ordinal ASC, c.chunk_id ASC LIMIT ?
      ''', args);
}

RetrievalHit _hitFromRow(Map<String, Object?> row, String bounded,
    Map<String, RetrievalArtifactSnapshot> snapshotByFile) {
  final start = row['page_number'] == null
      ? null
      : (row['block_id'] == null
          ? SourcePoint.page(pageNumber: row['page_number']! as int)
          : SourcePoint.block(
              pageNumber: row['page_number']! as int,
              blockId: row['block_id']! as String,
              readingOrder: row['reading_order']! as int));
  final end = row['end_page_number'] == null
      ? null
      : (row['end_block_id'] == null
          ? SourcePoint.page(pageNumber: row['end_page_number']! as int)
          : SourcePoint.block(
              pageNumber: row['end_page_number']! as int,
              blockId: row['end_block_id']! as String,
              readingOrder: row['end_reading_order']! as int));
  final sourceId = row['artifact_id']! as String;
  final displayLabel = snapshotByFile[row['file_id']! as String]?.displayLabel;
  final ref = start == null
      ? SourceRef.document(sourceId: sourceId, displayLabel: displayLabel)
      : end != null && start != end && start.isBlock && end.isBlock
          ? SourceRef.range(
              sourceId: sourceId,
              displayLabel: displayLabel,
              start: start,
              end: end)
          : SourceRef.at(
              sourceId: sourceId, displayLabel: displayLabel, point: start);
  final lexicalScore = -(row['raw_rank']! as num).toDouble();
  return RetrievalHit(
      fileId: row['file_id']! as String,
      artifactId: sourceId,
      revision: row['revision']! as int,
      sourceId: sourceId,
      chunkId: row['chunk_id']! as String,
      content: bounded,
      contentKind: RetrievalContentKind.values.byName(row['kind']! as String),
      score: lexicalScore,
      lexicalScore: lexicalScore,
      locator: row['locator']! as String,
      partOrdinal: row['part_ordinal']! as int,
      windowOrdinal: row['window_ordinal']! as int,
      nearestHeading: row['safe_heading'] as String?,
      displayLabel: displayLabel,
      sourceRef: ref);
}
