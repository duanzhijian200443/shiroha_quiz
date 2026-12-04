import 'dart:convert';
import 'dart:math' as math;

import '../../domain/retrieval/retrieval_chunk.dart';
import '../parsed_artifacts/parsed_artifact_lifecycle.dart';
import 'retrieval.dart';
import 'retrieval_ports.dart';
import 'retrieval_service.dart';
import 'semantic_embedding.dart';
import 'semantic_request.dart';
import 'semantic_retrieval.dart';
import 'strict_lexical_index.dart';

export 'semantic_embedding.dart';
export 'semantic_request.dart';
export 'semantic_retrieval.dart';

/// Explicit opt-in Application seam. The default RetrievalService, Built-in
/// route and external P6 stay lexical and have no dependency on an encoder.
final class SemanticRetrievalService {
  const SemanticRetrievalService({
    required this.scopeResolver,
    required this.source,
    required this.chunker,
    required this.authority,
    this.encoder,
    this.fallbackIndex,
    this.limits = const SemanticLimits(),
  });
  final SemanticScopeResolver scopeResolver;
  final SemanticArtifactSource source;
  final RetrievalChunkerPort chunker;
  final SemanticAuthority authority;
  final SemanticEncoder? encoder;
  final StrictLexicalIndexPort? fallbackIndex;
  final SemanticLimits limits;

  Future<SemanticSearchResult> search({
    required RetrievalScopeRequest scope,
    required String query,
    required EmbeddingSpace space,
    required SemanticRequest request,
    int limit = 8,
    bool allowLexicalFallback = false,
    SemanticHitRecipient? recipient,
  }) =>
      request.run(() async {
        try {
          return await _search(scope, query, space, request, limit,
              allowLexicalFallback, recipient);
        } on SemanticException {
          rethrow;
        } on RetrievalException catch (error) {
          request.check();
          throw SemanticException(switch (error.failure) {
            RetrievalFailure.invalidRequest => SemanticFailure.invalidRequest,
            RetrievalFailure.accessDenied => SemanticFailure.accessDenied,
            RetrievalFailure.scopeEmpty => SemanticFailure.scopeEmpty,
            RetrievalFailure.sourceChanged => SemanticFailure.sourceChanged,
            RetrievalFailure.scopeUnavailable => SemanticFailure.scopeChanged,
            _ => SemanticFailure.outcomeUnknown,
          });
        } catch (_) {
          request.check();
          throw const SemanticException(SemanticFailure.outcomeUnknown);
        }
      });

