import 'dart:async';
import 'dart:convert';

import 'package:shiroha_quiz/application/retrieval/retrieval.dart';
import 'package:shiroha_quiz/application/retrieval/semantic_retrieval_service.dart';
import 'package:shiroha_quiz/application/retrieval/strict_lexical_index.dart';
import 'package:shiroha_quiz/domain/content/content_node.dart';
import 'package:shiroha_quiz/domain/content/rich_content.dart';
import 'package:shiroha_quiz/domain/retrieval/retrieval_chunk.dart';
import 'package:shiroha_quiz/domain/source/parsed_artifact_payload_codec.dart';
import 'package:shiroha_quiz/domain/source/source_document.dart';
import 'package:shiroha_quiz/domain/source/source_part.dart';
import 'package:shiroha_quiz/domain/source/source_ref.dart';
import 'package:shiroha_quiz/services/backup/sha256.dart';
import 'package:shiroha_quiz/services/retrieval/deterministic_source_chunker.dart';

const teaSpace = EmbeddingSpace(
    backend: 'fixture',
    model: 'tea',
    revision: 'r1',
    dimension: 2,
    documentTransform: 'doc.v1',
    queryTransform: 'query.v1');

const otherSpace = EmbeddingSpace(
    backend: 'other',
    model: 'tea',
    revision: 'r1',
    dimension: 2,
    documentTransform: 'doc.v1',
    queryTransform: 'query.v1');

const teaDocuments = {
  'A': ['红茶', '绿茶'],
  'B': ['白茶', '乌龙', '清水', '岩石'],
  'C': ['范围外的茶'],
};
const _vectors = <String, List<double>>{
  '茗': [1, 0],
  '红茶': [1, 0],
  '绿茶': [2, 0],
  '白茶': [3, 0],
  '乌龙': [3, 4],
  '清水': [0, 1],
  '岩石': [-1, 0],
};

typedef ReleasedHit = ({
  String fileId,
  String chunkId,
  String content,
  double score
});

final class TeaFixture {
  TeaFixture({
    Map<String, List<String>> documents = teaDocuments,
    List<String> fileIds = const ['B', 'A', 'B'],
    Iterable<String> withExcludedContent = const [],
    SemanticLimits limits = const SemanticLimits(batchSize: 2),
    bool remote = false,
    bool encoderAvailable = true,
  })  : authority = TeaAuthority(fileIds),
        scope = RetrievalFilesScope(fileIds),
        encoder = RecordingEncoder(remote: remote) {
    for (final entry in documents.entries) {
      source.put(entry.key, entry.value,
          excluded: withExcludedContent.contains(entry.key));
    }
    service = SemanticRetrievalService(
        scopeResolver: authority,
        source: source,
        chunker: const DeterministicSourceChunker(),
        authority: authority,
        encoder: encoderAvailable ? encoder : null,
        fallbackIndex: index,
        limits: limits);
  }

  final RetrievalFilesScope scope;
  final TeaAuthority authority;
  final source = SyntheticArtifactSource();
  final RecordingEncoder encoder;
  final index = RecordingStrictIndex();
  final deliveries = <String, List<List<ReleasedHit>>>{};
  late final SemanticRetrievalService service;

  SemanticHitRecipient receiver(String id) => SemanticHitRecipient(
      id: id, receive: (result) => (deliveries[id] ??= []).add(result));

  Future<SemanticSearchResult> search({
    String query = '茗',
    int limit = 8,
    bool fallback = false,
    SemanticRequest? request,
    SemanticHitRecipient? recipient,
  }) =>
      service.search(
          scope: scope,
          query: query,
          space: teaSpace,
          request: request ?? SemanticRequest(),
          limit: limit,
          allowLexicalFallback: fallback,
          recipient: recipient);
}

final class TeaAuthority implements SemanticAuthority, SemanticScopeResolver {
  TeaAuthority(List<String> fileIds) : currentFiles = {...fileIds};

  Set<String> currentFiles;
  EmbeddingSpace selected = teaSpace;
  EmbeddingSpace consentFor = teaSpace;
  final consents = {EmbeddingRole.document, EmbeddingRole.query};
  String? allowedRecipient = 'answer';
  bool canReadSelection = true;
  int membershipReads = 0;

