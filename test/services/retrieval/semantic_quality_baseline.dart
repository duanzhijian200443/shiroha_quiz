import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter_test/flutter_test.dart';
import 'package:shiroha_quiz/application/retrieval/retrieval.dart';
import 'package:shiroha_quiz/application/retrieval/retrieval_service.dart';
import 'package:shiroha_quiz/application/retrieval/semantic_retrieval_service.dart';
import 'package:shiroha_quiz/domain/retrieval/retrieval_chunk.dart';

import 'lexical_quality_fixture.dart';

const _k = 3;
const corpusFixtureSpace = EmbeddingSpace(
  backend: 'offline-fixture',
  model: 'rune-counts',
  revision: 'r1',
  dimension: 257,
  documentTransform: 'runes.v1',
  queryTransform: 'runes.v1',
);

// Counts Unicode scalars in fixed bins. The transform has no access to file
// identities or relevance judgments. Its scores exercise the retrieval path.
final class CorpusFixtureEncoder implements SemanticEncoder {
  CorpusFixtureEncoder({this.remote = false, this.afterDocumentBatch});

  @override
  final bool remote;
  final Future<void> Function()? afterDocumentBatch;
  final documents = <String>[];
  final queries = <String>[];
  int documentBatches = 0;

  @override
  EmbeddingSpace get space => corpusFixtureSpace;

  @override
  Future<EmbeddingReply> embedDocuments(EmbeddingBatch batch) async {
    documentBatches++;
    documents.addAll(batch.texts);
    await afterDocumentBatch?.call();
    return _encode(batch);
  }

  @override
  Future<EmbeddingReply> embedQuery(EmbeddingBatch batch) async {
    queries.addAll(batch.texts);
    return _encode(batch);
  }

  EmbeddingReply _encode(EmbeddingBatch batch) {
    final entries = <({Object? position, List<Object?> values})>[];
    for (final (position, text) in batch.texts.indexed) {
      final counts = List<double>.filled(space.dimension, 0);
      for (final scalar in text.toLowerCase().runes) {
        if (scalar > 32) counts[scalar % counts.length]++;
      }
      entries.add((position: position, values: counts));
    }
    return EmbeddingReply(batch,
        identity: batch.identity,
        role: batch.role,
        space: space,
        entries: entries);
  }
}

typedef _Passage = ({String fileId, String content, RetrievalContentKind kind});
typedef _Judgment = ({int? firstRank, int found, int hits});

_Judgment _judge(JudgedQuery query, List<_Passage> hits) {
  final found = <GoldPassage>{};
  int? firstRank;
  for (final (index, hit) in hits.indexed) {
    for (final gold in query.gold) {
      if (gold.fileId == hit.fileId &&
          hit.content.contains(gold.excerpt) &&
          (!gold.heading || hit.kind == RetrievalContentKind.heading)) {
        firstRank ??= index + 1;
        found.add(gold);
      }
    }
  }
  return (firstRank: firstRank, found: found.length, hits: hits.length);
}

// Expected first relevant rank on the frozen fixture only. A miss remains
// visible for topics on which this transform loses useful lexical matches.
const _fixtureFirstRank = <String, int?>{
  'zh-term': 1,
  'natural-question': 1,
  'punctuated-question': 1,
  'mixed-lru': 1,
  'heading': 1,
  'body': 1,
  'heading-to-body': null,
  'heading-to-cause': 1,
  'formula': 1,
  'number-unit': 1,
  'synonym': 1,
  'mixed-paraphrase': 2,
  'mixed-fifo': 1,
  'two-passages': 1,
  'overlap': null,
  'late-window': 2,
};

