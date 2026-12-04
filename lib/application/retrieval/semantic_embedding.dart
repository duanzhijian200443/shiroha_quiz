import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

enum SemanticFailure {
  invalidRequest,
  scopeEmpty,
  accessDenied,
  scopeChanged,
  sourceChanged,
  artifactMissing,
  artifactCorrupt,
  payloadUnsupported,
  selectionChanged,
  cancelled,
  deadlineExceeded,
  invalidEmbedding,
  resourceLimit,
  fallbackUnverified,
  outcomeUnknown,
  embeddingUnavailable,
  embeddingTemporarilyUnavailable,
}

final class SemanticException implements Exception {
  const SemanticException(this.failure);
  final SemanticFailure failure;

  @override
  String toString() => 'SemanticException(${failure.name})';
}

/// The exact recipient, weights, paired transforms and coordinate format.
final class EmbeddingSpace {
  const EmbeddingSpace({
    required this.backend,
    required this.model,
    required this.revision,
    required this.dimension,
    required this.documentTransform,
    required this.queryTransform,
    this.numericFormat = 'binary64',
  });

  static const maxDimension = 4096;
  final String backend;
  final String model;
  final String revision;
  final int dimension;
  final String documentTransform;
  final String queryTransform;
  final String numericFormat;

  void validate() {
    if (dimension > maxDimension) {
      throw const SemanticException(SemanticFailure.resourceLimit);
    }
    if (dimension < 1 ||
        numericFormat != 'binary64' ||
        backend.trim().isEmpty ||
        model.trim().isEmpty ||
        revision.trim().isEmpty ||
        documentTransform.trim().isEmpty ||
        queryTransform.trim().isEmpty) {
      throw const SemanticException(SemanticFailure.invalidEmbedding);
    }
  }

  @override
  bool operator ==(Object other) =>
      other is EmbeddingSpace &&
      backend == other.backend &&
      model == other.model &&
      revision == other.revision &&
      dimension == other.dimension &&
      documentTransform == other.documentTransform &&
      queryTransform == other.queryTransform &&
      numericFormat == other.numericFormat;

  @override
  int get hashCode => Object.hash(backend, model, revision, dimension,
      documentTransform, queryTransform, numericFormat);
}

enum EmbeddingRole { document, query }

/// In-process context for one encoder call. A recipient only receives texts
/// and their batch-local positions. The opaque identity stays with the adapter.
final class EmbeddingBatch {
  factory EmbeddingBatch(
      EmbeddingSpace space, EmbeddingRole role, List<String> texts) {
    space.validate();
    final count = texts.length;
    if (count > maxDocuments) {
      throw const SemanticException(SemanticFailure.resourceLimit);
    }
    if (count < 1 || (role == EmbeddingRole.query && count != 1)) {
      throw const SemanticException(SemanticFailure.invalidRequest);
    }
    if (role == EmbeddingRole.query) {
      final text = texts[0];
      if (text.runes.take(maxQueryScalars + 1).length > maxQueryScalars) {
        throw const SemanticException(SemanticFailure.resourceLimit);
      }
      final query = text.trim();
      if (query.isEmpty) {
        throw const SemanticException(SemanticFailure.invalidRequest);
      }
      return EmbeddingBatch._(space, role, List.unmodifiable([query]));
    }
    final documents = <String>[];
    var remaining = maxDocumentBytes;
    for (var i = 0; i < count; i++) {
      final text = texts[i];
      if (text.length > remaining) {
        throw const SemanticException(SemanticFailure.resourceLimit);
      }
      remaining -= utf8.encode(text).length;
      if (remaining < 0) {
        throw const SemanticException(SemanticFailure.resourceLimit);
      }
      documents.add(text);
    }
    return EmbeddingBatch._(space, role, List.unmodifiable(documents));
  }

  EmbeddingBatch._(this.space, this.role, this.texts);

  static const maxDocuments = 16;
  static const maxQueryScalars = 200;
  static const maxDocumentBytes = 1 << 20;

  final Object identity = Object();
  final EmbeddingSpace space;
  final EmbeddingRole role;
  final List<String> texts;
}

/// Both operations hand off exactly one input synchronously at method entry.
/// The returned future tracks that transport's actual settlement. Deferred
/// sends and automatic retries would require a separate admission gate.
abstract interface class SemanticEncoder {
  EmbeddingSpace get space;
  bool get remote;
  Future<EmbeddingReply> embedDocuments(EmbeddingBatch batch);
  Future<EmbeddingReply> embedQuery(EmbeddingBatch batch);
}