  @override
  void checkSelection(SemanticRequest request, RetrievalScopeRequest scope,
      EmbeddingSpace space) {
    if (!canReadSelection) {
      throw const SemanticException(SemanticFailure.accessDenied);
    }
    if (space != selected) {
      throw const SemanticException(SemanticFailure.selectionChanged);
    }
  }

  @override
  Future<List<String>> resolveFileIds(
      RetrievalScopeRequest scope, void Function() check) async {
    check();
    membershipReads++;
    return (scope as RetrievalFilesScope).fileIds;
  }

  @override
  void checkScope(
      RetrievalScopeRequest scope, List<String> fileIds, EmbeddingSpace space) {
    if (fileIds.length != currentFiles.length ||
        !currentFiles.containsAll(fileIds)) {
      throw const SemanticException(SemanticFailure.scopeChanged);
    }
  }

  @override
  void checkConsent(SemanticRequest request, EmbeddingRole role,
      EmbeddingSpace space, RetrievalScopeSnapshot scope) {
    if (consentFor != space || !consents.contains(role)) {
      throw const SemanticException(SemanticFailure.accessDenied);
    }
  }

  @override
  void checkRelease(
      SemanticRequest request, String recipient, RetrievalScopeSnapshot scope) {
    if (allowedRecipient != recipient) {
      throw const SemanticException(SemanticFailure.accessDenied);
    }
  }
}

typedef _StoredFile = ({
  RetrievalArtifactSnapshot identity,
  List<int> bytes,
  int size,
});

/// In-memory F1 bytes and independent metadata. Reads decode the actual bytes.
/// A synchronous guard observes mutations across asynchronous verification.
/// Fresh reads independently verify same-size corruption against F1 metadata.
final class SyntheticArtifactSource implements SemanticArtifactSource {
  static const _codec = ParsedArtifactPayloadCodec();
  final _files = <String, _StoredFile>{};
  final _damageEpoch = <String, int>{};
  final verified = <String>[];
  void Function(String fileId)? beforeRead;
  Future<void> Function(String fileId)? afterVerify;

  void put(String id, List<String> paragraphs, {bool excluded = false}) {
    final revision = (_files[id]?.identity.revision ?? 0) + 1;
    final artifact = 'artifact-$id-$revision';
    final ref = SourceRef.document(sourceId: artifact);
    final document = SourceDocument(sourceId: artifact, parts: [
      for (final text in paragraphs)
        SourceContentPart(
            sourceRef: ref,
            role: SourceContentRole.paragraph,
            content: RichContent(nodes: [TextNode(text)])),
      if (excluded)
        SourceContentPart(
            sourceRef: ref,
            content: RichContent(nodes: [
              RawFallbackNode(
                  {'type': 'raw_fallback', 'payload': 'raw-omitted'})
            ])),
    ]);
    final bytes = utf8.encode(jsonEncode(_codec.encode(ParsedArtifactPayload(
        schemaVersion: ParsedArtifactPayloadCodec.schemaVersion,
        artifactId: artifact,
        fileId: id,
        sourceDocument: document))));
    _files[id] = (
      identity: RetrievalArtifactSnapshot(
          fileId: id,
          artifactId: artifact,
          revision: revision,
          payloadDigest: sha256Hex(bytes)),
      bytes: bytes,
      size: bytes.length
    );
  }

  RetrievalArtifactSnapshot snapshot(String id) => _files[id]!.identity;
  void corruptBytes(String id) {
    final bytes = _files[id]!.bytes;
    bytes[bytes.length - 1] ^= 1;
    _damageEpoch[id] = (_damageEpoch[id] ?? 0) + 1;
  }

  void remove(String id) => _files.remove(id);

  @override
  void Function() guardSources(List<String> fileIds) {
    final original = {for (final id in fileIds) id: _files[id]?.identity};
    final epochs = {for (final id in fileIds) id: _damageEpoch[id]};
    return () {
      for (final entry in original.entries) {
        if (_files[entry.key]?.identity != entry.value) {
          throw const SemanticException(SemanticFailure.sourceChanged);
        }
        if (_damageEpoch[entry.key] != epochs[entry.key]) {
          throw const SemanticException(SemanticFailure.artifactCorrupt);
        }
      }
    };
  }

