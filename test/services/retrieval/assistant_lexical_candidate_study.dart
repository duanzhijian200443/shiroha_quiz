import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shiroha_quiz/application/retrieval/retrieval.dart';
import 'package:shiroha_quiz/application/retrieval/retrieval_service.dart';
import 'package:shiroha_quiz/data/repositories/retrieval_index_repository.dart';

import '../../data/repositories/support/retrieval_index_fixture.dart';
import 'assistant_lexical_fixture.dart';
import 'lexical_quality_fixture.dart';

// Run rag_lazy_artifact_provisioning_integration_test.dart with the expanded
// reporter and --plain-name 'offline lexical candidate study'. LEXICAL_STUDY
// rows report synthetic source positions, one-based gold IDs and actual MATCH
// counts. Both merge orders replay the same bounded pair of SQLite rankings.
const _limit = 3;

// A study row is a pre-clipping SQLite result from one authorized synthetic
// file set. File names, labels, question IDs and judgments have no role in
// triggering a search or selecting a source. Positions are only for reporting.
typedef _Row = Map<String, Object?>;
typedef _Source = (String, String, int);
typedef _Released = ({_Row row, String text, double score});

extension on _Row {
  String get file => this['file_id']! as String;
  _Source get source =>
      (file, this['artifact_id']! as String, this['revision']! as int);
  (_Source, String) get identity => (source, this['chunk_id']! as String);
  int get part => this['part_ordinal']! as int;
  String get position => '$file/$part/${this['window_ordinal']}';
  String get body => this['safe_content']! as String;
  double get lexicalScore => -(this['raw_rank']! as num).toDouble();
}

// The longest contiguous Chinese clause is the part of a mixed or fragmented
// query that strict OR can entirely miss. Use the first clause on a length tie.
List<String> _weakClause(String query, List<_Row> strict) {
  if (strict.isEmpty) return const [];
  var longest = '';
  for (final m in RegExp(r'[\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff]+')
      .allMatches(query)) {
    final run = m.group(0)!;
    if (run.length > longest.length) longest = run;
  }
  final terms = lexicalProjection(longest).split(' ');
  if (terms.toSet().length < 3) return const [];
  for (final row in strict) {
    final present =
        lexicalProjection("${row['safe_heading'] ?? ''} ${row.body}")
            .split(' ');
    if (present.any(terms.contains)) return const [];
  }
  return terms;
}

// Corroboration requires different, non-overlapping query bigrams in two
// distinct source parts of one F1 generation. Overlapping windows of a single
// part and inherited headings cannot manufacture that second observation.
List<_Row> _corroborated(List<String> clause, List<_Row> supplement) {
  final evidence = <_Row, List<int>>{};
  for (final row in supplement) {
    final bodyTerms = lexicalProjection(row.body).split(' ').toSet();
    evidence[row] = [
      for (final (offset, term) in clause.indexed)
        if (bodyTerms.contains(term)) offset
    ];
  }
  final supported = <_Source>{};
  for (final a in evidence.entries) {
    for (final b in evidence.entries) {
      if (a.key.source != b.key.source || a.key.part == b.key.part) continue;
      if (a.value.any((i) =>
          b.value.any((j) => (i - j).abs() >= 2 && clause[i] != clause[j]))) {
        supported.add(a.key.source);
      }
    }
  }
  return [
    for (final row in supplement)
      if (supported.contains(row.source) && evidence[row]!.isNotEmpty) row
  ];
}

// Keep the first occurrence from the chosen arm, in its original within-MATCH
// SQLite order. BM25 remains attached to its own expression.
List<_Row> _distinct(Iterable<_Row> rows) {
  final seen = <(_Source, String)>{};
  return rows.where((row) => seen.add(row.identity)).toList();
}

Future<void> _supplement(RetrievalResult baseline, List<String> clause) async {
  final terms = clause.toSet();
  expect(terms.length, lessThanOrEqualTo(RetrievalService.maxTokens));
  final result = await SqliteRetrievalIndexRepository().search(
      snapshots: baseline.frozenScopeSnapshot.files,
      matchExpression: terms.map((t) => '"$t"').join(' OR '),
      limit: RetrievalService.maxLimit,
      maxHitBytes: RetrievalService.maxHitBytes,
      maxResultBytes: RetrievalService.maxResultBytes);
  expect(result.sourceChangedFileIds, isEmpty);
  expect(result.unavailableIndexFileIds, isEmpty);
}

