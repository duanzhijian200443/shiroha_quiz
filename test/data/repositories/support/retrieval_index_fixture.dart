// ignore_for_file: depend_on_referenced_packages

import 'dart:collection';

import 'package:shiroha_quiz/application/retrieval/retrieval.dart';
import 'package:shiroha_quiz/core/database/database_helper.dart';
import 'package:shiroha_quiz/domain/content/content_node.dart';
import 'package:shiroha_quiz/domain/content/rich_content.dart';
import 'package:shiroha_quiz/domain/retrieval/retrieval_chunk.dart';
import 'package:shiroha_quiz/domain/source/source_document.dart';
import 'package:shiroha_quiz/domain/source/source_part.dart';
import 'package:shiroha_quiz/domain/source/source_ref.dart';
import 'package:shiroha_quiz/services/retrieval/deterministic_source_chunker.dart';
import 'package:sqflite_common/sqflite_logger.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Counts actual database-runtime invocations, without retaining SQL or content.
final class RetrievalRuntimeProbe {
  int calls = 0;
  int chunkInserts = 0;
  int individualChunkCalls = 0;
  final List<int> chunkBatchSizes = [];
  final List<int> chunkCheckPageSizes = [];
  final List<bool> batchNoResults = [];
  void Function()? afterChunkBatch;
  void Function(int? transactionId)? afterQuery;
  void Function(String sql)? inspectQuery;
  // Optional observer for the synthetic lexical study, before DTO byte limits.
  void Function(List<Map<String, Object?>> rows)? inspectRankedRows;
  void Function()? onLastCheckRowRead;

  DatabaseFactory wrap(DatabaseFactory delegate) {
    // ignore: experimental_member_use
    return SqfliteDatabaseFactoryLogger(delegate,
        options: SqfliteLoggerOptions(
            type: SqfliteDatabaseFactoryLoggerType.invoke,
            log: (event) {
              if (event is! SqfliteLoggerInvokeEvent) return;
              calls++;
              final args = event.arguments;
              if (args is! Map) return;
              if (event.method == 'query') {
                final sql = args['sql'] as String;
                final result = event.result;
                if (result is Map) {
                  final columns = result['columns'] as List;
                  if (inspectRankedRows != null &&
                      sql.contains('retrieval_chunks_fts MATCH ?') &&
                      sql.contains('AS raw_rank')) {
                    final names = columns.cast<String>();
                    inspectRankedRows!([
                      for (final row in result['rows'] as List)
                        Map.fromIterables(names, (row as List).cast<Object?>())
                    ]);
                  }
                  if (columns.contains('indexed_rowid') &&
                      columns.contains('ordinal')) {
                    final rows = result['rows'] as List;
                    chunkCheckPageSizes.add(rows.length);
                    final onRead = onLastCheckRowRead;
                    if (onRead != null && rows.isNotEmpty) {
                      final last = rows.last;
                      // sqflite consumes the rows lazily after rawQuery returns.
                      result['rows'] = UnmodifiableListView(rows.map((row) {
                        if (identical(row, last)) onRead();
                        return row;
                      }));
                    }
                  }
                }
                inspectQuery?.call(sql);
                afterQuery?.call(args['transactionId'] as int?);
              }
              if (_isChunkInsert(args)) {
                individualChunkCalls++;
                chunkInserts++;
              }
              final operations = args['operations'];
              if (event.method == 'batch' && operations is List) {
                final count =
                    operations.whereType<Map>().where(_isChunkInsert).length;
                if (count == 0) return;
                chunkInserts += count;
                chunkBatchSizes.add(count);
                batchNoResults.add(args['noResult'] == true);
                afterChunkBatch?.call();
              }
            }));
  }

  bool _isChunkInsert(Map args) =>
      args['method'] != 'query' &&
      (args['sql'] as String? ?? '')
          .startsWith('INSERT OR ABORT INTO retrieval_chunks ');

  void reset() {
    calls = 0;
    chunkInserts = 0;
    individualChunkCalls = 0;
    chunkBatchSizes.clear();
    chunkCheckPageSizes.clear();
    batchNoResults.clear();
  }
}