/// A bounded, validated reply from one admitted call. An adapter must also
/// enforce the request's shape while decoding any incoming representation.
final class EmbeddingReply {
  factory EmbeddingReply(
    EmbeddingBatch expected, {
    required Object identity,
    required EmbeddingRole role,
    required EmbeddingSpace space,
    required List<({Object? position, List<Object?> values})> entries,
  }) {
    if (!identical(identity, expected.identity) ||
        role != expected.role ||
        space != expected.space) {
      throw const SemanticException(SemanticFailure.invalidEmbedding);
    }
    final count = expected.texts.length;
    final entryCount = entries.length;
    if (entryCount > EmbeddingBatch.maxDocuments) {
      throw const SemanticException(SemanticFailure.resourceLimit);
    }
    if (entryCount != count) {
      throw const SemanticException(SemanticFailure.invalidEmbedding);
    }

    // Inspect all positions and shapes before allocating a coordinate buffer.
    final ordered = List<List<Object?>?>.filled(count, null);
    for (var i = 0; i < count; i++) {
      final entry = entries[i];
      final position = entry.position;
      final width = entry.values.length;
      if (width > EmbeddingSpace.maxDimension) {
        throw const SemanticException(SemanticFailure.resourceLimit);
      }
      if (position is! int ||
          position < 0 ||
          position >= count ||
          ordered[position] != null ||
          width != space.dimension) {
        throw const SemanticException(SemanticFailure.invalidEmbedding);
      }
      ordered[position] = entry.values;
    }

    return EmbeddingReply._(
      identity,
      role,
      space,
      List.unmodifiable([
        for (final row in ordered) _normalize(row!, space.dimension),
      ]),
    );
  }

  EmbeddingReply._(this.identity, this.role, this.space, this._vectors);
  final Object identity;
  final EmbeddingRole role;
  final EmbeddingSpace space;
  final List<List<double>> _vectors;
}

/// Returns immutable unit vectors ordered by their original input positions.
List<List<double>> normalizedReply(
    EmbeddingBatch request, EmbeddingReply reply) {
  // A valid reply for an earlier batch is still invalid for this request.
  if (!identical(request.identity, reply.identity) ||
      request.role != reply.role ||
      request.space != reply.space) {
    throw const SemanticException(SemanticFailure.invalidEmbedding);
  }
  return reply._vectors;
}

List<double> _normalize(List<Object?> input, int dimension) {
  final vector = Float64List(dimension);
  var scale = 0.0;
  for (var i = 0; i < dimension; i++) {
    final value = input[i];
    if (value is! num || !value.isFinite) {
      throw const SemanticException(SemanticFailure.invalidEmbedding);
    }
    vector[i] = value.toDouble();
    scale = math.max(scale, vector[i].abs());
  }
  if (scale == 0) {
    throw const SemanticException(SemanticFailure.invalidEmbedding);
  }
  var squares = 0.0;
  for (var i = 0; i < dimension; i++) {
    final scaled = vector[i] / scale;
    vector[i] = scaled;
    squares += scaled * scaled;
  }
  final norm = math.sqrt(squares);
  for (var i = 0; i < dimension; i++) {
    vector[i] /= norm;
  }
  return vector.asUnmodifiableView();
}

/// Scores unit vectors produced by [normalizedReply] in coordinate order.
double cosine(List<double> a, List<double> b) {
  if (a.length > EmbeddingSpace.maxDimension ||
      b.length > EmbeddingSpace.maxDimension) {
    throw const SemanticException(SemanticFailure.resourceLimit);
  }
  if (a.isEmpty || a.length != b.length) {
    throw const SemanticException(SemanticFailure.invalidEmbedding);
  }
  var score = 0.0;
  for (var i = 0; i < a.length; i++) {
    score += a[i] * b[i];
  }
  if (!score.isFinite) {
    throw const SemanticException(SemanticFailure.invalidEmbedding);
  }
  return score.clamp(-1.0, 1.0);
}

int compareUtf8(String a, String b) {
  final left = utf8.encode(a);
  final right = utf8.encode(b);
  final length = math.min(left.length, right.length);
  for (var i = 0; i < length; i++) {
    final difference = left[i] - right[i];
    if (difference != 0) return difference;
  }
  return left.length.compareTo(right.length);
}
