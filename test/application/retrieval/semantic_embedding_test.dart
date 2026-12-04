import 'dart:collection';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:shiroha_quiz/application/retrieval/semantic_embedding.dart';

void main() {
  final space = _space();
  final invalid = _failure(SemanticFailure.invalidEmbedding);
  final overLimit = _failure(SemanticFailure.resourceLimit);

  test('identity includes the recipient, model, revision and both transforms',
      () {
    expect(_space(), space);
    expect(_space().hashCode, space.hashCode);
    final batch = EmbeddingBatch(space, EmbeddingRole.query, ['茗']);
    for (final other in [
      _space(backend: 'second-receiver'),
      _space(model: 'other-model'),
      _space(revision: 'r2'),
      _space(dimension: 3),
      _space(documentTransform: 'doc.v2'),
      _space(queryTransform: 'query.v2'),
      _space(numericFormat: 'binary32'),
    ]) {
      expect(other, isNot(space));
      expect(
          () => _reply(
              batch,
              [
                (position: 0, values: [1, 0])
              ],
              space: other),
          invalid);
    }
    for (final other in [
      _space(backend: ' '),
      _space(model: ''),
      _space(revision: ''),
      _space(documentTransform: ''),
      _space(queryTransform: ''),
      _space(numericFormat: 'binary32'),
      _space(dimension: 0),
    ]) {
      expect(other.validate, invalid);
    }
    expect(_space(dimension: 4097).validate, overLimit);
  });

  test('batches snapshot permitted texts and give each call a fresh identity',
      () {
    final source = ['  红茶  '];
    final first = EmbeddingBatch(space, EmbeddingRole.document, source);
    final second = EmbeddingBatch(space, EmbeddingRole.document, source);
    source[0] = 'changed';
    expect(first.texts, ['  红茶  ']);
    expect(() => first.texts.clear(), throwsUnsupportedError);
    var reads = 0;
    final changing = _ReadProbe<String>(1, (_) => ++reads == 1 ? '茶' : '水');
    expect(
        EmbeddingBatch(space, EmbeddingRole.document, changing).texts, ['茶']);
    expect(reads, 1);
    expect(identical(first.identity, second.identity), isFalse);
    final reply = _reply(first, [
      (position: 0, values: [1, 0])
    ]);
    expect(() => normalizedReply(second, reply), invalid);
    expect(
        () => _reply(
            first,
            [
              (position: 0, values: [1, 0])
            ],
            identity: second.identity),
        invalid);
    expect(
        () => _reply(
            first,
            [
              (position: 0, values: [1, 0])
            ],
            role: EmbeddingRole.query),
        invalid);
  });

  test('query scalar bound precedes trimming and batches enforce hard limits',
      () {
    final query = '𠀀' * 200;
    expect(EmbeddingBatch(space, EmbeddingRole.query, [query]).texts, [query]);
    expect(EmbeddingBatch(space, EmbeddingRole.query, ['  茗 ']).texts, ['茗']);
    expect(() => EmbeddingBatch(space, EmbeddingRole.query, [' $query']),
        overLimit);
    for (final texts in <List<String>>[
      [],
      [' '],
      ['茗', '茶']
    ]) {
      expect(() => EmbeddingBatch(space, EmbeddingRole.query, texts),
          _failure(SemanticFailure.invalidRequest));
    }
    expect(
        EmbeddingBatch(space, EmbeddingRole.document, List.filled(16, '茶'))
            .texts
            .length,
        16);
    expect(
        () => EmbeddingBatch(
            space, EmbeddingRole.document, _ReadProbe<String>(17)),
        overLimit);
    final half = '𠀀' * (512 * 1024 ~/ 4);
    expect(
        EmbeddingBatch(space, EmbeddingRole.document, [half, half])
            .texts
            .length,
        2);
    expect(
        () => EmbeddingBatch(space, EmbeddingRole.document, [half, half, 'a']),
        overLimit);
  });

  test('explicit positions reorder rows and the validated reply is immutable',
      () {
    final batch = EmbeddingBatch(space, EmbeddingRole.document, ['茶', '水']);
    final coordinates = [3.0, 4.0];
    final entries = [
      (position: 1, values: <double>[0, -2]),
      (position: 0, values: coordinates),
    ];
    final reply = _reply(batch, entries);
    coordinates[0] = double.nan;
    entries.clear();
    final vectors = normalizedReply(batch, reply);
    expect(vectors[0], [0.6, 0.8]);
    expect(vectors[1], [0.0, -1.0]);
    expect(() => vectors.clear(), throwsUnsupportedError);
    expect(() => vectors[0][0] = 0, throwsUnsupportedError);
  });

  for (final role in EmbeddingRole.values) {
    test('${role.name} rejects malformed positions, shapes and coordinates',
        () {
      final batch = EmbeddingBatch(space, role, ['茗']);
      for (final entries in <List<_Entry>>[
        [],
        [
          (position: 0, values: [1, 0]),
          (position: 0, values: [1, 0])
        ],
        [
          (position: -1, values: [1, 0])
        ],
        [
          (position: 1, values: [1, 0])
        ],
        [
          (position: 0.0, values: [1, 0])
        ],
        [
          (position: '0', values: [1, 0])
        ],
        [
          (position: null, values: [1, 0])
        ],
        [(position: 0, values: [])],
        [
          (position: 0, values: [1])
        ],
        [
          (position: 0, values: [1, 0, 1])
        ],
        [
          (position: 0, values: [double.nan, 0])
        ],
        [
          (position: 0, values: [0, double.infinity])
        ],
        [
          (position: 0, values: [double.negativeInfinity, 0])
        ],
        [
          (position: 0, values: [0, -0.0])
        ],
        [
          (position: 0, values: ['1', 0])
        ],
        [
          (position: 0, values: [true, 0])
        ],
        [
          (position: 0, values: [1, null])
        ],
      ]) {
        expect(() => _reply(batch, entries), invalid);
      }
    });
  }

  test('equal reply count cannot hide a duplicate position', () {
    final batch = EmbeddingBatch(space, EmbeddingRole.document, ['红茶', '绿茶']);
    expect(
        () => _reply(batch, [
              (position: 0, values: [1, 0]),
              (position: 0, values: [2, 0]),
            ]),
        invalid);
  });

  test('checks entry count and every shape before reading any coordinates', () {
    final batch = EmbeddingBatch(space, EmbeddingRole.document, ['茶', '水']);
    expect(() => _reply(batch, _ReadProbe<_Entry>(17)), overLimit);
    expect(() => _reply(batch, _ReadProbe<_Entry>(3)), invalid);
    for (final length in [3, 4097]) {
      expect(
          () => _reply(batch, [
                (position: 0, values: _ReadProbe<Object?>(2)),
                (position: 1, values: _ReadProbe<Object?>(length)),
              ]),
          length == 4097 ? overLimit : invalid);
    }
  });

  test('binary64 normalization scales first at both finite extremes', () {
    final batch = EmbeddingBatch(space, EmbeddingRole.document, ['a', 'b']);
    final vectors = normalizedReply(
      batch,
      _reply(batch, [
        (position: 0, values: [double.maxFinite, double.maxFinite]),
        (position: 1, values: [double.minPositive, -double.minPositive]),
      ]),
    );
    final c = 1 / math.sqrt(2);
    expect(vectors, [
      [c, c],
      [c, -c]
    ]);
    expect(cosine(vectors[0], vectors[1]), 0);
    final full = EmbeddingBatch(
        _space(dimension: 4096), EmbeddingRole.query, ['full dimension']);
    final vector = normalizedReply(
        full,
        _reply(full, [
          (position: 0, values: List.filled(4096, double.maxFinite)),
        ])).single;
    expect(vector.length, 4096);
    expect(vector.every((v) => v == 1 / 64), isTrue);
    expect(cosine(vector, vector), 1);
  });

  test('cosine preserves negative and zero scores and clamps rounding residue',
      () {
    final query = [1.0, 0.0];
    expect(cosine(query, [0.6, 0.8]), 0.6);
    expect(cosine(query, [0, 1]), 0);
    expect(cosine(query, [-1, 0]), -1);
    final c = 1 / math.sqrt(3);
    final diagonal = [c, c, c];
    expect(cosine(diagonal, diagonal), 1);
    expect(cosine(diagonal, [-c, -c, -c]), -1);
    expect(() => cosine(query, [1]), invalid);
    expect(() => cosine(query, [double.nan, 0]), invalid);
    expect(() => cosine(query, [0, double.infinity]), invalid);
  });

  test('ties compare identifiers in binary UTF-8 order including prefixes', () {
    final ids = ['𐀀', '\uE000', 'aa', 'a']..sort(compareUtf8);
    expect(ids, ['a', 'aa', '\uE000', '𐀀']);
    expect(compareUtf8('𐀀', '𐀀'), 0);
  });
}

