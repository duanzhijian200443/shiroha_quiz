import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:shiroha_quiz/application/agent/agent_retrieval_tool.dart';
import 'package:shiroha_quiz/application/agent/agent_tool_projection.dart';
import 'package:shiroha_quiz/application/agent/retrieval_egress_grant.dart';
import 'package:shiroha_quiz/application/capabilities/capability.dart';
import 'package:shiroha_quiz/application/retrieval/retrieval.dart';
import 'package:shiroha_quiz/application/retrieval/retrieval_ports.dart';
import 'package:shiroha_quiz/application/retrieval/retrieval_service.dart';
import 'package:shiroha_quiz/domain/retrieval/retrieval_chunk.dart';
import 'package:shiroha_quiz/domain/content/content_node.dart';
import 'package:shiroha_quiz/domain/content/rich_content.dart';
import 'package:shiroha_quiz/domain/source/source_document.dart';
import 'package:shiroha_quiz/domain/source/source_part.dart';
import 'package:shiroha_quiz/domain/source/source_ref.dart';
import 'package:shiroha_quiz/services/retrieval/deterministic_source_chunker.dart';

void main() {
  final grant = RetrievalEgressGrant(
      agentTurnRequestId: 'turn-1',
      conversationId: 'conversation-1',
      sourceUserMessageId: 'message-1',
      providerProfileId: 'profile-1',
      approvedFileIds: ['file-1']);
  AgentRetrievalToolDispatcher dispatcher({_Index? index}) =>
      AgentRetrievalToolDispatcher(
          retrieval: RetrievalService(
              scopeResolver: _Scope(),
              artifactSource: _Source(),
              index: index ?? _Index(),
              chunker: const DeterministicSourceChunker()));

  Future<AgentToolDispatchResult> dispatchIndex(_Index index, {int? limit}) =>
      dispatcher(index: index).dispatchWithReceipt(
          argumentsJson: jsonEncode({
            'query': 'function',
            'file_ids': ['file-1'],
            if (limit != null) 'limit': limit,
          }),
          grant: grant,
          turnRequestId: 'turn-1',
          conversationId: 'conversation-1',
          sourceUserMessageId: 'message-1',
          providerProfileId: 'profile-1',
          currentFileIds: ['file-1'],
          serializationAllowed: () async => true);

  Future<void> expectLegacyWire(_Index index,
      {required int keptHits, required int keptIssues, int? limit}) async {
    final output = await dispatchIndex(index, limit: limit);
    expect(output.json, _legacyBoundedJson(index));
    final result = jsonDecode(output.json)['result'];
    expect(result['hits'], hasLength(keptHits));
    expect(result['issues'], hasLength(keptIssues));
    expect(output.fileContentAbsent, keptHits == 0);
    expect(utf8.encode(output.json).length, lessThanOrEqualTo(64 * 1024));
  }

  test('catalog is separate and dispatcher denies missing or mismatched grant',
      () async {
    expect(AgentRetrievalToolCatalog.toolName, 'retrieve_file_content');
    final arguments = jsonEncode({
      'query': 'function',
      'file_ids': ['file-1']
    });
    for (final invalid in <RetrievalEgressGrant?>[null, grant]) {
      final output = await dispatcher().dispatch(
          argumentsJson: arguments,
          grant: invalid,
          turnRequestId: invalid == null ? 'turn-1' : 'turn-other',
          conversationId: 'conversation-1',
          sourceUserMessageId: 'message-1',
          providerProfileId: 'profile-1',
          currentFileIds: ['file-1'],
          serializationAllowed: () async => true);
      expect(jsonDecode(output)['error']['code'], 'access_denied');
    }
  });

  test('provider, file snapshot, and serialization-time checks are mandatory',
      () async {
    final arguments = jsonEncode({
      'query': 'function',
      'file_ids': ['file-1']
    });
    for (final profile in ['profile-other', 'profile-1']) {
      final output = await dispatcher().dispatch(
          argumentsJson: arguments,
          grant: grant,
          turnRequestId: 'turn-1',
          conversationId: 'conversation-1',
          sourceUserMessageId: 'message-1',
          providerProfileId: profile,
          currentFileIds: ['file-1'],
          serializationAllowed: () async => profile != 'profile-1');
      expect(jsonDecode(output)['error']['code'], 'access_denied');
    }
  });

  test('valid grant returns only bounded safe retrieval DTO fields', () async {
    final output = await dispatcher().dispatch(
        argumentsJson: jsonEncode({
          'query': 'function',
          'file_ids': ['file-1']
        }),
        grant: grant,
        turnRequestId: 'turn-1',
        conversationId: 'conversation-1',
        sourceUserMessageId: 'message-1',
        providerProfileId: 'profile-1',
        currentFileIds: ['file-1'],
        serializationAllowed: () async => true);
    final decoded = jsonDecode(output) as Map<String, dynamic>;
    expect(decoded['ok'], isTrue);
    expect(jsonEncode(decoded), isNot(contains('storage_key')));
    expect(jsonEncode(decoded), isNot(contains('path')));
  });

  test('rejects extra JSON fields and unapproved scope expansion', () async {
    final invalid = await dispatcher().dispatch(
        argumentsJson: jsonEncode({
          'query': 'function',
          'file_ids': ['file-1'],
          'unexpected': true
        }),
        grant: grant,
        turnRequestId: 'turn-1',
        conversationId: 'conversation-1',
        sourceUserMessageId: 'message-1',
        providerProfileId: 'profile-1',
        currentFileIds: ['file-1', 'file-new'],
        serializationAllowed: () async => true);
    expect(jsonDecode(invalid)['error']['code'], 'invalid_request');

    final expanded = await dispatcher().dispatch(
        argumentsJson: jsonEncode({
          'query': 'function',
          'file_ids': ['file-new']
        }),
        grant: grant,
        turnRequestId: 'turn-1',
        conversationId: 'conversation-1',
        sourceUserMessageId: 'message-1',
        providerProfileId: 'profile-1',
        currentFileIds: ['file-1', 'file-new'],
        serializationAllowed: () async => true);
    expect(jsonDecode(expanded)['error']['code'], 'access_denied');
  });

  test('trims lowest-ranked whole hits to the serialized response budget',
      () async {
    final hits = <RetrievalHit>[
      for (var index = 0; index < 8; index++)
        _hit(
          index,
          heading: 'heading-$index-${'h' * 10000}',
        ),
    ];
    await expectLegacyWire(_Index(hits: hits), keptHits: 6, keptIssues: 0);
  });

  test('drops a pathological whole hit and still returns bounded valid JSON',
      () async {
    await expectLegacyWire(_Index(hits: [_hit(0, heading: 'h' * (80 * 1024))]),
        keptHits: 0, keptIssues: 0);
  });

  test('retains the same hit prefix at 65,535, 65,536 and 65,537 bytes',
      () async {
    const text = '中文😀"\\\n\t\u0000\u0007\ud800';
    final range = SourceRef.range(
        sourceId: 'artifact-1',
        displayLabel: '资料😀.txt',
        start: SourcePoint.block(pageNumber: 1, blockId: 'a', readingOrder: 0),
        end: SourcePoint.block(pageNumber: 2, blockId: 'b', readingOrder: 1));
    _Index fixture(String padding, {bool trailingHit = false}) => _Index(
          hits: [
            _hit(0),
            _hit(1, heading: text + padding, sourceRef: range),
            if (trailingHit) _hit(2, heading: text, sourceRef: range),
          ],
          sourceChangedFileIds: [text],
        );
    final fixedBytes = utf8.encode(_legacyBoundedJson(fixture(''))).length;
    for (final size in [65535, 65536, 65537]) {
      for (final trailingHit in [false, true]) {
        await expectLegacyWire(
            fixture('x' * (size - fixedBytes), trailingHit: trailingHit),
            keptHits: size <= 65536 ? 2 : 1,
            keptIssues: 1);
      }
    }
  });

  test('drops hits before issues and never backfills either prefix', () async {
    const text = '问题😀"\\\n\u0000';
    _Index fixture(String padding, {bool extra = false}) => _Index(
        hits: extra ? [_hit(0)] : [],
        sourceChangedFileIds: [text, padding, if (extra) text]);
    final fixedBytes = utf8.encode(_legacyBoundedJson(fixture(''))).length;
    for (final size in [65535, 65536, 65537]) {
      for (final extra in [false, true]) {
        await expectLegacyWire(fixture('x' * (size - fixedBytes), extra: extra),
            keptHits: 0, keptIssues: size <= 65536 ? 2 : 1);
      }
    }
    final oversized = text * 7000;
    await expectLegacyWire(_Index(), keptHits: 0, keptIssues: 0);
    await expectLegacyWire(_Index(hits: [_hit(0), _hit(1, heading: oversized)]),
        keptHits: 1, keptIssues: 0);
    await expectLegacyWire(
        _Index(
            hits: [_hit(0, heading: oversized), _hit(1)],
            sourceChangedFileIds: [text]),
        keptHits: 0,
        keptIssues: 1);
    await expectLegacyWire(
        _Index(hits: [_hit(0)], sourceChangedFileIds: [oversized, text]),
        keptHits: 0,
        keptIssues: 0);
  });

  test('default and maximum result counts match the original wire', () async {
    await expectLegacyWire(_Index(hits: [for (var i = 0; i < 8; i++) _hit(i)]),
        keptHits: 8, keptIssues: 0);
    await expectLegacyWire(
        _Index(
            hits: [for (var i = 0; i < 20; i++) _hit(i, heading: 'h' * 10000)]),
        keptHits: 6,
        keptIssues: 0,
        limit: 20);
  });

  test('retains the longest prefix with uneven multibyte tails', () async {
    final shortHits = [
      for (var i = 0; i < 7; i++) _hit(i, heading: 'heading-$i')
    ];
    final chineseTail = '界' * 80000;
    await expectLegacyWire(
        _Index(hits: [...shortHits, _hit(7, heading: 'heading-7$chineseTail')]),
        keptHits: 7,
        keptIssues: 0);

    const escaped = '问题😀"\\\n\u0000';
    await expectLegacyWire(
        _Index(
          hits: [
            ...shortHits,
            _hit(7, heading: escaped * 7000),
            for (var i = 8; i < 20; i++) _hit(i, heading: '尾😀"'),
          ],
          sourceChangedFileIds: ['问题😀'],
        ),
        keptHits: 7,
        keptIssues: 1,
        limit: 20);
  });

  test('unencodable tail scores retain the original execution evidence',
      () async {
    for (final (score, lexicalScore) in [
      (double.nan, 1.0),
      (1.0, double.infinity)
    ]) {
      final hits = [
        _hit(0),
        _hit(1, heading: 'h' * 65536, score: score, lexicalScore: lexicalScore)
      ];
      for (final index in [_Index(hits: hits), _CommittedIndex(hits: hits)]) {
        expect(() => _legacyBoundedJson(index),
            throwsA(isA<JsonUnsupportedObjectError>()));
        final output = await dispatchIndex(index);
        expect(jsonDecode(output.json), {
          'ok': false,
          'error': {
            'code': 'internal_error',
            'message': 'File content is unavailable.',
            'retryable': false,
          },
        });
        expect(output.fileContentAbsent, isTrue);
        expect(output.receipt.failure, CapabilityFailure.encodingFailed);
        expect(
            output.receipt.status,
            index is _CommittedIndex
                ? CapabilityExecutionStatus.completed
                : CapabilityExecutionStatus.outcomeUnknown);
        expect(output.receipt.knownEffect,
            index is _CommittedIndex ? CapabilityEffect.derivedCache : null);
      }
    }
  });
}