  Future<SemanticSearchResult> _search(
      RetrievalScopeRequest scope,
      String query,
      EmbeddingSpace space,
      SemanticRequest request,
      int limit,
      bool allowLexicalFallback,
      SemanticHitRecipient? recipient) async {
    limits.validate();
    space.validate();
    if (query.runes.take(RetrievalService.maxQueryScalars + 1).length >
        RetrievalService.maxQueryScalars) {
      throw const SemanticException(SemanticFailure.resourceLimit);
    }
    final text = query.trim();
    if (text.isEmpty || limit < 1 || limit > RetrievalService.maxLimit) {
      throw const SemanticException(SemanticFailure.invalidRequest);
    }
    void checkSelection() {
      request.check();
      authority.checkSelection(request, scope, space);
    }

    checkSelection();
    final resolved = await scopeResolver.resolveFileIds(scope, checkSelection);
    checkSelection();
    final unique = <String>{};
    for (final id in resolved) {
      if (id.isEmpty || id.length > 128 || id.contains('\u0000')) {
        throw const SemanticException(SemanticFailure.invalidRequest);
      }
      unique.add(id);
      if (unique.length > RetrievalService.maxFiles) {
        throw const SemanticException(SemanticFailure.resourceLimit);
      }
    }
    if (unique.isEmpty) {
      throw const SemanticException(SemanticFailure.scopeEmpty);
    }
    final ids = List<String>.unmodifiable(unique.toList()..sort(compareUtf8));
    if (scope is RetrievalFilesScope &&
        (!unique.containsAll(scope.fileIds) ||
            scope.fileIds.toSet().length != ids.length)) {
      throw const SemanticException(SemanticFailure.scopeChanged);
    }
    authority.checkScope(scope, ids, space);
    final guard = source.guardSources(ids);
    final provider = encoder;
    final compatible = provider != null && provider.space == space;
    final remote = compatible && provider.remote;
    void check() {
      checkSelection();
      authority.checkScope(scope, ids, space);
      guard();
      if (compatible &&
          (provider.space != space || provider.remote != remote)) {
        throw const SemanticException(SemanticFailure.selectionChanged);
      }
    }

    final original = await _project(ids, check);
    final snapshot = original.snapshot;
    // A cold invocation needs both consents before any remote input. Keep
    // rechecking both once remote work is admitted, including on fallback.
    final needsConsent = remote && original.chunks.isNotEmpty;
    void checkLive() {
      check();
      if (needsConsent) {
        for (final role in EmbeddingRole.values) {
          authority.checkConsent(request, role, space, snapshot);
        }
      }
    }

    Future<void> verifySources() async {
      final current = await _project(ids, checkLive);
      checkLive();
      original.requireSame(current);
    }

    checkLive();
    var strategy = SemanticEffectiveStrategy.semantic;
    SemanticFailure? fallbackReason;
    List<SemanticSearchHit> hits = [];
    if (original.chunks.isNotEmpty) {
      if (!compatible) {
        fallbackReason = SemanticFailure.embeddingUnavailable;
      } else {
        try {
          hits = await _rank(original.chunks, text, limit, space, provider,
              checkLive, verifySources, remote);
        } on _SettledEncoderUnavailable {
          fallbackReason = SemanticFailure.embeddingTemporarilyUnavailable;
        }
      }
      checkLive();
      if (fallbackReason != null) {
        if (!allowLexicalFallback) throw SemanticException(fallbackReason);
        await verifySources();
        checkLive();
        hits = await _lexical(original, text, limit, checkLive);
        strategy = SemanticEffectiveStrategy.lexicalV1;
      }
    }
    checkLive();
    var bytes = 0;
    for (final hit in hits) {
      final count = utf8.encode(hit.chunk.content).length;
      bytes += count;
      if (count > limits.maxHitBytes || bytes > limits.maxResultBytes) {
        throw const SemanticException(SemanticFailure.resourceLimit);
      }
    }
    await verifySources();
    checkLive();
    final result = SemanticSearchResult(
        frozenScope: snapshot,
        strategy: strategy,
        hits: hits,
        issues: original.issues,
        fallbackReason: fallbackReason);
    if (recipient != null && hits.isNotEmpty) {
      authority.checkRelease(request, recipient.id, snapshot);
      checkLive();
      recipient.receive(List.unmodifiable([
        for (final hit in hits)
          (
            fileId: hit.chunk.fileId,
            chunkId: hit.chunk.chunkId,
            content: hit.chunk.content,
            score: hit.score
          ),
      ]));
    }
    return result;
  }

