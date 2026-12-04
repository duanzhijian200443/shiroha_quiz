import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shiroha_quiz/application/retrieval/retrieval.dart';
import 'package:shiroha_quiz/application/retrieval/retrieval_ports.dart';
import 'package:shiroha_quiz/application/retrieval/retrieval_service.dart';
import 'package:shiroha_quiz/domain/retrieval/retrieval_chunk.dart';

import 'lexical_quality_fixture.dart';

const _k = 3;

// Measured rank ceilings for zh-mixed-v1, kept separate from the judgments.
// A null baseline may improve. Every previously successful query retrieved all
// of its annotated passages at K, including the query with two distinct ones.
const _referenceFirstRank = <String, int?>{
  'zh-term': 1,
  'natural-question': null,
  'punctuated-question': 1,
  'mixed-lru': 1,
  'heading': 1,
  'body': 1,
  'heading-to-body': 2,
  'heading-to-cause': 3,
  'formula': 1,
  'number-unit': 1,
  'synonym': null,
  'mixed-paraphrase': null,
  'mixed-fifo': 1,
  'two-passages': 1,
  'overlap': 1,
  'late-window': 1,
};

const _referenceUnanswerableHitCount = {
  'absent-topic': 0,
  'absent-palette': 2,
  'valid-200-scalars': 0,
  'valid-32-tokens': 0,
};