final class _Scope implements RetrievalScopeResolverPort {
  @override
  Future<List<String>> resolveFileIds(RetrievalScopeRequest scope) async =>
      ['file-1'];
}

final class _Source implements RetrievalArtifactSourcePort {
  final identity = RetrievalArtifactSnapshot(
      fileId: 'file-1',
      artifactId: 'artifact-1',
      revision: 1,
      payloadDigest: 'a' * 64);
  @override
  Future<
      ({
        String? displayLabel,
        RetrievalArtifactSnapshot identity,
        SourceDocument sourceDocument
      })> loadCurrent(String fileId) async => (
        identity: identity,
        displayLabel: 'public.txt',
        sourceDocument: SourceDocument(sourceId: 'artifact-1', parts: [
          SourceContentPart(
              sourceRef: SourceRef.document(sourceId: 'artifact-1'),
              content: RichContent(nodes: const [TextNode('function')]))
        ])
      );
  @override
  Future<RetrievalArtifactSnapshot?> readCurrentIdentity(String fileId) async =>
      identity;
}

final class _Index implements RetrievalIndexPort {
  _Index({this.hits = const [], this.sourceChangedFileIds = const []});

  final List<RetrievalHit> hits;
  final List<String> sourceChangedFileIds;

  @override
  Future<void> ensureBuild(
      {required RetrievalArtifactSnapshot snapshot,
      required String chunkerVersion,
      required String lexicalProjectionVersion,
      required List<RetrievalChunk> chunks}) async {}
  @override
  Future<void> removeIndex(String fileId) async {}