  Future<_Projection> _project(List<String> ids, void Function() check) async {
    final snapshots = <RetrievalArtifactSnapshot>[];
    final groups = <String, List<RetrievalChunk>>{};
    final issues = <RetrievalFileIssue>[];
    final distinct = <String>{};
    var bytes = 0;
    for (final id in ids) {
      check();
      try {
        final verified = await source.readVerified(id, check);
        check();
        final identity = verified.identity;
        if (identity.fileId != id ||
            verified.document.documentRef.sourceId != identity.artifactId) {
          throw const SemanticException(SemanticFailure.sourceChanged);
        }
        final projected = chunker.project(
            fileId: id,
            artifactId: identity.artifactId,
            revision: identity.revision,
            document: verified.document);
        if (distinct.length + projected.chunks.length > limits.maxChunks) {
          throw const SemanticException(SemanticFailure.resourceLimit);
        }
        for (var i = 0; i < projected.chunks.length; i++) {
          final chunk = projected.chunks[i];
          if (chunk.fileId != id ||
              chunk.artifactId != identity.artifactId ||
              chunk.revision != identity.revision ||
              chunk.sourceId != identity.artifactId ||
              chunk.sourceRef.sourceId != identity.artifactId ||
              chunk.ordinal != i ||
              !distinct.add(chunk.chunkId)) {
            throw const SemanticException(SemanticFailure.sourceChanged);
          }
          bytes += utf8.encode(chunk.content).length;
          if (bytes > limits.maxDocumentBytes) {
            throw const SemanticException(SemanticFailure.resourceLimit);
          }
        }
        snapshots.add(identity);
        groups[id] = projected.chunks;
        if (projected.unsupportedExcluded) {
          issues.add(RetrievalFileIssue(
              fileId: id,
              code: RetrievalFileIssueCode.unsupportedContentExcluded));
        }
      } on ParsedArtifactLifecycleException catch (error) {
        check();
        throw SemanticException(switch (error.failure) {
          ParsedArtifactLifecycleFailure.artifactCorrupt =>
            SemanticFailure.artifactCorrupt,
          ParsedArtifactLifecycleFailure.payloadUnsupported =>
            SemanticFailure.payloadUnsupported,
          ParsedArtifactLifecycleFailure.artifactMissing ||
          ParsedArtifactLifecycleFailure.fileNotFound =>
            SemanticFailure.artifactMissing,
          _ => SemanticFailure.sourceChanged,
        });
      } catch (_) {
        check();
        rethrow;
      }
    }
    return _Projection(snapshots, groups, issues);
  }

  Future<List<SemanticSearchHit>> _rank(
      List<RetrievalChunk> chunks,
      String text,
      int limit,
      EmbeddingSpace space,
      SemanticEncoder provider,
      void Function() check,
      Future<void> Function() verifySources,
      bool remote) async {
    Future<List<List<double>>> encode(
        EmbeddingRole role, List<String> inputs) async {
      final batch = EmbeddingBatch(space, role, inputs);
      if (remote) await verifySources();
      check();
      final EmbeddingReply reply;
      try {
        reply = await (role == EmbeddingRole.document
            ? provider.embedDocuments(batch)
            : provider.embedQuery(batch));
      } on SemanticException catch (error) {
        check();
        if (error.failure == SemanticFailure.embeddingTemporarilyUnavailable) {
          throw const _SettledEncoderUnavailable();
        }
        // Only initial selection can establish a known unsent/unavailable call.
        if (error.failure == SemanticFailure.embeddingUnavailable) {
          throw const SemanticException(SemanticFailure.outcomeUnknown);
        }
        rethrow;
      } catch (_) {
        check();
        throw const SemanticException(SemanticFailure.outcomeUnknown);
      }
      check();
      return normalizedReply(batch, reply);
    }

    final vectors = <List<double>>[];
    for (var offset = 0; offset < chunks.length; offset += limits.batchSize) {
      final end = math.min(offset + limits.batchSize, chunks.length);
      vectors.addAll(await encode(EmbeddingRole.document,
          [for (var i = offset; i < end; i++) chunks[i].content]));
      check();
    }
    final query = (await encode(EmbeddingRole.query, [text])).single;
    check();
    final ranked = [
      for (var i = 0; i < chunks.length; i++)
        SemanticSearchHit.semantic(chunks[i], cosine(vectors[i], query))
    ]..sort((a, b) {
        var order = b.score.compareTo(a.score);
        if (order == 0) order = compareUtf8(a.chunk.fileId, b.chunk.fileId);
        if (order == 0) order = a.chunk.ordinal.compareTo(b.chunk.ordinal);
        return order == 0
            ? compareUtf8(a.chunk.chunkId, b.chunk.chunkId)
            : order;
      });
    return ranked.take(limit).toList();
  }