RetrievalArtifactSnapshot syntheticRetrievalSnapshot({int revision = 1}) =>
    RetrievalArtifactSnapshot(
        fileId: 'file-1',
        artifactId: 'artifact-$revision',
        revision: revision,
        payloadDigest: '$revision' * 64,
        displayLabel: 'synthetic.txt');

List<RetrievalChunk> syntheticRetrievalChunks(
    {int paragraphs = 513, int revision = 1}) {
  final artifact = 'artifact-$revision';
  final text = List.filled(28, 'synthetic quadratic 函数 window value ').join();
  return const DeterministicSourceChunker()
      .project(
          fileId: 'file-1',
          artifactId: artifact,
          revision: revision,
          document: SourceDocument(
              sourceId: artifact,
              displayLabel: 'synthetic.txt',
              parts: [
                for (var i = 0; i < paragraphs; i++)
                  SourceContentPart(
                      sourceRef: SourceRef.range(
                          sourceId: artifact,
                          displayLabel: 'synthetic.txt',
                          start: SourcePoint.block(
                              pageNumber: i + 1,
                              blockId: 'b$i',
                              readingOrder: 0),
                          end: SourcePoint.block(
                              pageNumber: i + 1,
                              blockId: 'e$i',
                              readingOrder: 1)),
                      role: i % 64 == 0
                          ? SourceContentRole.heading
                          : SourceContentRole.paragraph,
                      content: RichContent(nodes: [
                        TextNode(
                            i % 64 == 0 ? 'heading quadratic $i' : '$text $i')
                      ]))
              ]))
      .chunks;
}

Future<Database> openSyntheticRetrievalDatabase() async {
  final db =
      await DatabaseHelper.instance.openPathForTesting(inMemoryDatabasePath);
  await seedSyntheticRetrievalFile(db, syntheticRetrievalSnapshot());
  return db;
}

Future<void> seedSyntheticRetrievalFile(
    Database db, RetrievalArtifactSnapshot snapshot) async {
  await db.insert('library_files', {
    'file_id': snapshot.fileId,
    'display_name': snapshot.displayLabel ?? 'synthetic.txt',
    'mime_type': 'text/plain',
    'size_bytes': 1,
    'sha256': 'a' * 64,
    'storage_key': 'library/${snapshot.fileId}',
    'created_at': 1
  });
  await db.insert('parsed_artifact_heads',
      {'file_id': snapshot.fileId, 'last_revision': snapshot.revision});
  await db.insert('parsed_artifacts', {
    'file_id': snapshot.fileId,
    'artifact_id': snapshot.artifactId,
    'revision': snapshot.revision,
    'source_sha256': 'a' * 64,
    'cache_key_version': 1,
    'cache_fingerprint': 'cache',
    'parser_route': 'txt',
    'parser_version': '1',
    'options_schema_version': 1,
    'payload_schema_version': 1,
    'storage_key': 'artifacts/${snapshot.artifactId}.json',
    'payload_sha256': snapshot.payloadDigest,
    'size_bytes': 1,
    'published_at': 1
  });
}

List<Object?> retrievalHitValues(RetrievalHit hit) => [
      hit.fileId,
      hit.artifactId,
      hit.revision,
      hit.sourceId,
      hit.chunkId,
      hit.content,
      hit.contentKind.name,
      hit.score,
      hit.lexicalScore,
      hit.embeddingScore,
      hit.locator,
      hit.partOrdinal,
      hit.windowOrdinal,
      hit.nearestHeading,
      hit.displayLabel,
      hit.sourceRef.sourceId,
      hit.sourceRef.displayLabel,
      hit.sourceRef.start?.pageNumber,
      hit.sourceRef.start?.blockId,
      hit.sourceRef.start?.readingOrder,
      hit.sourceRef.end?.pageNumber,
      hit.sourceRef.end?.blockId,
      hit.sourceRef.end?.readingOrder,
    ];
