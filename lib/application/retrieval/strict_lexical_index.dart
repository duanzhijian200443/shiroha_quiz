library;

import '../../domain/retrieval/retrieval_chunk.dart';
import 'retrieval.dart';
import 'retrieval_ports.dart';
import 'semantic_embedding.dart';

/// A successful read attests that the entire raw RAG-1 top-k fits the caps.
/// The index owner verifies every frozen generation and its projected build in
/// the same read transaction as the ordered FTS query, including nonmatches.
abstract interface class StrictLexicalIndexPort {
  Future<List<RetrievalHit>> searchCompleteTopK({
    required List<RetrievalArtifactSnapshot> snapshots,
    required Map<String, List<RetrievalChunk>> chunksByFile,
    required String matchExpression,
    required String chunkerVersion,
    required int limit,
    required int maxHitBytes,
    required int maxResultBytes,
    required void Function() check,
  });
}

/// Exercises an already-admitted legacy reader in offline compatibility tests.
/// Its bounded list cannot distinguish exhaustion from a clipped prefix.
final class UnattestedLexicalIndex implements StrictLexicalIndexPort {
  const UnattestedLexicalIndex(this._index);

  final RetrievalIndexPort _index;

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
    await _index.search(
      snapshots: snapshots,
      matchExpression: matchExpression,
      limit: limit,
      maxHitBytes: maxHitBytes,
      maxResultBytes: maxResultBytes,
    );
    check();
    throw const SemanticException(SemanticFailure.fallbackUnverified);
  }
}