  @override
  Future<void> removeIndexGeneration(
      RetrievalArtifactSnapshot snapshot) async {}

  @override
  Future<RetrievalIndexSearchResult> search(
          {required List<RetrievalArtifactSnapshot> snapshots,
          required String matchExpression,
          required int limit,
          required int maxHitBytes,
          required int maxResultBytes}) async =>
      RetrievalIndexSearchResult(
          hits: hits, sourceChangedFileIds: sourceChangedFileIds);
}

final class _CommittedIndex extends _Index
    implements RetrievalIndexEvidencePort {
  _CommittedIndex({required super.hits});

  @override
  Future<RetrievalBuildEffect> ensureBuildWithEvidence(
          {required RetrievalArtifactSnapshot snapshot,
          required String chunkerVersion,
          required String lexicalProjectionVersion,
          required List<RetrievalChunk> chunks}) async =>
      RetrievalBuildEffect.derivedCache;
}

RetrievalHit _hit(int index,
        {String? heading,
        SourceRef? sourceRef,
        double? score,
        double? lexicalScore}) =>
    RetrievalHit(
      fileId: 'file-1',
      artifactId: 'artifact-1',
      revision: 1,
      sourceId: 'artifact-1',
      chunkId: 'chunk-$index',
      content: 'function result $index',
      contentKind: RetrievalContentKind.paragraph,
      score: score ?? 100 - index.toDouble(),
      lexicalScore: lexicalScore ?? 100 - index.toDouble(),
      locator: 'part:$index',
      partOrdinal: index,
      windowOrdinal: 0,
      nearestHeading: heading,
      displayLabel: 'public.txt',
      sourceRef: sourceRef ?? SourceRef.document(sourceId: 'artifact-1'),
    );