// Run rag_lazy_artifact_provisioning_integration_test.dart with the expanded
// reporter. Each RAG_BASELINE record carries JSON. Candidate keys use the file ID
// and zero-based part/window numbers. The first relevant rank starts at one.
Future<void> checkLexicalQualityBaseline({
  required RetrievalService retrieval,
  required Future<void> Function(String fileId, String markdown) ingest,
}) async {
  for (final entry in lexicalCorpus.entries) {
    await ingest(entry.key, entry.value);
  }
  expect(judgedQueries.where((q) => q.gold.isNotEmpty).map((q) => q.id),
      unorderedEquals(_referenceFirstRank.keys));
  expect(judgedQueries.where((q) => q.gold.isEmpty).map((q) => q.id),
      unorderedEquals(_referenceUnanswerableHitCount.keys));
  for (final query in judgedQueries) {
    for (final passage in query.gold) {
      expect(lexicalCorpus[passage.fileId], contains(passage.excerpt),
          reason: query.id);
    }
  }

  final scope = RetrievalFilesScope(lexicalCorpus.keys);
  var builds = 0;
  final coldEvidence = RetrievalExecutionEvidence(
    onDerivedCacheCommitted: () => builds++,
  );
  final coldTimer = Stopwatch()..start();
  final cold = await retrieval.retrieve(
      scope: scope,
      query: judgedQueries.first.text,
      limit: _k,
      executionEvidence: coldEvidence);
  coldTimer.stop();
  expect(cold.perFileIssues, isEmpty);
  expect(cold.frozenScopeSnapshot.files.map((f) => f.fileId),
      unorderedEquals(lexicalCorpus.keys));
  expect(coldEvidence.effectKnown, isTrue);
  expect(builds, lexicalCorpus.length);

  _report({
    'corpus': lexicalCorpusVersion,
    'projection': RetrievalService.lexicalProjectionVersion,
    'files': builds,
    'k': _k,
  });
  var answerable = 0;
  var hitAt1 = 0;
  var hitAtK = 0;
  var reciprocalRanks = 0.0;
  var recalls = 0.0;
  var answerableEmpty = 0;
  var unanswerable = 0;
  var unanswerableEmpty = 0;
  final warmMicros = <int>[];
  final regressions = <String>[];
  for (final query in judgedQueries) {
    final evidence = RetrievalExecutionEvidence();
    final timer = Stopwatch()..start();
    final result = await retrieval.retrieve(
        scope: scope,
        query: query.text,
        limit: _k,
        executionEvidence: evidence);
    timer.stop();
    warmMicros.add(timer.elapsedMicroseconds);
    expect(result.perFileIssues, isEmpty, reason: query.id);
    expect(evidence.effectKnown, isTrue, reason: query.id);
    expect(evidence.derivedCacheWritten, isFalse, reason: query.id);
    final hits = result.rankedHits;
    expect(hits.length, lessThanOrEqualTo(_k), reason: query.id);
    if (query == judgedQueries.first) {
      expect(hits.map((h) => h.chunkId), cold.rankedHits.map((h) => h.chunkId));
    }

    final found = <GoldPassage>{};
    final relevantRanks = <int>[];
    for (final (index, hit) in hits.indexed) {
      final matches = query.gold.where((p) =>
          p.fileId == hit.fileId &&
          hit.content.contains(p.excerpt) &&
          (!p.heading || hit.contentKind == RetrievalContentKind.heading));
      if (matches.isNotEmpty) {
        relevantRanks.add(index + 1);
        found.addAll(matches);
      }
    }
    final first = relevantRanks.firstOrNull;
    if (query.gold.isEmpty) {
      unanswerable++;
      if (hits.isEmpty) unanswerableEmpty++;
      final ceiling = _referenceUnanswerableHitCount[query.id]!;
      if (hits.length > ceiling) {
        regressions.add(
            '${query.id} returned ${hits.length} distractors (max $ceiling)');
      }
    } else {
      answerable++;
      if (hits.isEmpty) answerableEmpty++;
      if (first == 1) hitAt1++;
      if (first != null) {
        hitAtK++;
        reciprocalRanks += 1 / first;
      }
      recalls += found.length / query.gold.length;
      final ceiling = _referenceFirstRank[query.id];
      if (ceiling != null &&
          ((first ?? _k + 1) > ceiling || found.length != query.gold.length)) {
        regressions.add('${query.id} first=$first (max $ceiling), '
            'found=${found.length}/${query.gold.length}');
      }
    }
    _report({
      'query': query.id,
      'goldPassages': query.gold.length,
      'top$_k': [
        for (final hit in hits)
          '${hit.fileId}/${hit.partOrdinal}/${hit.windowOrdinal}'
      ],
      'relevantRanks': relevantRanks,
      'firstRelevantRank': first,
      'foundPassages': found.length,
    });
  }

  for (final entry in invalidQueries.entries) {
    await expectLater(
      retrieval.retrieve(scope: scope, query: entry.value, limit: _k),
      throwsA(isA<RetrievalException>().having(
          (e) => e.failure, 'failure', RetrievalFailure.invalidRequest)),
      reason: entry.key,
    );
    _report(
        {'query': entry.key, 'failure': RetrievalFailure.invalidRequest.name});
  }
  // Unretrieved gold contributes zero. Only answerable queries enter these
  // macro averages. Valid unanswerable and invalid cases have their own counts.
  _report({
    'answerable': answerable,
    'firstRankHits': hitAt1,
    'top${_k}Hits': hitAtK,
    'hitAt1': hitAt1 / answerable,
    'hitAt$_k': hitAtK / answerable,
    'mrrAt$_k': reciprocalRanks / answerable,
    'macroRecallAt$_k': recalls / answerable,
    'answerableEmpty': answerableEmpty,
    'answerableOnlyWrongHits': answerable - hitAtK - answerableEmpty,
    'unanswerable': unanswerable,
    'unanswerableEmpty': unanswerableEmpty,
    'unanswerableWithHits': unanswerable - unanswerableEmpty,
    'invalid': invalidQueries.length,
  });
  // Both timings cover retrieve() only. The warm batch includes the same
  // first query and all other valid queries. No latency is a pass condition.
  final sortedWarm = warmMicros.toList()..sort();
  _report({
    'timeUnit': 'us',
    'coldBuildAndFirstQuery': coldTimer.elapsedMicroseconds,
    'warmSameQuery': warmMicros.first,
    'warmValidQueries': warmMicros.length,
    'warmValidTotal': warmMicros.reduce((a, b) => a + b),
    'warmValidP50': sortedWarm[(sortedWarm.length * 0.50).ceil() - 1],
    'warmValidP95': sortedWarm[(sortedWarm.length * 0.95).ceil() - 1],
  });
  expect(regressions, isEmpty, reason: 'Lexical quality regression');
}

void _report(Map<String, Object?> row) {
  stdout.writeln('RAG_BASELINE ${jsonEncode(row)}');
}
