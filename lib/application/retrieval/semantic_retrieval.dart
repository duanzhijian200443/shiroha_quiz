import '../../domain/retrieval/retrieval_chunk.dart';
import '../../domain/source/source_document.dart';
import '../parsed_artifacts/current_artifact_read_admission.dart';
import '../parsed_artifacts/parsed_artifact_lifecycle.dart';
import '../parsed_artifacts/parsed_artifact_ports.dart';
import 'retrieval.dart';
import 'semantic_embedding.dart';
import 'semantic_request.dart';

/// Enumerates only file memberships. The owner checks admission at each new
/// I/O dispatch. Conversation messages and original files are outside this read.
abstract interface class SemanticScopeResolver {
  Future<List<String>> resolveFileIds(
      RetrievalScopeRequest scope, void Function() check);
}

/// A source owner must detect changes to any selected tuple or payload
/// between verification and synchronous send/release, including same-tuple
/// sidecar replacement. An owner without this guarantee must deny admission.
abstract interface class SemanticArtifactSource {
  void Function() guardSources(List<String> fileIds);
  Future<({RetrievalArtifactSnapshot identity, SourceDocument document})>
      readVerified(String fileId, void Function() check);
}

/// Read-current-only F1 access. The caller provides the source owner's
/// synchronous continuity guard. No production owner is bound to this seam.
final class F1SemanticArtifactSource implements SemanticArtifactSource {
  F1SemanticArtifactSource({
    required this.lifecycle,
    required this.metadata,
    required void Function() Function(List<String> fileIds) guardSources,
  }) : _guardSources = guardSources;

  final ParsedArtifactLifecyclePort lifecycle;
  final ParsedArtifactRepositoryPort metadata;
  final void Function() Function(List<String>) _guardSources;

  @override
  void Function() guardSources(List<String> fileIds) => _guardSources(fileIds);

  @override
  Future<({RetrievalArtifactSnapshot identity, SourceDocument document})>
      readVerified(String fileId, void Function() check) =>
          CurrentArtifactReadAdmission.run(check, () async {
            check();
            final before = await metadata.findCurrentByFileId(fileId);
            check();
            final verified = await lifecycle.getCurrentArtifact(fileId);
            check();
            final after = await metadata.findCurrentByFileId(fileId);
            check();
            if (before == null ||
                before != after ||
                before.fileId != fileId ||
                verified.artifact != before.artifact ||
                verified.sourceDocument.documentRef.sourceId !=
                    before.artifactId) {
              throw const SemanticException(SemanticFailure.sourceChanged);
            }
            return (
              identity: RetrievalArtifactSnapshot(
                fileId: fileId,
                artifactId: before.artifactId,
                revision: before.revision,
                payloadDigest: before.payloadSha256,
                displayLabel: verified.sourceDocument.documentRef.displayLabel,
              ),
              document: verified.sourceDocument
            );
          });
}

/// Synchronous checks by the owning surface. Scope checks include active
/// selection, current membership and receiver configuration revision.
/// Consent is specific to the original request, space, operation and files.
abstract interface class SemanticAuthority {
  /// Authorizes the requested selection before even its membership is read.
  void checkSelection(SemanticRequest request, RetrievalScopeRequest scope,
      EmbeddingSpace space);
  void checkScope(
      RetrievalScopeRequest scope, List<String> fileIds, EmbeddingSpace space);
  void checkConsent(SemanticRequest request, EmbeddingRole role,
      EmbeddingSpace space, RetrievalScopeSnapshot scope);
  void checkRelease(
      SemanticRequest request, String recipient, RetrievalScopeSnapshot scope);
}

/// An injected receiver takes the bounded result at synchronous admission.
/// No production answer-provider or external surface is wired here.
final class SemanticHitRecipient {
  const SemanticHitRecipient({required this.id, required this.receive});
  final String id;
  final void Function(
      List<({String fileId, String chunkId, String content, double score})>
          hits) receive;
}

final class SemanticLimits {
  const SemanticLimits(
      {this.batchSize = 16,
      this.maxChunks = 256,
      this.maxDocumentBytes = 1 << 20,
      this.maxHitBytes = 6000,
      this.maxResultBytes = 24000});
  final int batchSize;
  final int maxChunks;
  final int maxDocumentBytes;
  final int maxHitBytes;
  final int maxResultBytes;

  void validate() {
    if (batchSize < 1 ||
        batchSize > 16 ||
        maxChunks < 0 ||
        maxChunks > 256 ||
        maxDocumentBytes < 0 ||
        maxDocumentBytes > 1 << 20 ||
        maxHitBytes < 0 ||
        maxHitBytes > 6000 ||
        maxResultBytes < 0 ||
        maxResultBytes > 24000) {
      throw const SemanticException(SemanticFailure.invalidRequest);
    }
  }
}

enum SemanticEffectiveStrategy { semantic, lexicalV1 }

final class SemanticSearchHit {
  const SemanticSearchHit.semantic(this.chunk, this.score)
      : _strategy = SemanticEffectiveStrategy.semantic;
  const SemanticSearchHit.lexical(this.chunk, this.score)
      : _strategy = SemanticEffectiveStrategy.lexicalV1;

  final RetrievalChunk chunk;
  final double score;
  final SemanticEffectiveStrategy _strategy;
  double? get embeddingScore =>
      _strategy == SemanticEffectiveStrategy.semantic ? score : null;
  double? get lexicalScore =>
      _strategy == SemanticEffectiveStrategy.lexicalV1 ? score : null;
}

final class SemanticSearchResult {
  SemanticSearchResult(
      {required this.frozenScope,
      required this.strategy,
      required Iterable<SemanticSearchHit> hits,
      required Iterable<RetrievalFileIssue> issues,
      this.fallbackReason})
      : hits = List.unmodifiable(hits),
        issues = List.unmodifiable(issues);
  final RetrievalScopeSnapshot frozenScope;
  final SemanticEffectiveStrategy strategy;
  final List<SemanticSearchHit> hits;
  final List<RetrievalFileIssue> issues;
  final SemanticFailure? fallbackReason;
}