  @override
  Future<({RetrievalArtifactSnapshot identity, SourceDocument document})>
      readVerified(String fileId, void Function() check) async {
    check();
    beforeRead?.call(fileId);
    final file = _files[fileId];
    if (file == null) {
      throw const SemanticException(SemanticFailure.artifactMissing);
    }
    if (file.size != file.bytes.length ||
        sha256Hex(file.bytes) != file.identity.payloadDigest) {
      throw const SemanticException(SemanticFailure.artifactCorrupt);
    }
    final payload = _codec.decode(jsonDecode(utf8.decode(file.bytes)));
    if (payload.fileId != fileId ||
        payload.artifactId != file.identity.artifactId) {
      throw const SemanticException(SemanticFailure.sourceChanged);
    }
    verified.add(fileId);
    await afterVerify?.call(fileId);
    return (identity: file.identity, document: payload.sourceDocument);
  }
}

final class RecordingEncoder implements SemanticEncoder {
  RecordingEncoder({required this.remote});
  @override
  final bool remote;
  @override
  EmbeddingSpace space = teaSpace;
  final documents = <EmbeddingBatch>[];
  final queries = <EmbeddingBatch>[];
  bool reverse = false;
  int _outstanding = 0;
  int maxOutstanding = 0;
  FutureOr<void> Function(EmbeddingBatch batch)? onEntry;
  List<double> Function(String text)? vectorFor;

  @override
  Future<EmbeddingReply> embedDocuments(EmbeddingBatch batch) {
    documents.add(batch);
    return _respond(batch);
  }

  @override
  Future<EmbeddingReply> embedQuery(EmbeddingBatch batch) {
    queries.add(batch);
    return _respond(batch);
  }

  Future<EmbeddingReply> _respond(EmbeddingBatch batch) async {
    _outstanding++;
    if (_outstanding > maxOutstanding) maxOutstanding = _outstanding;
    try {
      await onEntry?.call(batch);
      final entries = [
        for (var i = 0; i < batch.texts.length; i++)
          (
            position: i,
            values: vectorFor?.call(batch.texts[i]) ??
                _vectors[batch.texts[i]] ??
                const <double>[1, 0]
          ),
      ];
      return EmbeddingReply(batch,
          identity: batch.identity,
          role: batch.role,
          space: batch.space,
          entries: reverse ? entries.reversed.toList() : entries);
    } finally {
      _outstanding--;
    }
  }
}

/// The SQL owner's independent tests prove completeness. This port observes
/// entry, original scope/query and release decisions at the Application seam.
final class RecordingStrictIndex implements StrictLexicalIndexPort {
  int reads = 0;
  String? expression;
  List<RetrievalArtifactSnapshot>? searched;
  FutureOr<void> Function()? onRead;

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
    reads++;
    searched = snapshots;
    expression = matchExpression;
    await onRead?.call();
    return [
      for (final chunk in chunksByFile.values.expand((chunks) => chunks))
        if (chunk.content == '红茶')
          RetrievalHit(
              fileId: chunk.fileId,
              artifactId: chunk.artifactId,
              revision: chunk.revision,
              sourceId: chunk.sourceId,
              chunkId: chunk.chunkId,
              content: chunk.content,
              contentKind: chunk.kind,
              score: 2,
              lexicalScore: 2,
              locator: chunk.locator,
              partOrdinal: chunk.partOrdinal,
              windowOrdinal: chunk.windowOrdinal,
              sourceRef: chunk.sourceRef),
    ];
  }
}

final class Checkpoint {
  final _entered = Completer<void>();
  final _resume = Completer<void>();

  Future<void> pause() {
    if (!_entered.isCompleted) _entered.complete();
    return _resume.future;
  }

  Future<void> untilEntered(Future<SemanticSearchResult> search) => Future.any([
        _entered.future,
        search.then<void>((_) {
          throw StateError('Search completed before the checkpoint.');
        })
      ]);

  void release() => _resume.complete();
}