// Original whole-envelope algorithm. Keep an independent wire projection so
// field order, escaping, and whole-entry clipping can be compared byte for byte.
String _legacyBoundedJson(_Index index) {
  Map<String, Object?>? point(SourcePoint? point) => point == null
      ? null
      : {
          'page_number': point.pageNumber,
          'block_id': point.blockId,
          'reading_order': point.readingOrder,
        };
  final hits = [
    for (final hit in index.hits)
      {
        'file_id': hit.fileId,
        'artifact_id': hit.artifactId,
        'revision': hit.revision,
        'source_id': hit.sourceId,
        'chunk_id': hit.chunkId,
        'content': hit.content,
        'content_kind': hit.contentKind.name,
        'score': hit.score,
        'lexical_score': hit.lexicalScore,
        'embedding_score': null,
        'locator': hit.locator,
        'part_ordinal': hit.partOrdinal,
        'window_ordinal': hit.windowOrdinal,
        'nearest_heading': hit.nearestHeading,
        'display_label': hit.displayLabel,
        'source_ref': {
          'source_id': hit.sourceRef.sourceId,
          'display_label': hit.sourceRef.displayLabel,
          'start': point(hit.sourceRef.start),
          'end': point(hit.sourceRef.end),
        },
      }
  ];
  final issues = [
    for (final id in index.sourceChangedFileIds)
      {'file_id': id, 'code': 'sourceChanged'}
  ];
  String encode() => jsonEncode({
        'ok': true,
        'result': {'hits': hits, 'issues': issues},
      });
  var encoded = encode();
  while (utf8.encode(encoded).length > 64 * 1024 && hits.isNotEmpty) {
    hits.removeLast();
    encoded = encode();
  }
  while (utf8.encode(encoded).length > 64 * 1024 && issues.isNotEmpty) {
    issues.removeLast();
    encoded = encode();
  }
  return encoded;
}
