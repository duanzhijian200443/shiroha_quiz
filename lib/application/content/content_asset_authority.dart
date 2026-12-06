import '../../domain/assets/sourced_asset_ref.dart';

/// Safe result returned after transient bytes have crossed into durable
/// managed storage. The storage key remains infrastructure-only.
final class ContentAssetWriteResult {
  const ContentAssetWriteResult({
    required this.storageKey,
    required this.sha256,
    required this.sizeBytes,
    required this.mimeType,
    this.created = false,
  });

  final String storageKey;
  final String sha256;
  final int sizeBytes;
  final String mimeType;

  /// True only when this call created the managed identity. An idempotent
  /// write against an existing identity is never candidate-owned.
  final bool created;
}

/// A write failed after this operation made a new identity visible. The
/// candidate lease must retain that identity for exact rollback or recovery.
final class ContentAssetWriteVisibilityException implements Exception {
  const ContentAssetWriteVisibilityException();

  @override
  String toString() => 'ContentAssetWriteVisibilityException';
}

/// Bounded ownership token for assets acquired while building one transient
/// OCR candidate. It contains only source-qualified safe identities; it is
/// never persisted as question content or a provider locator.
final class ContentAssetCandidateLease {
  ContentAssetCandidateLease({
    required this.sourceId,
    required Iterable<String> localAssetIds,
  }) : localAssetIds = List<String>.unmodifiable(localAssetIds.toSet());

  final String sourceId;
  final List<String> localAssetIds;
}

/// Safe, count-only outcome for one transient candidate rollback attempt.
///
/// The outcome intentionally carries no paths, exceptions, or provider data.
/// Missing identities are idempotent and distinct from identities whose
/// deletion could not be completed.
final class ContentAssetRollbackResult {
  const ContentAssetRollbackResult({
    this.deletedCount = 0,
    this.missingCount = 0,
    this.failedCount = 0,
  });

  final int deletedCount;
  final int missingCount;
  final int failedCount;

  bool get isComplete => failedCount == 0;
}

/// Redacted inventory row used by bounded backup export and restore checks.
final class ContentAssetRecord {
  const ContentAssetRecord({
    required this.sourceId,
    required this.localAssetId,
    required this.storageKey,
    required this.sizeBytes,
    required this.sha256,
  });

  final String sourceId;
  final String localAssetId;
  final String storageKey;
  final int sizeBytes;
  final String sha256;
}

/// Application port for transient OCR bytes and source-qualified durable
/// content asset resolution. Implementations own filesystem and integrity
/// details; callers never receive provider locators or payload bodies.
abstract interface class ContentAssetStore {
  String storageKey({required String sourceId, required String localAssetId});

  Future<ContentAssetWriteResult> storeBytes({
    required String sourceId,
    required String localAssetId,
    required List<int> bytes,
    required String mimeType,
  });

  ContentAssetWriteResult storeBytesSync({
    required String sourceId,
    required String localAssetId,
    required List<int> bytes,
    required String mimeType,
  });

  /// Deletes only the identities owned by one candidate lease. Implementations
  /// must make this operation idempotent and must not perform namespace-wide
  /// or unrelated asset cleanup.
  Future<ContentAssetRollbackResult> deleteCandidateAssets(
    ContentAssetCandidateLease lease,
  );

  /// With [requirePlainFile], recheck that the managed file and its directories
  /// are regular entries before reading it for the backup copy.
  List<int>? readAssetBytes({
    required String sourceId,
    required String localAssetId,
    bool requirePlainFile = false,
  });

  Future<bool> assetExists({
    required String sourceId,
    required String localAssetId,
  });

  /// Lists healthy assets in source-qualified order. With [identities], only
  /// matching files may be opened. An empty selection needs no inventory.
  Future<List<ContentAssetRecord>> listAssets(
      {Set<(String, String)>? identities});
}

/// Application port used by the persistence boundary to prove that every
/// reachable typed image already has independently durable bytes.
///
/// The port exposes no path, URL, provider payload, or file-system object.
/// Implementations own integrity checks and may fail closed.
abstract interface class ContentAssetAuthority {
  bool isDurableAssetReady(SourcedAssetRef asset);
}

/// Presentation read port. The renderer receives this dependency explicitly
/// through [ContentAssetResolverScope]; no global URL/path resolver exists.
abstract interface class ContentAssetResolver {
  List<int>? resolveAssetBytes({
    required String sourceId,
    required String localAssetId,
  });

  Future<List<int>?> resolveAssetBytesAsync({
    required String sourceId,
    required String localAssetId,
  });
}
