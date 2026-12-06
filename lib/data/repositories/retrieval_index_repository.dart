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
import '../../core/database/sqlite_change_revision.dart';
import '../../domain/retrieval/retrieval_chunk.dart';
import '../../domain/source/source_ref.dart';

final class SqliteRetrievalIndexRepository
    implements
        AssistantLexicalIndexPort,
        RetrievalIndexEvidencePort,
        StrictLexicalIndexPort {
  SqliteRetrievalIndexRepository({DatabaseHelper? databaseHelper})
      : _databaseHelper = databaseHelper ?? DatabaseHelper.instance;
  final DatabaseHelper _databaseHelper;
  final Map<String, Future<void>> _ensureChains = <String, Future<void>>{};
  static const int _chunkBatchSize = 256;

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
          required List<RetrievalChunk> chunks}) =>
      ensureVisibleBuild(
              snapshot: snapshot,
              chunkerVersion: chunkerVersion,
              lexicalProjectionVersion: lexicalProjectionVersion,
              chunks: chunks)
          .then((build) => build.effect);

  @override
  Future<RetrievalBuildReceipt> ensureVisibleBuild(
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

  Future<RetrievalBuildReceipt> _ensure(
      RetrievalArtifactSnapshot snapshot,
      String chunkerVersion,
      String lexicalProjectionVersion,
      List<RetrievalChunk> chunks) async {
    final db = await _databaseHelper.database;
    if (!_chunksBelongTo(snapshot, chunks)) {
      throw const RetrievalException(RetrievalFailure.internalError);
    }
    final chunkDigest = _chunkDigest(chunks);
    final buildId = _buildId(
        snapshot, chunkerVersion, lexicalProjectionVersion, chunkDigest);
    final changed = await db.transaction<bool>((txn) async {
      final head = await _currentBuild(
          txn, snapshot, chunkerVersion, lexicalProjectionVersion);
      if (head == null) {
        throw const RetrievalException(RetrievalFailure.sourceChanged);
      }
      if (_matchesBuild(head, buildId, chunks.length, chunkDigest) &&
          await _matchesIndexedChunks(txn, buildId, chunks)) {
        return false;
      }
      await _clearBuildsForReplacement(txn, snapshot.fileId);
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
      // A missing content row can leave its rowid and old terms in FTS.
      // Allocate above both trees while this transaction owns the writer.
      final row = (await txn.rawQuery('''
        SELECT max(coalesce((SELECT max(rowid) FROM retrieval_chunks), 0),
                   coalesce((SELECT max(id) FROM retrieval_chunks_fts_docsize), 0)) AS last_rowid
      ''')).single;
      final lastRowid = row['last_rowid']! as int;
      if (lastRowid > 0x7fffffffffffffff - chunks.length) {
        throw const RetrievalException(RetrievalFailure.internalError);
      }
      // Bound queued SQL/arguments while retaining the outer transaction and
      // mutation lease. Batch commit on txn does not publish a partial build;
      // any failed insert still rolls back all batches and the head replacement.
      var batch = txn.batch();
      for (final chunk in chunks) {
        final values = _chunkValues(buildId, chunk);
        values['rowid'] = lastRowid + chunk.ordinal + 1;
        batch.insert('retrieval_chunks', values,
            conflictAlgorithm: ConflictAlgorithm.abort);
        if (batch.length == _chunkBatchSize) {
          await batch.commit(noResult: true);
          batch = txn.batch();
        }
      }
      if (batch.length > 0) await batch.commit(noResult: true);
      final counts = (await txn.rawQuery('''
        SELECT count(*) AS chunks, count(d.id) AS indexed FROM retrieval_chunks c
        LEFT JOIN retrieval_chunks_fts_docsize d ON d.id = c.rowid
        WHERE c.build_id = ?
      ''', [buildId])).single;
      if (counts['chunks'] != chunks.length ||
          counts['indexed'] != chunks.length) {
        throw const RetrievalException(RetrievalFailure.internalError);
      }
      await txn.insert('retrieval_index_heads',
          <String, Object?>{'file_id': snapshot.fileId, 'build_id': buildId},
          conflictAlgorithm: ConflictAlgorithm.replace);
      return true;
    });
    return (
      buildId: buildId,
      effect: changed
          ? RetrievalBuildEffect.derivedCache
          : RetrievalBuildEffect.unchanged
    );
  }

  Future<void> _clearBuildsForReplacement(
      Transaction txn, String fileId) async {
    // Cascades also retire older builds. Replaying an FTS delete for an
    // absent row can corrupt shared statistics even when SQLite accepts it.
    final oldRows = await txn.rawQuery('''
      SELECT d.id AS indexed_rowid FROM retrieval_index_builds b
      JOIN retrieval_chunks c ON c.build_id = b.build_id
      LEFT JOIN retrieval_chunks_fts_docsize d ON d.id = c.rowid
      WHERE b.file_id = ?
    ''', [fileId]);
    if (oldRows.any((row) => row['indexed_rowid'] == null)) {
      throw const RetrievalException(RetrievalFailure.internalError);
    }
    await txn.delete('retrieval_index_builds',
        where: 'file_id = ?', whereArgs: [fileId]);
    // Verify the old rowids before new chunk inserts can reuse them.
    for (var start = 0; start < oldRows.length; start += _chunkBatchSize) {
      final ids = oldRows
          .skip(start)
          .take(_chunkBatchSize)
          .map((row) => row['indexed_rowid'])
          .toList();
      final placeholders = List.filled(ids.length, '?').join(',');
      final remaining = await txn.rawQuery(
          'SELECT id FROM retrieval_chunks_fts_docsize WHERE id IN ($placeholders) LIMIT 1',
          ids);
      if (remaining.isNotEmpty) {
        throw const RetrievalException(RetrievalFailure.internalError);
      }
    }
  }

  @override
  Future<RetrievalIndexSearchResult> search(
      {required List<RetrievalArtifactSnapshot> snapshots,
      required String matchExpression,
      required int limit,
      required int maxHitBytes,
      required int maxResultBytes,
      AssistantLexicalRetry? assistantRetry}) async {
    if (snapshots.isEmpty) {
      return RetrievalIndexSearchResult(
          hits: const <RetrievalHit>[], sourceChangedFileIds: const <String>[]);
    }
    final files = List<RetrievalArtifactSnapshot>.unmodifiable(snapshots);
    final db = await _databaseHelper.database;
    (int, int)? strictMissRevision;
    final strict = await db.transaction((txn) async {
      final validSnapshots = <RetrievalArtifactSnapshot>[];
      final changedFileIds = <String>[];
      for (final snapshot in files) {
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
      if (rows.isEmpty &&
          changedFileIds.isEmpty &&
          assistantRetry != null &&
          DatabaseHelper.runtimeProfile !=
              DatabaseRuntimeProfile.explicitReadOnly) {
        final drift = await _retryBuildDrift(txn, files, assistantRetry);
        if (drift != null) return drift;
        // All actually visible build IDs equal the retained ensure receipts,
        // in this exact read snapshot. A clipped prefix never reaches here.
        strictMissRevision = await readSqliteChangeRevision(txn);
      }
      return RetrievalIndexSearchResult(
          hits: _boundedHits(rows, validSnapshots, maxHitBytes, maxResultBytes),
          sourceChangedFileIds: changedFileIds);
    });
    if (strictMissRevision == null || assistantRetry == null) return strict;

    // Validation loads the latest user, attachments, Project and recipient
    // through Application services on this same connection.
    final access = assistantRetry.access;
    access.checkActive();
    try {
      if (!await access.validateGrant()) {
        throw const RetrievalException(RetrievalFailure.accessDenied);
      }
    } catch (_) {
      throw const RetrievalException(RetrievalFailure.accessDenied);
    }
    access.checkActive();
    if (!db.isOpen || !identical(db, _databaseHelper.alreadyOpenDatabase)) {
      throw const RetrievalException(RetrievalFailure.temporarilyUnavailable);
    }
    final result = await db.transaction((txn) async {
      access.checkActive();
      final drift = await _retryBuildDrift(txn, files, assistantRetry);
      if (drift != null) return drift;
      final current = await readSqliteChangeRevision(txn);
      access.checkActive();
      // A queued writer may have revoked the grant after validation. Even an
      // unrelated write conservatively suppresses the retry for this request.
      if (current != strictMissRevision) return strict;
      final rows =
          await _rankedRows(txn, files, assistantRetry.expression, limit);
      access.checkActive();
      return RetrievalIndexSearchResult(
          hits: _boundedHits(rows, files, maxHitBytes, maxResultBytes),
          sourceChangedFileIds: const []);
    }, exclusive: true);
    access.checkActive();
    return result;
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
    final head = await _currentBuild(txn, file, chunkerVersion, lexicalVersion);
    check();
    if (head == null) {
      throw const SemanticException(SemanticFailure.sourceChanged);
    }
    if (!_matchesBuild(head, buildId, chunks.length, digest) ||
        !_chunksBelongTo(file, chunks)) {
      throw const SemanticException(SemanticFailure.fallbackUnverified);
    }
    check();
    if (!await _matchesIndexedChunks(txn, buildId, chunks, check: check)) {
      throw const SemanticException(SemanticFailure.fallbackUnverified);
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

Future<RetrievalIndexSearchResult?> _retryBuildDrift(Transaction txn,
    List<RetrievalArtifactSnapshot> files, AssistantLexicalRetry retry) async {
  final fileIds = files.map((file) => file.fileId).toSet();
  if (fileIds.length != files.length ||
      fileIds.length != retry.verifiedBuildIds.length ||
      !fileIds.containsAll(retry.verifiedBuildIds.keys)) {
    throw const RetrievalException(RetrievalFailure.sourceChanged);
  }
  final changed = <String>[];
  final unavailable = <String>[];
  for (final file in files) {
    final head = await _currentBuild(txn, file, retry.chunkerVersion,
        RetrievalService.lexicalProjectionVersion);
    if (head == null) {
      changed.add(file.fileId);
    } else if (head['build_id'] != retry.verifiedBuildIds[file.fileId]) {
      unavailable.add(file.fileId);
    }
  }
  if (changed.isEmpty && unavailable.isEmpty) return null;
  return RetrievalIndexSearchResult(
      hits: const [],
      sourceChangedFileIds: changed,
      unavailableIndexFileIds: unavailable);
}

List<RetrievalHit> _boundedHits(
    List<Map<String, Object?>> rows,
    List<RetrievalArtifactSnapshot> files,
    int maxHitBytes,
    int maxResultBytes) {
  final hits = <RetrievalHit>[];
  final snapshotByFile = {for (final s in files) s.fileId: s};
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
  return hits;
}

bool _chunksBelongTo(
        RetrievalArtifactSnapshot file, List<RetrievalChunk> chunks) =>
    chunks.asMap().entries.every((entry) =>
        entry.value.ordinal == entry.key &&
        entry.value.fileId == file.fileId &&
        entry.value.artifactId == file.artifactId &&
        entry.value.revision == file.revision &&
        entry.value.sourceRef.sourceId == file.artifactId);

// A missing artifact tuple returns no row. A current artifact with no
// applicable visible build returns a row with null build columns.
Future<Map<String, Object?>?> _currentBuild(
    Transaction txn,
    RetrievalArtifactSnapshot file,
    String chunkerVersion,
    String lexicalVersion) async {
  final heads = await txn.rawQuery('''
    SELECT b.build_id, b.chunk_count, b.chunk_digest
    FROM parsed_artifacts a
    LEFT JOIN retrieval_index_heads h ON h.file_id = a.file_id
    LEFT JOIN retrieval_index_builds b ON b.build_id = h.build_id
      AND b.file_id = a.file_id AND b.artifact_id = a.artifact_id
      AND b.revision = a.revision AND b.payload_digest = a.payload_sha256
      AND b.chunker_version = ? AND b.lexical_projection_version = ?
    WHERE a.file_id = ? AND a.artifact_id = ? AND a.revision = ? AND a.payload_sha256 = ?
  ''', [
    chunkerVersion,
    lexicalVersion,
    file.fileId,
    file.artifactId,
    file.revision,
    file.payloadDigest
  ]);
  return heads.isEmpty ? null : heads.single;
}

bool _matchesBuild(
        Map<String, Object?> head, String buildId, int count, String digest) =>
    head['build_id'] == buildId &&
    head['chunk_count'] == count &&
    head['chunk_digest'] == digest;

Future<bool> _matchesIndexedChunks(
    Transaction txn, String buildId, List<RetrievalChunk> chunks,
    {void Function()? check}) async {
  const pageSize = 256;
  var matched = 0;
  String? lastHeading;
  String? projectedHeading;
  while (true) {
    final remaining = chunks.length - matched;
    final lastPage = remaining <= pageSize;
    final expectedRows = lastPage ? remaining : pageSize;
    // The final read also looks for a surplus row, even for an empty build.
    // Each verified ordinal equals its position in the manifest.
    final after = matched == 0 ? '' : 'AND c.ordinal > ?';
    final rows = await txn.rawQuery('''
      SELECT c.*, d.id AS indexed_rowid FROM retrieval_chunks c
      LEFT JOIN retrieval_chunks_fts_docsize d ON d.id = c.rowid
      WHERE c.build_id = ? $after ORDER BY c.ordinal LIMIT ?
    ''', [
      buildId,
      if (matched > 0) matched - 1,
      lastPage ? remaining + 1 : pageSize
    ]);
    check?.call();
    if (rows.length != expectedRows) return false;
    for (final row in rows) {
      // The FTS5 columnsize entry proves membership even for zero-token rows.
      if (row['indexed_rowid'] == null) return false;
      final chunk = chunks[matched];
      final heading = chunk.heading ?? '';
      if (heading != lastHeading) {
        projectedHeading = lexicalProjection(heading);
        lastHeading = heading;
      }
      final expected =
          _chunkValues(buildId, chunk, projectedHeading: projectedHeading);
      if (!expected.entries.every((e) => row[e.key] == e.value)) return false;
      matched++;
    }
    if (lastPage) return true;
    // Comparing this page can consume the request's remaining deadline.
    check?.call();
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

Map<String, Object?> _chunkValues(String buildId, RetrievalChunk chunk,
    {String? projectedHeading}) {
  final start = chunk.sourceRef.start;
  final end = chunk.sourceRef.end;
  return {
    'chunk_id': chunk.chunkId,
    'build_id': buildId,
    'ordinal': chunk.ordinal,
    'kind': chunk.kind.name,
    'locator': chunk.locator,
    'safe_heading': chunk.heading,
    'heading': projectedHeading ?? lexicalProjection(chunk.heading ?? ''),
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