List<_Released> _release(List<_Row> ranked,
    {required bool fused,
    int limit = _limit,
    int hitBytes = RetrievalService.maxHitBytes,
    int totalBytes = RetrievalService.maxResultBytes}) {
  final released = <_Released>[];
  var used = 0;
  for (final (i, row) in ranked.take(limit).indexed) {
    final bytes = utf8.encode(row.body);
    var n = bytes.length;
    if (n > hitBytes) {
      n = hitBytes;
      while (n > 0 && bytes[n] & 0xc0 == 0x80) {
        n--;
      }
    }
    if (used + n > totalBytes) break;
    used += n;
    released.add((
      row: row,
      text: n == bytes.length ? row.body : utf8.decode(bytes.sublist(0, n)),
      score: fused ? 1.0 / (i + 1) : row.lexicalScore
    ));
  }
  return released;
}

({int? first, List<int> covered}) _evidence(
    JudgedQuery q, List<_Released> results) {
  int? first;
  final covered = <int>{};
  for (final (i, result) in results.indexed) {
    for (final (j, gold) in q.gold.indexed) {
      if (result.row.file == gold.fileId &&
          result.text.contains(gold.excerpt) &&
          (!gold.heading || result.row['kind'] == 'heading')) {
        first ??= i + 1;
        covered.add(j + 1);
      }
    }
  }
  return (first: first, covered: covered.toList()..sort());
}

List<String> _positions(Iterable<_Row> rows) =>
    rows.map((row) => row.position).toList();

int? _rawFirst(JudgedQuery q, List<_Row> rows) => _evidence(q, [
      for (final row in rows)
        (row: row, text: row.body, score: row.lexicalScore)
    ]).first;