Future<void> checkSemanticQualityBaseline({
  required RetrievalService lexical,
  required SemanticRetrievalService semantic,
  required CorpusFixtureEncoder encoder,
  required List<RetrievalChunk> chunks,
}) async {
  final files = lexicalCorpus.keys.toList()..sort();
  final scope = RetrievalFilesScope(files);
  final chunkIds = chunks.map((c) => c.chunkId).toSet();
  final inputs = chunks.map((c) => c.content).toList();
  final lexicalJudgments = <String, _Judgment>{};
  final semanticJudgments = <String, _Judgment>{};
  expect(
      _fixtureFirstRank.keys,
      unorderedEquals(
          judgedQueries.where((q) => q.gold.isNotEmpty).map((q) => q.id)));

  for (final query in judgedQueries) {
    final local =
        await lexical.retrieve(scope: scope, query: query.text, limit: _k);
    expect(local.perFileIssues, isEmpty, reason: query.id);
    expect(local.frozenScopeSnapshot.files.map((f) => f.fileId),
        unorderedEquals(files),
        reason: query.id);
    expect(local.rankedHits.every((h) => chunkIds.contains(h.chunkId)), isTrue,
        reason: query.id);

    encoder.documents.clear();
    encoder.queries.clear();
    final ranked = await semantic.search(
        scope: scope,
        query: query.text,
        limit: _k,
        request: SemanticRequest(),
        space: corpusFixtureSpace);
    expect(ranked.strategy, SemanticEffectiveStrategy.semantic,
        reason: query.id);
    expect(ranked.issues, isEmpty, reason: query.id);
    expect(ranked.frozenScope.files.map((f) => f.fileId), files,
        reason: query.id);
    for (final current in ranked.frozenScope.files) {
      expect(
          local.frozenScopeSnapshot.files.any(current.sameGeneration), isTrue,
          reason: query.id);
    }
    // Compare all admitted input texts on each invocation, including chunks
    // with zero FTS matches. Avoid dumping source text on an assertion failure.
    expect(listEquals(encoder.documents, inputs), isTrue, reason: query.id);
    expect(listEquals(encoder.queries, [query.text]), isTrue, reason: query.id);
    expect(ranked.hits, hasLength(_k), reason: query.id);
    expect(
        ranked.hits.every((h) =>
            chunkIds.contains(h.chunk.chunkId) &&
            h.embeddingScore == h.score &&
            h.lexicalScore == null),
        isTrue,
        reason: query.id);
    final lexicalLabel = _judge(query, [
      for (final hit in local.rankedHits)
        (fileId: hit.fileId, content: hit.content, kind: hit.contentKind)
    ]);
    final semanticLabel = _judge(query, [
      for (final hit in ranked.hits)
        (
          fileId: hit.chunk.fileId,
          content: hit.chunk.content,
          kind: hit.chunk.kind
        )
    ]);
    lexicalJudgments[query.id] = lexicalLabel;
    semanticJudgments[query.id] = semanticLabel;
    expect(semanticLabel.firstRank, _fixtureFirstRank[query.id],
        reason: query.id);
    expect(semanticLabel.found,
        semanticLabel.firstRank == null ? 0 : query.gold.length,
        reason: query.id);
    _report({
      'query': query.id,
      'goldPassages': query.gold.length,
      'lexicalFirstRank': lexicalLabel.firstRank,
      'lexicalFound': lexicalLabel.found,
      'lexicalHits': lexicalLabel.hits,
      'fixtureFirstRank': semanticLabel.firstRank,
      'fixtureFound': semanticLabel.found,
      'fixtureHits': semanticLabel.hits,
    });
  }
  _report({'strategy': 'lexicalV1', ..._metrics(lexicalJudgments)});
  _report(
      {'strategy': 'offline-rune-counts-r1', ..._metrics(semanticJudgments)});

  // Lexical rejects all four under its own grammar. Semantic accepts any
  // nonblank, scalar-bounded query, including punctuation and 33 word tokens.
  for (final invalid in invalidQueries.entries) {
    final failure = switch (invalid.key) {
      'blank' => SemanticFailure.invalidRequest,
      'over-200-scalars' => SemanticFailure.resourceLimit,
      'punctuation' || 'over-32-tokens' => null,
      _ => throw StateError('Unknown fixture label'),
    };
    final documentBatches = encoder.documentBatches;
    final queryCalls = encoder.queries.length;
    final result = semantic.search(
        scope: scope,
        query: invalid.value,
        limit: _k,
        request: SemanticRequest(),
        space: corpusFixtureSpace);
    if (failure == null) {
      expect((await result).hits, hasLength(_k), reason: invalid.key);
      expect(encoder.queries.length, queryCalls + 1, reason: invalid.key);
    } else {
      await expectLater(
          result,
          throwsA(isA<SemanticException>()
              .having((e) => e.failure, 'failure', failure)),
          reason: invalid.key);
      expect(encoder.documentBatches, documentBatches, reason: invalid.key);
      expect(encoder.queries.length, queryCalls, reason: invalid.key);
    }
  }
}

Map<String, Object> _metrics(Map<String, _Judgment> judgments) {
  var answerable = 0, at1 = 0, atK = 0, answerableEmpty = 0;
  var unanswerable = 0, unanswerableEmpty = 0;
  var reciprocalRanks = 0.0, recalls = 0.0;
  for (final query in judgedQueries) {
    final result = judgments[query.id]!;
    if (query.gold.isEmpty) {
      unanswerable++;
      if (result.hits == 0) unanswerableEmpty++;
    } else {
      answerable++;
      final rank = result.firstRank;
      if (rank == 1) at1++;
      if (rank != null) {
        atK++;
        reciprocalRanks += 1 / rank;
      }
      recalls += result.found / query.gold.length;
      if (result.hits == 0) answerableEmpty++;
    }
  }
  return {
    'answerable': answerable,
    'hitAt1': at1 / answerable,
    'hitAtK': atK / answerable,
    'mrrAtK': reciprocalRanks / answerable,
    'macroRecallAtK': recalls / answerable,
    'answerableEmpty': answerableEmpty,
    'answerableOnlyWrongHits': answerable - atK - answerableEmpty,
    'unanswerable': unanswerable,
    'unanswerableEmpty': unanswerableEmpty,
    'unanswerableWithHits': unanswerable - unanswerableEmpty,
  };
}

void _report(Map<String, Object?> row) {
  stdout.writeln('RAG_COMPARISON ${jsonEncode({
        'corpus': lexicalCorpusVersion,
        'k': _k,
        ...row,
      })}');
}