EmbeddingSpace _space({
  String backend = 'fixture',
  String model = 'tea',
  String revision = 'r1',
  int dimension = 2,
  String documentTransform = 'doc.v1',
  String queryTransform = 'query.v1',
  String numericFormat = 'binary64',
}) =>
    EmbeddingSpace(
      backend: backend,
      model: model,
      revision: revision,
      dimension: dimension,
      documentTransform: documentTransform,
      queryTransform: queryTransform,
      numericFormat: numericFormat,
    );

typedef _Entry = ({Object? position, List<Object?> values});

EmbeddingReply _reply(EmbeddingBatch batch, List<_Entry> entries,
        {Object? identity, EmbeddingRole? role, EmbeddingSpace? space}) =>
    EmbeddingReply(
      batch,
      identity: identity ?? batch.identity,
      role: role ?? batch.role,
      space: space ?? batch.space,
      entries: entries,
    );

Matcher _failure(SemanticFailure failure) => throwsA(isA<SemanticException>()
    .having((error) => error.failure, 'failure', failure));

final class _ReadProbe<T> extends ListBase<T> {
  _ReadProbe(this.length, [this.read]);
  final T Function(int)? read;
  @override
  final int length;
  @override
  set length(int value) => throw UnsupportedError('fixed');
  @override
  T operator [](int index) {
    if (read == null) throw StateError('Unexpected element access');
    return read!(index);
  }

  @override
  void operator []=(int index, T value) => throw UnsupportedError('fixed');
}