void registerCandidateStudy({
  required Future<void> Function(Map<String, String> docs) prepare,
  required Future<RetrievalResult> Function(String query) search,
  required Future<void> Function(String file, String markdown, String term)
      indexUnselected,
  required RetrievalRuntimeProbe Function() probe,
  required int Function() matchCount,
  required Map<String, List<String>> strictOrder,
}) {
  final earlier = [
    for (final q in heldOutAnswers)
      JudgedQuery(q.file, q.query, [GoldPassage(q.file, q.excerpt)]),
    for (final (i, q) in heldOutUnanswerable.indexed)
      JudgedQuery('held-out-empty-$i', q.query, const []),
  ];
  final binding = [
    for (final q in bindingAnswers)
      JudgedQuery(q.id, q.query, [const GoldPassage('press', bindingAnswer)]),
    for (final q in bindingControls)
      JudgedQuery(
          q.id, q.query, [const GoldPassage('shelf', bindingDirectory)]),
    for (final q in bindingUnanswerable) JudgedQuery(q.id, q.query, const []),
  ];
  final distractors = {
    'mixed-paraphrase': 'catalog',
    for (final q in heldOutAnswers) q.file: q.distractor,
    for (final q in bindingAnswers) q.id: 'shelf',
  };
  // Freeze the observed baseline count and file multiset. For the candidates
  // these define a ceiling and an allowlist. Returning fewer is admissible.
  final baselineNegatives = {
    for (final q in judgedQueries.where((q) => q.gold.isEmpty))
      q.id: strictOrder[q.id]!.map((p) => p.split('/').first).toList(),
    for (final (i, q) in heldOutUnanswerable.indexed)
      'held-out-empty-$i': q.allowedFiles,
    for (final q in bindingUnanswerable) q.id: ['shelf'],
  };

  for (final (label, docs, questions) in [
    (lexicalCorpusVersion, lexicalCorpus, judgedQueries),
    ('held-out', heldOutDocuments, earlier),
    ('bookbinding', bindingDocuments, binding),
  ]) {
    test('offline lexical candidate study $label', () async {
      await prepare(docs);
      final totals = {'assistant': 0, 'append': 0, 'corroborated': 0};
      final gaps = {for (final arm in totals.keys) arm: <String>[]};

      for (final q in questions) {
        final scans = <List<_Row>>[];
        probe().inspectRankedRows = scans.add;
        final before = matchCount();
        final baseline = await search(q.text);
        expect(baseline.perFileIssues, isEmpty);
        expect(baseline.frozenScopeSnapshot.files.map((s) => s.fileId),
            unorderedEquals(docs.keys));
        final baselineCount = matchCount() - before;
        expect(scans.length, baselineCount);
        expect(baselineCount, inInclusiveRange(1, 2));
        final strict = scans.first;
        final original = scans.last;
        final assistant = _release(original, fused: false);
        expect(assistant.map((r) => (r.row.identity.$2, r.text, r.score)),
            baseline.rankedHits.map((h) => (h.chunkId, h.content, h.score)));
        expect(assistant.map((r) => r.row.lexicalScore),
            baseline.rankedHits.map((h) => h.lexicalScore));
        if (strictOrder.containsKey(q.id)) {
          expect(_positions(strict), strictOrder[q.id], reason: q.id);
        }
        if (bindingAnswers.any((item) => item.id == q.id)) {
          // Assert the new topic actually reproduces the weak strict shape
          // before trying any alternative expression.
          expect(_positions(strict), ['shelf/1/0'], reason: q.id);
          expect(_evidence(q, _release(strict, fused: false)).first, isNull);
        }
        final baselineQuality = _evidence(q, assistant);
        if (q.id == 'natural-question' ||
            heldOutAnswers.any((h) => h.file == q.id) ||
            bindingControls.any((h) => h.id == q.id)) {
          expect(baselineQuality.first, 1, reason: q.id);
        }
        if (baselineQuality.first != null) {
          expect(baselineQuality.covered.length, q.gold.length, reason: q.id);
        }
        final permitted = baselineNegatives[q.id];
        if (permitted != null) {
          expect(assistant.map((r) => r.row.file), unorderedEquals(permitted),
              reason: q.id);
        }

        final clause = _weakClause(q.text, strict);
        var supplemental = <_Row>[];
        if (clause.isNotEmpty) {
          expect(baselineCount, 1, reason: 'zero and weak paths are exclusive');
          await _supplement(baseline, clause);
          supplemental = scans.last;
        }
        final measured = matchCount() - before;
        expect(measured, baselineCount + (clause.isEmpty ? 0 : 1));
        expect(scans.length, measured);
        expect(scans.expand((s) => s).every((r) => docs.containsKey(r.file)),
            isTrue,
            reason: 'original selected files only');
        expect(measured, lessThanOrEqualTo(2));
        expect(strict.length, lessThanOrEqualTo(_limit));
        expect(
            supplemental.length, lessThanOrEqualTo(RetrievalService.maxLimit));
        final promoted = _corroborated(clause, supplemental);

        final row = <String, Object?>{
          'case': q.id,
          'goldCount': q.gold.length,
          'negativeCeiling': permitted?.length,
          'allowedNegativeFiles': permitted,
          'strictRaw': _positions(strict),
          'zeroRetryRaw': baselineCount == 2 ? _positions(original) : null,
          'weakRaw': clause.isNotEmpty ? _positions(supplemental) : null,
          'weakRawFirst': _rawFirst(q, supplemental),
        };
        for (final (arm, ranked, fused) in [
          ('assistant', original, false),
          (
            'append',
            _distinct([...original, ...supplemental]),
            supplemental.isNotEmpty
          ),
          (
            'corroborated',
            _distinct([...promoted, ...original]),
            promoted.isNotEmpty
          ),
        ]) {
          final released = _release(ranked, fused: fused);
          final quality = _evidence(q, released);
          final first = quality.first;
          final mergedFirst = _rawFirst(q, ranked);
          if (q.id == 'mixed-paraphrase') {
            expect(
                (mergedFirst, first),
                switch (arm) {
                  'assistant' => (null, null),
                  'append' => (4, null),
                  _ => (3, 3)
                });
          }
          if (arm == 'corroborated' && q.id == 'binding-price') {
            expect(_positions(released.map((r) => r.row)),
                ['press/1/0', 'press/0/0', 'shelf/1/0']);
          }
          final failures = gaps[arm]!;
          if (first != null) totals[arm] = totals[arm]! + 1;
          if (baselineQuality.first != null &&
              (first == null ||
                  first > baselineQuality.first! ||
                  !quality.covered
                      .toSet()
                      .containsAll(baselineQuality.covered))) {
            failures.add('${q.id}/prior-evidence');
          }
          final distractor = distractors[q.id];
          if (distractor != null) {
            final other = ranked.indexWhere((hit) => hit.file == distractor);
            if (first == null || (other >= 0 && first >= other + 1)) {
              failures.add('${q.id}/before-distractor');
            }
          }
          if (permitted != null &&
              (released.length > permitted.length ||
                  released.any((r) => !permitted.contains(r.row.file)))) {
            failures.add('${q.id}/negative');
          }
          row[arm] = {
            'matches': arm == 'assistant' ? baselineCount : measured,
            'merged': _positions(ranked),
            'mergedFirst': mergedFirst,
            'final': _positions(released.map((r) => r.row)),
            'first': first,
            'covered': quality.covered,
            if (fused)
              'scores': [
                for (final hit in released)
                  {
                    'arm': supplemental.contains(hit.row) ? 'weak' : 'strict',
                    'score': hit.score,
                    'lexicalScore': hit.row.lexicalScore,
                  }
              ],
          };
        }
        stdout.writeln('LEXICAL_STUDY ${jsonEncode(row)}');
      }
      if (label == lexicalCorpusVersion) {
        for (final arm in totals.keys) {
          if (totals[arm]! < 15) gaps[arm]!.add('top3<15/16');
        }
      }
      stdout.writeln('LEXICAL_STUDY ${jsonEncode({
            'suite': label,
            'answerable': questions.where((q) => q.gold.isNotEmpty).length,
            'top3': totals,
            'gaps': gaps
          })}');
      // Pin the measured outcomes, including the failed acceptance conditions.
      // A green study reproduces these results. Each candidate still has to
      // satisfy every quality gate before anyone can propose enabling it.
      final (counts, assistantGaps, appendGaps, corroboratedGaps) =
          switch (label) {
        lexicalCorpusVersion => (
            [14, 14, 15],
            ['mixed-paraphrase/before-distractor', 'top3<15/16'],
            ['mixed-paraphrase/before-distractor', 'top3<15/16'],
            <String>[]
          ),
        'held-out' => ([2, 2, 2], <String>[], <String>[], <String>[]),
        'bookbinding' => (
            [2, 4, 4],
            [
              'binding-mixed/before-distractor',
              'binding-chinese/before-distractor'
            ],
            [
              'binding-mixed/before-distractor',
              'binding-chinese/before-distractor',
              'binding-freight/negative',
              'binding-price/negative'
            ],
            ['binding-price/negative']
          ),
        _ => throw StateError('Unexpected study corpus')
      };
      expect(totals, {
        'assistant': counts[0],
        'append': counts[1],
        'corroborated': counts[2]
      });
      expect(gaps, {
        'assistant': assistantGaps,
        'append': appendGaps,
        'corroborated': corroboratedGaps
      });
    });
  }

  test('offline lexical candidate study excludes an indexed unselected file',
      () async {
    await indexUnselected('press', bindingDocuments['press']!, '衬纸');
    await prepare({'shelf': bindingDocuments['shelf']!});
    final scans = <List<_Row>>[];
    probe().inspectRankedRows = scans.add;
    final before = matchCount();
    final query = bindingAnswers.first.query;
    final result = await search(query);
    expect(result.frozenScopeSnapshot.files.map((s) => s.fileId), ['shelf']);
    expect(_positions(scans.single), ['shelf/1/0']);
    final clause = _weakClause(query, scans.single);
    expect(clause, isNotEmpty);
    await _supplement(result, clause);
    expect(scans, hasLength(2));
    expect(scans.last, isEmpty);
    expect(matchCount() - before, 2);
  });

  test('offline lexical candidate study deduplicates before UTF-8 clipping',
      () {
    final row = <String, Object?>{
      'file_id': 'one',
      'artifact_id': 'generation',
      'revision': 1,
      'chunk_id': 'first',
      'safe_content': '甲乙',
      'raw_rank': -0.25
    };
    final other = {...row, 'chunk_id': 'second', 'safe_content': 'abc'};
    final ranked = _distinct([
      row,
      {...row, 'raw_rank': -8.0},
      other
    ]);
    expect(ranked, [row, other]);
    final clipped = _release(ranked, fused: true, hitBytes: 5, totalBytes: 6);
    expect(clipped.map((h) => (h.text, h.score, h.row.lexicalScore)),
        [('甲', 1.0, .25), ('abc', .5, .25)]);
    expect(_release(ranked, fused: true, totalBytes: 7).single.row, row);
    expect(_release(ranked, fused: true, limit: 1).single.row, row);
  });
}