  Future<List<SemanticSearchHit>> _lexical(_Projection original, String text,
      int limit, void Function() check) async {
    String expression;
    try {
      expression = buildLexicalMatchExpression(text);
    } on RetrievalException {
      throw const SemanticException(SemanticFailure.invalidRequest);
    }
    if (expression.isEmpty) {
      throw const SemanticException(SemanticFailure.invalidRequest);
    }
    final index = fallbackIndex;
    if (index == null) {
      throw const SemanticException(SemanticFailure.fallbackUnverified);
    }
    check();
    final rows = await index.searchCompleteTopK(
        snapshots: original.snapshot.files,
        chunksByFile: Map.unmodifiable(original.groups),
        matchExpression: expression,
        chunkerVersion: chunker.version,
        limit: limit,
        maxHitBytes: limits.maxHitBytes,
        maxResultBytes: limits.maxResultBytes,
        check: check);
    check();
    if (rows.length > limit) {
      throw const SemanticException(SemanticFailure.fallbackUnverified);
    }
    final byId = {for (final chunk in original.chunks) chunk.chunkId: chunk};
    final result = <SemanticSearchHit>[];
    for (final row in rows) {
      final chunk = byId.remove(row.chunkId);
      if (chunk == null ||
          chunk.fileId != row.fileId ||
          chunk.artifactId != row.artifactId ||
          chunk.revision != row.revision ||
          chunk.sourceId != row.sourceId ||
          chunk.content != row.content ||
          chunk.kind != row.contentKind ||
          chunk.partOrdinal != row.partOrdinal ||
          chunk.windowOrdinal != row.windowOrdinal ||
          chunk.locator != row.locator ||
          chunk.heading != row.nearestHeading ||
          chunk.sourceRef.sourceId != row.sourceRef.sourceId ||
          chunk.sourceRef.start != row.sourceRef.start ||
          chunk.sourceRef.end != row.sourceRef.end ||
          !row.lexicalScore.isFinite ||
          row.score != row.lexicalScore) {
        throw const SemanticException(SemanticFailure.fallbackUnverified);
      }
      result.add(SemanticSearchHit.lexical(chunk, row.lexicalScore));
    }
    return result;
  }
}

final class _SettledEncoderUnavailable implements Exception {
  const _SettledEncoderUnavailable();
}

final class _Projection {
  _Projection(List<RetrievalArtifactSnapshot> files, this.groups, this.issues)
      : snapshot = RetrievalScopeSnapshot(files),
        chunks = [for (final group in groups.values) ...group];
  final RetrievalScopeSnapshot snapshot;
  final Map<String, List<RetrievalChunk>> groups;
  final List<RetrievalChunk> chunks;
  final List<RetrievalFileIssue> issues;

  void requireSame(_Projection other) {
    for (var i = 0; i < snapshot.files.length; i++) {
      if (!snapshot.files[i].sameGeneration(other.snapshot.files[i])) {
        throw const SemanticException(SemanticFailure.sourceChanged);
      }
    }
    if (chunks.length != other.chunks.length ||
        issues.length != other.issues.length) {
      throw const SemanticException(SemanticFailure.sourceChanged);
    }
    for (var i = 0; i < issues.length; i++) {
      if (issues[i].fileId != other.issues[i].fileId) {
        throw const SemanticException(SemanticFailure.sourceChanged);
      }
    }
    for (var i = 0; i < chunks.length; i++) {
      final a = chunks[i], b = other.chunks[i];
      if (a.chunkId != b.chunkId ||
          a.fileId != b.fileId ||
          a.ordinal != b.ordinal ||
          a.contentHash != b.contentHash ||
          a.content != b.content ||
          a.locator != b.locator ||
          a.partOrdinal != b.partOrdinal ||
          a.windowOrdinal != b.windowOrdinal ||
          a.sourceRef != b.sourceRef ||
          a.heading != b.heading ||
          a.kind != b.kind) {
        throw const SemanticException(SemanticFailure.sourceChanged);
      }
    }
  }
}
