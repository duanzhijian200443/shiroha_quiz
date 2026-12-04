import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shiroha_quiz/application/file_library/file_library_ports.dart';
import 'package:shiroha_quiz/application/parsed_artifacts/current_artifact_read_admission.dart';
import 'package:shiroha_quiz/application/parsed_artifacts/parsed_artifact_lifecycle.dart';
import 'package:shiroha_quiz/application/parsed_artifacts/parsed_artifact_ports.dart';
import 'package:shiroha_quiz/application/content/content_asset_reclamation_reset.dart';
import 'package:shiroha_quiz/application/retrieval/retrieval.dart';
import 'package:shiroha_quiz/application/retrieval/retrieval_ports.dart';
import 'package:shiroha_quiz/core/database/database_helper.dart';
import 'package:shiroha_quiz/core/observability/log_record.dart';
import 'package:shiroha_quiz/core/observability/log_writer.dart';
import 'package:shiroha_quiz/data/models/ai_engine_profile.dart';
import 'package:shiroha_quiz/data/repositories/content_asset_reclamation_observation_repository.dart';
import 'package:shiroha_quiz/data/repositories/content_asset_root_page_repository.dart';
import 'package:shiroha_quiz/data/repositories/library_file_repository.dart';
import 'package:shiroha_quiz/data/repositories/parsed_artifact_repository.dart';
import 'package:shiroha_quiz/data/repositories/retrieval_index_repository.dart';
import 'package:shiroha_quiz/domain/assets/library_file.dart';
import 'package:shiroha_quiz/domain/assets/parsed_artifact.dart';
import 'package:shiroha_quiz/domain/assets/asset_ref.dart';
import 'package:shiroha_quiz/domain/content/content_node.dart';
import 'package:shiroha_quiz/domain/content/rich_content.dart';
import 'package:shiroha_quiz/domain/retrieval/retrieval_chunk.dart';
import 'package:shiroha_quiz/domain/source/parsed_artifact_payload_codec.dart';
import 'package:shiroha_quiz/domain/source/source_document.dart';
import 'package:shiroha_quiz/domain/source/source_part.dart';
import 'package:shiroha_quiz/domain/source/source_ref.dart';
import 'package:shiroha_quiz/services/file_library/content_asset_lifecycle_maintenance_service.dart';
import 'package:shiroha_quiz/services/file_library/managed_artifact_storage.dart';
import 'package:shiroha_quiz/services/file_library/managed_artifact_storage_adapter.dart';
import 'package:shiroha_quiz/services/file_library/managed_file_storage_adapter.dart';
import 'package:shiroha_quiz/services/file_library/managed_content_asset_store.dart';
import 'package:shiroha_quiz/services/import_pipeline/ocr_document.dart';
import 'package:shiroha_quiz/services/import_pipeline/ocr_document_client.dart';
import 'package:shiroha_quiz/services/parsed_artifacts/ocr_parsed_artifact_generation_adapter.dart';
import 'package:shiroha_quiz/services/parsed_artifacts/parsed_artifact_lifecycle_service.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _sha256A =
    'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad';
const _sha256B =
    'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855';

const _options = ParsedArtifactParseOptions(
  routeSelection: ParsedArtifactRouteSelection.auto,
);

LibraryFile seededFile({
  String fileId = 'file-1',
  String sha256 = _sha256A,
  String storageKey = 'library/file-1',
  String displayName = 'source.pdf',
}) {
  return LibraryFile(
    fileId: fileId,
    displayName: displayName,
    mimeType: 'application/pdf',
    sizeBytes: 3,
    sha256: sha256,
    storageKey: storageKey,
    createdAt: DateTime.utc(2026, 8, 12),
  );
}

class _FakeGenerationPort implements ParsedArtifactGenerationPort {
  int resolveCalls = 0;
  int generateCalls = 0;
  ParsedArtifactGenerationException? resolveError;
  ParsedArtifactGenerationException? generateError;
  Object? unexpectedGenerateError;
  Completer<void>? pause;
  String? overrideSourceId;
  SourceDocument Function(String sourceId, LibraryFile file)? documentOverride;
  ParsedArtifactGenerationPlan Function(ParsedArtifactRouteSelection selection)?
      planOverride;

  @override
  Future<ParsedArtifactGenerationPlan> resolvePlan({
    required LibraryFile file,
    required ParsedArtifactParseOptions options,
  }) async {
    resolveCalls++;
    if (resolveError != null) throw resolveError!;
    if (planOverride != null) {
      return planOverride!(options.routeSelection);
    }
    final route = switch (options.routeSelection) {
      ParsedArtifactRouteSelection.auto => 'pdf_text',
      ParsedArtifactRouteSelection.pdfText => 'pdf_text',
      ParsedArtifactRouteSelection.docxText => 'docx_text',
      ParsedArtifactRouteSelection.txt => 'txt',
      ParsedArtifactRouteSelection.markdown => 'markdown',
      ParsedArtifactRouteSelection.ocrPdf => 'ocr_pdf',
      ParsedArtifactRouteSelection.ocrImage => 'ocr_image',
    };
    return ParsedArtifactGenerationPlan(
      parserRoute: route,
      parserVersion: '1.0.0',
      optionsSchemaVersion: 1,
    );
  }

  @override
  Future<SourceDocument> generate({
    required LibraryFile file,
    required String artifactId,
    required ParsedArtifactGenerationPlan plan,
  }) async {
    generateCalls++;
    if (pause != null) await pause!.future;
    if (generateError != null) {
      final error = generateError!;
      generateError = null;
      throw error;
    }
    if (unexpectedGenerateError != null) {
      final error = unexpectedGenerateError!;
      unexpectedGenerateError = null;
      throw error;
    }
    final sourceId = overrideSourceId ?? artifactId;
    final override = documentOverride;
    if (override != null) return override(sourceId, file);
    return SourceDocument(
      sourceId: sourceId,
      displayLabel: file.displayName,
      parts: <SourcePart>[
        SourceContentPart(
          sourceRef: SourceRef.document(sourceId: sourceId),
          content: RichContent(
            nodes: const <ContentNode>[TextNode('parsed')],
          ),
        ),
      ],
    );
  }
}

class _ConflictInjectingRepository implements ParsedArtifactRepositoryPort {
  _ConflictInjectingRepository(this.inner);

  final ParsedArtifactRepositoryPort inner;
  bool inject = false;

  @override
  Future<ParsedArtifactMetadata?> findCurrentByFileId(String fileId) =>
      inner.findCurrentByFileId(fileId);

  @override
  Future<int> readRevisionHead(String fileId) => inner.readRevisionHead(fileId);

  @override
  Future<ParsedArtifactPublishResult> publishCurrent({
    required String fileId,
    required ParsedArtifactMetadata candidate,
    required int expectedRevision,
  }) {
    if (inject) {
      return Future.value(
        ParsedArtifactPublishResult.revisionConflict(expectedRevision),
      );
    }
    return inner.publishCurrent(
      fileId: fileId,
      candidate: candidate,
      expectedRevision: expectedRevision,
    );
  }

  @override
  Future<ParsedArtifactRemoveResult> removeCurrent({
    required String fileId,
    required int expectedRevision,
  }) {
    return inner.removeCurrent(
      fileId: fileId,
      expectedRevision: expectedRevision,
    );
  }
}

final class _ResetOrderProbe implements ContentAssetReclamationResetPort {
  bool called = false;
  String? sourceId;
  Set<String> localIds = <String>{};

  @override
  Future<void> resetBeforeOwnership({
    required String sourceId,
    required Iterable<String> localAssetIds,
  }) async {
    called = true;
    this.sourceId = sourceId;
    localIds.addAll(localAssetIds);
  }
}

final class _PublishAfterResetRepository extends _ConflictInjectingRepository {
  _PublishAfterResetRepository(super.inner, this.probe);

  final _ResetOrderProbe probe;

  @override
  Future<ParsedArtifactPublishResult> publishCurrent({
    required String fileId,
    required ParsedArtifactMetadata candidate,
    required int expectedRevision,
  }) {
    expect(probe.called, isTrue);
    return super.publishCurrent(
      fileId: fileId,
      candidate: candidate,
      expectedRevision: expectedRevision,
    );
  }
}

class _FailingDeleteStorage implements ManagedArtifactStorage {
  _FailingDeleteStorage(this.inner);

  final ManagedArtifactStorage inner;
  bool failAllDeletes = false;

  @override
  String allocateArtifactStorageKey(String artifactId) =>
      inner.allocateArtifactStorageKey(artifactId);

  @override
  Future<ArtifactWriteResult> writeArtifact({
    required String storageKey,
    required List<int> bytes,
  }) {
    return inner.writeArtifact(storageKey: storageKey, bytes: bytes);
  }

  @override
  Future<ArtifactReadResult?> readArtifact({
    required String storageKey,
    String? expectedSha256,
    int? expectedSizeBytes,
  }) {
    return inner.readArtifact(
      storageKey: storageKey,
      expectedSha256: expectedSha256,
      expectedSizeBytes: expectedSizeBytes,
    );
  }

  @override
  Future<void> deleteArtifact(String storageKey) async {
    if (failAllDeletes) {
      throw const ManagedArtifactStorageException(
        ManagedArtifactStorageFailure.ioFailed,
      );
    }
    return inner.deleteArtifact(storageKey);
  }
}

final class _RetrievalIndexSpy implements RetrievalIndexPort {
  _RetrievalIndexSpy(this.delegate);

  final RetrievalIndexPort delegate;
  int removeCalls = 0;
  int removeGenerationCalls = 0;
  Object? removeError;
  Future<void> Function()? beforeGenerationRemoval;

  @override
  Future<void> ensureBuild({
    required RetrievalArtifactSnapshot snapshot,
    required String chunkerVersion,
    required String lexicalProjectionVersion,
    required List<RetrievalChunk> chunks,
  }) {
    return delegate.ensureBuild(
      snapshot: snapshot,
      chunkerVersion: chunkerVersion,
      lexicalProjectionVersion: lexicalProjectionVersion,
      chunks: chunks,
    );
  }

  @override
  Future<RetrievalIndexSearchResult> search({
    required List<RetrievalArtifactSnapshot> snapshots,
    required String matchExpression,
    required int limit,
    required int maxHitBytes,
    required int maxResultBytes,
  }) {
    return delegate.search(
      snapshots: snapshots,
      matchExpression: matchExpression,
      limit: limit,
      maxHitBytes: maxHitBytes,
      maxResultBytes: maxResultBytes,
    );
  }

  @override
  Future<void> removeIndex(String fileId) async {
    removeCalls++;
    final error = removeError;
    if (error != null) throw error;
    await delegate.removeIndex(fileId);
  }

  @override
  Future<void> removeIndexGeneration(RetrievalArtifactSnapshot snapshot) async {
    removeGenerationCalls++;
    final error = removeError;
    if (error != null) throw error;
    await beforeGenerationRemoval?.call();
    await delegate.removeIndexGeneration(snapshot);
  }
}

class _TamperedReadStorage implements ManagedArtifactStorage {
  _TamperedReadStorage(this.inner);

  final ManagedArtifactStorage inner;
  final Map<String, List<int>> tamperedBytes = <String, List<int>>{};

  @override
  String allocateArtifactStorageKey(String artifactId) =>
      inner.allocateArtifactStorageKey(artifactId);

  @override
  Future<ArtifactWriteResult> writeArtifact({
    required String storageKey,
    required List<int> bytes,
  }) {
    return inner.writeArtifact(storageKey: storageKey, bytes: bytes);
  }

  @override
  Future<ArtifactReadResult?> readArtifact({
    required String storageKey,
    String? expectedSha256,
    int? expectedSizeBytes,
  }) async {
    final tampered = tamperedBytes[storageKey];
    if (tampered != null) {
      return ArtifactReadResult(
        bytes: tampered,
        sha256: 'tampered',
        sizeBytes: tampered.length,
      );
    }
    return inner.readArtifact(
      storageKey: storageKey,
      expectedSha256: expectedSha256,
      expectedSizeBytes: expectedSizeBytes,
    );
  }

  @override
  Future<void> deleteArtifact(String storageKey) =>
      inner.deleteArtifact(storageKey);
}

ParsedArtifactMetadata scriptedMetadata({
  String artifactId = 'artifact-1',
  int revision = 1,
  String storageKey = 'artifacts/artifact-1.json',
}) {
  return ParsedArtifactMetadata(
    artifact: ParsedArtifact(
      fileId: 'file-1',
      artifactId: artifactId,
      revision: revision,
      payloadSchemaVersion: 1,
    ),
    sourceSha256: _sha256A,
    cacheKeyVersion: 1,
    cacheFingerprint: 'fingerprint-v1',
    parserRoute: 'pdf_text',
    parserVersion: '1.0.0',
    optionsSchemaVersion: 1,
    storageKey: storageKey,
    payloadSha256: _sha256B,
    sizeBytes: 42,
    publishedAt: 1700000000000,
  );
}

List<int> scriptedPayloadBytes(ParsedArtifactMetadata metadata) {
  final payload = ParsedArtifactPayload(
    schemaVersion: ParsedArtifactPayloadCodec.schemaVersion,
    artifactId: metadata.artifactId,
    fileId: metadata.fileId,
    sourceDocument: SourceDocument(sourceId: metadata.artifactId),
  );
  return utf8.encode(
    jsonEncode(const ParsedArtifactPayloadCodec().encode(payload)),
  );
}

final class _ScriptedLibraryRead extends Fake
    implements LibraryFileRepositoryPort {
  _ScriptedLibraryRead(this.beforeRead);
  final Future<void> Function() beforeRead;

  @override
  Future<LibraryFile?> findById(String fileId) async {
    await beforeRead();
    return seededFile(fileId: fileId);
  }
}

/// Scripts the sequence of current-metadata observations so the bounded
/// replacement-race retry can be driven deterministically.
class _ScriptedCurrentRepository implements ParsedArtifactRepositoryPort {
  _ScriptedCurrentRepository(this.currentSequence, {this.beforeRead});

  final List<ParsedArtifactMetadata?> currentSequence;
  final Future<void> Function()? beforeRead;
  int reads = 0;

  @override
  Future<ParsedArtifactMetadata?> findCurrentByFileId(String fileId) async {
    final pause = beforeRead;
    if (pause != null) await pause();
    final index =
        reads < currentSequence.length ? reads : currentSequence.length - 1;
    reads++;
    return currentSequence[index];
  }

  @override
  Future<int> readRevisionHead(String fileId) async => 0;

  @override
  Future<ParsedArtifactPublishResult> publishCurrent({
    required String fileId,
    required ParsedArtifactMetadata candidate,
    required int expectedRevision,
  }) async {
    return ParsedArtifactPublishResult.published(candidate);
  }

  @override
  Future<ParsedArtifactRemoveResult> removeCurrent({
    required String fileId,
    required int expectedRevision,
  }) async {
    return const ParsedArtifactRemoveResult.removed();
  }
}

/// Scripted sidecar store: only keys present in [availableByKey] resolve;
/// every other read reports a missing sidecar.
class _ScriptedSidecarStorage implements ManagedArtifactStorage {
  _ScriptedSidecarStorage(this.availableByKey, {this.beforeRead});

  final Map<String, List<int>> availableByKey;
  final Future<void> Function()? beforeRead;

  @override
  String allocateArtifactStorageKey(String artifactId) =>
      'artifacts/$artifactId.json';

  @override
  Future<ArtifactWriteResult> writeArtifact({
    required String storageKey,
    required List<int> bytes,
  }) async {
    throw UnsupportedError('not used');
  }

  @override
  Future<ArtifactReadResult?> readArtifact({
    required String storageKey,
    String? expectedSha256,
    int? expectedSizeBytes,
  }) async {
    final pause = beforeRead;
    if (pause != null) await pause();
    final bytes = availableByKey[storageKey];
    if (bytes == null) return null;
    return ArtifactReadResult(
      bytes: bytes,
      sha256: 'scripted',
      sizeBytes: bytes.length,
    );
  }

  @override
  Future<void> deleteArtifact(String storageKey) async {}
}

final class _ImageOcrClient implements OcrDocumentClient {
  _ImageOcrClient(this.document);

  final OcrDocument document;

  @override
  String get modelId => 'synthetic-ocr';

  @override
  Future<OcrDocument> parseFile({
    required AiEngineProfile profile,
    required String filePath,
    required String sourceName,
    Duration timeout = const Duration(minutes: 8),
  }) async =>
      document;
}

/// Generation that runs the real OCR artifact adapter, so ContentAsset bytes
/// are produced by production code rather than a fake.
final class _AdapterGenerationPort implements ParsedArtifactGenerationPort {
  _AdapterGenerationPort(this.adapter);

  final OcrParsedArtifactGenerationAdapter adapter;

  @override
  Future<ParsedArtifactGenerationPlan> resolvePlan({
    required LibraryFile file,
    required ParsedArtifactParseOptions options,
  }) =>
      adapter.resolvePlan(file: file, options: options);

  @override
  Future<SourceDocument> generate({
    required LibraryFile file,
    required String artifactId,
    required ParsedArtifactGenerationPlan plan,
  }) =>
      adapter.generate(file: file, artifactId: artifactId, plan: plan);
}

AiEngineProfile _syntheticOcrProfile() => AiEngineProfile(
      id: 'ocr-synthetic',
      engineType: AiEngineType.ocr,
      name: 'synthetic-ocr',
      apiKey: 'synthetic-key',
      baseUrl: 'https://open.bigmodel.cn/api/paas',
      modelName: 'glm-ocr',
      temperature: 0.1,
      reasoningEffort: '',
      isActive: true,
    );

OcrDocument _imageOcrDocument() {
  return OcrDocument(
    sourceName: 'library-file.png',
    pages: <OcrPage>[
      OcrPage(pageIndex: 1, blocks: <OcrBlock>[
        OcrBlock(
          blockId: 'img_001',
          pageIndex: 1,
          type: 'image',
          text: '[图片]',
          bbox: const <double>[],
          readingOrder: 0,
          imagePayload: OcrImagePayload.fromDataUrl(
            'data:image/png;base64,'
            'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk'
            '+A8AAQUBAScY42YAAAAASUVORK5CYII=',
          ),
        ),
      ]),
    ],
    markdown: '',
    rawResponses: const <Map<String, dynamic>>[],
    usage: const <String, dynamic>{},
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;
  late LibraryFileRepository libraryRepository;
  late ParsedArtifactRepository artifactRepository;
  late ManagedArtifactStorageAdapter storage;
  late _FakeGenerationPort generation;
  late _RetrievalIndexSpy retrievalIndex;
  late ParsedArtifactLifecycleService service;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    await DatabaseHelper.resetRuntimeProfileForTesting();
    tempDir = await Directory.systemTemp.createTemp('a1_lifecycle_');
    libraryRepository = LibraryFileRepository();
    artifactRepository = ParsedArtifactRepository();
    storage = ManagedArtifactStorageAdapter(managedRoot: tempDir);
    generation = _FakeGenerationPort();
    retrievalIndex = _RetrievalIndexSpy(SqliteRetrievalIndexRepository());
    service = ParsedArtifactLifecycleService(
      libraryFileRepository: libraryRepository,
      artifactRepository: artifactRepository,
      artifactStorage: storage,
      generationPort: generation,
      retrievalIndex: retrievalIndex,
    );
  });

  tearDown(() async {
    await DatabaseHelper.resetRuntimeProfileForTesting();
    if (await tempDir.exists()) await tempDir.delete(recursive: true);
  });

  Future<void> seedLibraryFile({String fileId = 'file-1'}) async {
    await libraryRepository.save(
      seededFile(fileId: fileId, storageKey: 'library/$fileId'),
    );
  }

  test('current Artifact root resets grace before CAS publish visibility',
      () async {
    await seedLibraryFile();
    final probe = _ResetOrderProbe();
    generation.documentOverride = (sourceId, file) => SourceDocument(
          sourceId: sourceId,
          parts: <SourcePart>[
            SourceAssetPart(
              sourceRef: SourceRef.document(sourceId: sourceId),
              asset: AssetRef(assetId: 'asset-1', kind: AssetKind.image),
            ),
          ],
        );
    final withReset = ParsedArtifactLifecycleService(
      libraryFileRepository: libraryRepository,
      artifactRepository: _PublishAfterResetRepository(
        artifactRepository,
        probe,
      ),
      artifactStorage: storage,
      generationPort: generation,
      reclamationReset: probe,
    );
    final result = await withReset.ensureParsedArtifact(
      fileId: 'file-1',
      options: _options,
    );
    expect(probe.sourceId, result.snapshot.artifact.artifactId);
    expect(probe.localIds, <String>{'asset-1'});
  });

  Future<ParsedArtifactEnsureResult> ensure({
    String fileId = 'file-1',
    ParsedArtifactParseOptions options = _options,
  }) {
    return service.ensureParsedArtifact(fileId: fileId, options: options);
  }

  Future<ParsedArtifactSnapshot> currentArtifact(String fileId) {
    return service.getCurrentArtifact(fileId);
  }

  List<String> artifactDirEntries() {
    final dir = Directory(p.join(tempDir.path, 'artifacts'));
    if (!dir.existsSync()) return <String>[];
    return dir.listSync().map((entity) => p.basename(entity.path)).toList();
  }

  Future<void> waitUntil(bool Function() condition) async {
    for (var attempt = 0; attempt < 500; attempt++) {
      if (condition()) return;
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    fail('condition not reached within the bounded wait');
  }

  ParsedArtifactLifecycleException expectLifecycleFailure(
    Object error, {
    required ParsedArtifactLifecycleFailure failure,
  }) {
    expect(error, isA<ParsedArtifactLifecycleException>());
    final typed = error as ParsedArtifactLifecycleException;
    expect(typed.failure, failure);
    return typed;
  }

  group('getCurrentArtifact', () {
    test('scoped reads borrow only the already-open App database', () async {
      final database = DatabaseHelper.instance;
      expect(database.alreadyOpenDatabase, isNull);
      await expectLater(
        CurrentArtifactReadAdmission.run(
            () {}, () => currentArtifact('file-1')),
        throwsA(isA<ParsedArtifactLifecycleException>()),
      );
      await expectLater(
        CurrentArtifactReadAdmission.run(
          () {},
          () => artifactRepository.findCurrentByFileId('file-1'),
        ),
        throwsA(isA<ParsedArtifactRepositoryException>()),
      );
      expect(database.alreadyOpenDatabase, isNull);

      await seedLibraryFile();
      final published = await ensure();
      final snapshot = await CurrentArtifactReadAdmission.run(
        () {},
        () => currentArtifact('file-1'),
      );
      expect(snapshot.artifact, published.snapshot.artifact);
      expect(snapshot.sourceDocument.parts,
          published.snapshot.sourceDocument.parts);
    });

    test('missing LibraryFile is fileNotFound', () async {
      try {
        await currentArtifact('file-missing');
        fail('expected fileNotFound');
      } catch (error) {
        expectLifecycleFailure(
          error,
          failure: ParsedArtifactLifecycleFailure.fileNotFound,
        );
      }
    });

    test('missing current artifact is artifactMissing', () async {
      await seedLibraryFile();
      try {
        await currentArtifact('file-1');
        fail('expected artifactMissing');
      } catch (error) {
        expectLifecycleFailure(
          error,
          failure: ParsedArtifactLifecycleFailure.artifactMissing,
        );
      }
    });

    test('valid current returns the exact safe snapshot', () async {
      await seedLibraryFile();
      final published = await ensure();
      expect(published.outcome, ParsedArtifactLifecycleOutcome.published);

      final snapshot = await currentArtifact('file-1');
      expect(snapshot.artifact, published.snapshot.artifact);
      expect(snapshot.artifact.artifactId, isNot('file-1'));
      expect(snapshot.artifact.revision, 1);
      expect(snapshot.sourceDocument.documentRef.sourceId,
          snapshot.artifact.artifactId);
      expect(snapshot.sourceDocument.parts.single.sourceRef.sourceId,
          snapshot.artifact.artifactId);
    });

    test('a new lifecycle instance reopens exact spanned table geometry',
        () async {
      await seedLibraryFile();
      generation.documentOverride = (sourceId, file) => SourceDocument(
            sourceId: sourceId,
            displayLabel: file.displayName,
            parts: <SourcePart>[
              SourceTablePart.normalized(
                sourceRef: SourceRef.document(sourceId: sourceId),
                structure: TableStructure(
                  rows: <TableRow>[
                    TableRow(
                      cells: <TableCell>[
                        TableCell(
                          content: RichContent(
                            nodes: const <ContentNode>[TextNode('A')],
                          ),
                          rowSpan: 2,
                          columnSpan: 2,
                        ),
                        TableCell(
                          content: RichContent(
                            nodes: const <ContentNode>[TextNode('B')],
                          ),
                        ),
                      ],
                    ),
                    TableRow(
                      cells: <TableCell>[
                        TableCell(
                          content: RichContent(
                            nodes: const <ContentNode>[TextNode('C')],
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          );

      final published = await ensure();
      expect(published.outcome, ParsedArtifactLifecycleOutcome.published);
      final reopenedService = ParsedArtifactLifecycleService(
        libraryFileRepository: LibraryFileRepository(),
        artifactRepository: ParsedArtifactRepository(),
        artifactStorage: ManagedArtifactStorageAdapter(managedRoot: tempDir),
        generationPort: _FakeGenerationPort(),
      );
      final reopened = await reopenedService.getCurrentArtifact('file-1');
      final table = reopened.sourceDocument.parts.single as SourceTablePart;
      final cell = table.structure!.rows.first.cells.first;

      expect(cell.rowSpan, 2);
      expect(cell.columnSpan, 2);
      expect(cell.content.nodes.single, const TextNode('A'));
    });

    test('stably missing sidecar is artifactCorrupt', () async {
      await seedLibraryFile();
      await ensure();
      final entry = artifactDirEntries().single;
      await File(p.join(tempDir.path, 'artifacts', entry)).delete();

      try {
        await currentArtifact('file-1');
        fail('expected artifactCorrupt');
      } catch (error) {
        final failure = expectLifecycleFailure(
          error,
          failure: ParsedArtifactLifecycleFailure.artifactCorrupt,
        );
        expect(failure.observedRevision, 1);
      }
      expect(await artifactRepository.readRevisionHead('file-1'), 1);
      expect(
        (await artifactRepository.findCurrentByFileId('file-1'))!.revision,
        1,
      );
    });

    test('ensure hard-fails on stably missing sidecar without generation',
        () async {
      await seedLibraryFile();
      await ensure();
      final generateBefore = generation.generateCalls;
      final entry = artifactDirEntries().single;
      await File(p.join(tempDir.path, 'artifacts', entry)).delete();

      try {
        await ensure();
        fail('expected artifactCorrupt');
      } catch (error) {
        expectLifecycleFailure(
          error,
          failure: ParsedArtifactLifecycleFailure.artifactCorrupt,
        );
      }
      expect(generation.generateCalls, generateBefore);
      expect(await artifactRepository.readRevisionHead('file-1'), 1);
      expect(
        (await artifactRepository.findCurrentByFileId('file-1'))!.revision,
        1,
      );
    });

    test('replacement recovers the new current after the old sidecar vanished',
        () async {
      await seedLibraryFile();
      final first = await ensure();
      final oldKey = 'artifacts/${first.snapshot.artifact.artifactId}.json';
      await File(p.join(tempDir.path, oldKey)).delete();

      final reparsed = await service.reparseArtifact(
        fileId: 'file-1',
        options: _options,
        expectedRevision: 1,
      );

      expect(reparsed.outcome, ParsedArtifactLifecycleOutcome.published);
      expect(reparsed.snapshot.artifact.revision, 2);
      final current = await currentArtifact('file-1');
      expect(current.artifact.revision, 2);
      expect(await artifactRepository.readRevisionHead('file-1'), 2);
    });

    test('digest mismatch is artifactCorrupt', () async {
      await seedLibraryFile();
      await ensure();
      final entry = artifactDirEntries().single;
      final path = p.join(tempDir.path, 'artifacts', entry);
      final bytes = await File(path).readAsBytes();
      bytes[0] ^= 0xff;
      await File(path).writeAsBytes(bytes);

      try {
        await currentArtifact('file-1');
        fail('expected artifactCorrupt');
      } catch (error) {
        final failure = expectLifecycleFailure(
          error,
          failure: ParsedArtifactLifecycleFailure.artifactCorrupt,
        );
        expect(failure.observedRevision, 1);
      }
    });

    test('size mismatch is artifactCorrupt', () async {
      await seedLibraryFile();
      await ensure();
      final entry = artifactDirEntries().single;
      await File(p.join(tempDir.path, 'artifacts', entry))
          .writeAsBytes(<int>[1, 2]);

      try {
        await currentArtifact('file-1');
        fail('expected artifactCorrupt');
      } catch (error) {
        expectLifecycleFailure(
          error,
          failure: ParsedArtifactLifecycleFailure.artifactCorrupt,
        );
      }
    });

    test('malformed JSON payload is artifactCorrupt', () async {
      await seedLibraryFile();
      final published = await ensure();
      final tamperedStorage = _TamperedReadStorage(storage);
      tamperedStorage.tamperedBytes[
              'artifacts/${published.snapshot.artifact.artifactId}.json'] =
          utf8.encode('{not json');
      final tamperedService = ParsedArtifactLifecycleService(
        libraryFileRepository: libraryRepository,
        artifactRepository: artifactRepository,
        artifactStorage: tamperedStorage,
        generationPort: generation,
      );

      try {
        await tamperedService.getCurrentArtifact('file-1');
        fail('expected artifactCorrupt');
      } catch (error) {
        expectLifecycleFailure(
          error,
          failure: ParsedArtifactLifecycleFailure.artifactCorrupt,
        );
      }
    });

    test('identity mismatch is artifactCorrupt', () async {
      await seedLibraryFile();
      final published = await ensure();
      final other = ParsedArtifactPayload(
        schemaVersion: ParsedArtifactPayloadCodec.schemaVersion,
        artifactId: 'other-artifact-0001',
        fileId: 'file-1',
        sourceDocument: SourceDocument(
          sourceId: 'other-artifact-0001',
          displayLabel: 'other',
        ),
      );
      final tamperedStorage = _TamperedReadStorage(storage);
      tamperedStorage.tamperedBytes[
              'artifacts/${published.snapshot.artifact.artifactId}.json'] =
          utf8.encode(
        jsonEncode(
          const ParsedArtifactPayloadCodec().encode(other),
        ),
      );
      final tamperedService = ParsedArtifactLifecycleService(
        libraryFileRepository: libraryRepository,
        artifactRepository: artifactRepository,
        artifactStorage: tamperedStorage,
        generationPort: generation,
      );

      try {
        await tamperedService.getCurrentArtifact('file-1');
        fail('expected artifactCorrupt');
      } catch (error) {
        expectLifecycleFailure(
          error,
          failure: ParsedArtifactLifecycleFailure.artifactCorrupt,
        );
      }
    });

    test('unsupported payload version is payloadUnsupported', () async {
      await seedLibraryFile();
      final published = await ensure();
      final tamperedStorage = _TamperedReadStorage(storage);
      tamperedStorage.tamperedBytes[
              'artifacts/${published.snapshot.artifact.artifactId}.json'] =
          utf8.encode(
        jsonEncode(<String, Object?>{
          'schemaVersion': 2,
          'artifactId': 'x',
          'fileId': 'y',
          'sourceDocument': <String, Object?>{},
        }),
      );
      final tamperedService = ParsedArtifactLifecycleService(
        libraryFileRepository: libraryRepository,
        artifactRepository: artifactRepository,
        artifactStorage: tamperedStorage,
        generationPort: generation,
      );

      try {
        await tamperedService.getCurrentArtifact('file-1');
        fail('expected payloadUnsupported');
      } catch (error) {
        final failure = expectLifecycleFailure(
          error,
          failure: ParsedArtifactLifecycleFailure.payloadUnsupported,
        );
        expect(failure.observedRevision, 1);
      }
    });

    test('safe failures never leak raw path or payload text', () async {
      await seedLibraryFile();
      await ensure();
      final entry = artifactDirEntries().single;
      final path = p.join(tempDir.path, 'artifacts', entry);
      final bytes = await File(path).readAsBytes();
      bytes[0] ^= 0xff;
      await File(path).writeAsBytes(bytes);

      try {
        await currentArtifact('file-1');
        fail('expected artifactCorrupt');
      } catch (error) {
        final typed = expectLifecycleFailure(
          error,
          failure: ParsedArtifactLifecycleFailure.artifactCorrupt,
        );
        expect(typed.toString(), isNot(contains(tempDir.path)));
        expect(typed.toString(), isNot(contains('artifacts')));
        expect(typed.toString(), isNot(contains('file-1')));
        expect(typed.toString(), isNot(contains('parsed')));
        expect(typed.toString(), isNot(contains('UNIQUE')));
      }
    });
  });

  group('cache fingerprint v1', () {
    test('identical semantic inputs produce the same fingerprint', () {
      final first = computeParsedArtifactCacheKeyV1(
        sourceSha256: _sha256A,
        payloadSchemaVersion: 1,
        parserRoute: 'pdf_text',
        parserVersion: '1.0.0',
        optionsSchemaVersion: 1,
      );
      final second = computeParsedArtifactCacheKeyV1(
        sourceSha256: _sha256A,
        payloadSchemaVersion: 1,
        parserRoute: 'pdf_text',
        parserVersion: '1.0.0',
        optionsSchemaVersion: 1,
      );
      expect(first, second);
      expect(first.version, 1);
      expect(first.fingerprint, hasLength(64));
    });

    test('every semantic input changes the fingerprint', () {
      final base = computeParsedArtifactCacheKeyV1(
        sourceSha256: _sha256A,
        payloadSchemaVersion: 1,
        parserRoute: 'pdf_text',
        parserVersion: '1.0.0',
        optionsSchemaVersion: 1,
      );
      final variants = <ParsedArtifactCacheKey>[
        computeParsedArtifactCacheKeyV1(
          sourceSha256: _sha256B,
          payloadSchemaVersion: 1,
          parserRoute: 'pdf_text',
          parserVersion: '1.0.0',
          optionsSchemaVersion: 1,
        ),
        computeParsedArtifactCacheKeyV1(
          sourceSha256: _sha256A,
          payloadSchemaVersion: 2,
          parserRoute: 'pdf_text',
          parserVersion: '1.0.0',
          optionsSchemaVersion: 1,
        ),
        computeParsedArtifactCacheKeyV1(
          sourceSha256: _sha256A,
          payloadSchemaVersion: 1,
          parserRoute: 'txt',
          parserVersion: '1.0.0',
          optionsSchemaVersion: 1,
        ),
        computeParsedArtifactCacheKeyV1(
          sourceSha256: _sha256A,
          payloadSchemaVersion: 1,
          parserRoute: 'pdf_text',
          parserVersion: '2.0.0',
          optionsSchemaVersion: 1,
        ),
        computeParsedArtifactCacheKeyV1(
          sourceSha256: _sha256A,
          payloadSchemaVersion: 1,
          parserRoute: 'pdf_text',
          parserVersion: '1.0.0',
          optionsSchemaVersion: 2,
        ),
      ];
      for (final variant in variants) {
        expect(variant.fingerprint, isNot(base.fingerprint));
      }
    });

    test('non-semantic file facts never change the fingerprint', () async {
      await seedLibraryFile();
      await ensure();
      final firstMetadata =
          (await artifactRepository.findCurrentByFileId('file-1'))!;

      await libraryRepository.save(
        seededFile(
          fileId: 'file-2',
          displayName: 'renamed.pdf',
          storageKey: 'library/file-2',
        ),
      );
      final second = await service.ensureParsedArtifact(
        fileId: 'file-2',
        options: _options,
      );
      expect(second.outcome, ParsedArtifactLifecycleOutcome.published);
      final secondMetadata =
          (await artifactRepository.findCurrentByFileId('file-2'))!;

      expect(secondMetadata.cacheFingerprint, firstMetadata.cacheFingerprint);
      expect(secondMetadata.cacheKeyVersion, 1);
      expect(secondMetadata.sourceSha256, _sha256A);
    });
  });

  group('ensureParsedArtifact', () {
    test('first ensure publishes revision 1 with a bound generation', () async {
      await seedLibraryFile();
      final result = await ensure();

      expect(result.outcome, ParsedArtifactLifecycleOutcome.published);
      expect(result.snapshot.artifact.revision, 1);
      expect(result.snapshot.artifact.artifactId, isNot('file-1'));
      expect(result.snapshot.sourceDocument.documentRef.sourceId,
          result.snapshot.artifact.artifactId);
      final metadata =
          (await artifactRepository.findCurrentByFileId('file-1'))!;
      expect(metadata.revision, 1);
      expect(metadata.sizeBytes, greaterThan(0));
      expect(
        await storage.readArtifact(
          storageKey: metadata.storageKey,
          expectedSha256: metadata.payloadSha256,
          expectedSizeBytes: metadata.sizeBytes,
        ),
        isNotNull,
      );
    });

    test('semantic cache match returns cacheHit with zero generation writes',
        () async {
      await seedLibraryFile();
      final first = await ensure();
      expect(first.outcome, ParsedArtifactLifecycleOutcome.published);

      final second = await ensure();

      expect(second.outcome, ParsedArtifactLifecycleOutcome.cacheHit);
      expect(second.snapshot.artifact, first.snapshot.artifact);
      expect(generation.generateCalls, 1);
      expect(artifactDirEntries(), hasLength(1));
      expect(await artifactRepository.readRevisionHead('file-1'), 1);
    });

    test('changed source sha256 is a cache miss and publishes revision 2',
        () async {
      await seedLibraryFile();
      final first = await ensure();
      expect(first.snapshot.artifact.revision, 1);
      final db = await DatabaseHelper.instance.database;
      await db.update(
        'library_files',
        <String, Object?>{'sha256': _sha256B},
        where: 'file_id = ?',
        whereArgs: <Object?>['file-1'],
      );

      final second = await ensure();

      expect(second.outcome, ParsedArtifactLifecycleOutcome.published);
      expect(second.snapshot.artifact.revision, 2);
      expect(second.snapshot.artifact.artifactId,
          isNot(first.snapshot.artifact.artifactId));
      final current = await currentArtifact('file-1');
      expect(current.artifact.revision, 2);
    });

    test('explicit route mismatch with the plan is an internal error',
        () async {
      await seedLibraryFile();
      generation.planOverride = (selection) => ParsedArtifactGenerationPlan(
            parserRoute: 'ocr_pdf',
            parserVersion: '1.0.0',
            optionsSchemaVersion: 1,
          );
      try {
        await ensure(
          options: const ParsedArtifactParseOptions(
            routeSelection: ParsedArtifactRouteSelection.pdfText,
          ),
        );
        fail('expected internalError');
      } catch (error) {
        expectLifecycleFailure(
          error,
          failure: ParsedArtifactLifecycleFailure.internalError,
        );
      }
    });

    test('auto never resolves to an OCR route', () async {
      await seedLibraryFile();
      generation.planOverride = (selection) => ParsedArtifactGenerationPlan(
            parserRoute: 'ocr_pdf',
            parserVersion: '1.0.0',
            optionsSchemaVersion: 1,
          );
      try {
        await ensure();
        fail('expected internalError');
      } catch (error) {
        expectLifecycleFailure(
          error,
          failure: ParsedArtifactLifecycleFailure.internalError,
        );
      }
    });
  });

  group('reparseArtifact', () {
    test('identical fingerprint still creates a new generation', () async {
      await seedLibraryFile();
      final first = await ensure();
      final firstMetadata =
          (await artifactRepository.findCurrentByFileId('file-1'))!;

      final reparsed = await service.reparseArtifact(
        fileId: 'file-1',
        options: _options,
        expectedRevision: 1,
      );

      expect(reparsed.outcome, ParsedArtifactLifecycleOutcome.published);
      expect(reparsed.snapshot.artifact.revision, 2);
      expect(reparsed.snapshot.artifact.artifactId,
          isNot(first.snapshot.artifact.artifactId));
      final secondMetadata =
          (await artifactRepository.findCurrentByFileId('file-1'))!;
      expect(secondMetadata.cacheFingerprint, firstMetadata.cacheFingerprint);
    });

    test('stale expectedRevision conflicts before any generation call',
        () async {
      await seedLibraryFile();
      await ensure();
      final resolveAfterEnsure = generation.resolveCalls;
      final generateAfterEnsure = generation.generateCalls;

      try {
        await service.reparseArtifact(
          fileId: 'file-1',
          options: _options,
          expectedRevision: 5,
        );
        fail('expected publishConflict');
      } catch (error) {
        expectLifecycleFailure(
          error,
          failure: ParsedArtifactLifecycleFailure.publishConflict,
        );
      }
      expect(generation.resolveCalls, resolveAfterEnsure);
      expect(generation.generateCalls, generateAfterEnsure);
      expect(await artifactRepository.readRevisionHead('file-1'), 1);
    });

    test('parse failure preserves the old current and head', () async {
      await seedLibraryFile();
      await ensure();
      generation.generateError = const ParsedArtifactGenerationException(
        ParsedArtifactGenerationFailure.parseFailed,
      );

      try {
        await service.reparseArtifact(
          fileId: 'file-1',
          options: _options,
          expectedRevision: 1,
        );
        fail('expected parseFailed');
      } catch (error) {
        expectLifecycleFailure(
          error,
          failure: ParsedArtifactLifecycleFailure.parseFailed,
        );
      }
      final current = await currentArtifact('file-1');
      expect(current.artifact.revision, 1);
      expect(await artifactRepository.readRevisionHead('file-1'), 1);
      expect(artifactDirEntries(), hasLength(1));
    });

    test('reparse replaces a corrupt old payload using its observed revision',
        () async {
      await seedLibraryFile();
      final first = await ensure();
      await service.reparseArtifact(
        fileId: 'file-1',
        options: _options,
        expectedRevision: first.snapshot.artifact.revision,
      );
      final entry = artifactDirEntries().single;
      await File(p.join(tempDir.path, 'artifacts', entry)).delete();

      final int observedRevision;
      try {
        await currentArtifact('file-1');
        fail('expected artifactCorrupt');
      } on ParsedArtifactLifecycleException catch (error) {
        expect(error.failure, ParsedArtifactLifecycleFailure.artifactCorrupt);
        expect(error.observedRevision, 2);
        observedRevision = error.observedRevision!;
      }
      final reparsed = await service.reparseArtifact(
        fileId: 'file-1',
        options: _options,
        expectedRevision: observedRevision,
      );

      expect(reparsed.outcome, ParsedArtifactLifecycleOutcome.published);
      expect(reparsed.snapshot.artifact.revision, 3);
      final current = await currentArtifact('file-1');
      expect(current.artifact, reparsed.snapshot.artifact);
    });
  });

  group('publish CAS and cleanup', () {
    test('reparse invalidates the old RAG build after publication', () async {
      await seedLibraryFile();
      final first = await ensure();
      final metadata =
          (await artifactRepository.findCurrentByFileId('file-1'))!;
      final firstIdentity = RetrievalArtifactSnapshot(
        fileId: first.snapshot.artifact.fileId,
        artifactId: first.snapshot.artifact.artifactId,
        revision: first.snapshot.artifact.revision,
        payloadDigest: metadata.payloadSha256,
      );
      await retrievalIndex.ensureBuild(
        snapshot: firstIdentity,
        chunkerVersion: 'rag1.chunk.v1',
        lexicalProjectionVersion: 'rag1.lexical.v1',
        chunks: <RetrievalChunk>[_retrievalChunk(first.snapshot)],
      );

      final db = await DatabaseHelper.instance.database;
      expect(await db.query('retrieval_index_builds'), hasLength(1));

      final reparsed = await service.reparseArtifact(
        fileId: 'file-1',
        options: _options,
        expectedRevision: 1,
      );

      expect(reparsed.snapshot.artifact.revision, 2);
      expect(retrievalIndex.removeGenerationCalls, 1);
      expect(await db.query('retrieval_index_builds'), isEmpty);
      expect(await db.query('retrieval_chunks'), isEmpty);
    });

    test('replacement cleanup preserves a concurrently built new generation',
        () async {
      await seedLibraryFile();
      final first = await ensure();
      final metadata =
          (await artifactRepository.findCurrentByFileId('file-1'))!;
      final firstIdentity = RetrievalArtifactSnapshot(
        fileId: first.snapshot.artifact.fileId,
        artifactId: first.snapshot.artifact.artifactId,
        revision: first.snapshot.artifact.revision,
        payloadDigest: metadata.payloadSha256,
      );
      await retrievalIndex.ensureBuild(
        snapshot: firstIdentity,
        chunkerVersion: 'rag1.chunk.v1',
        lexicalProjectionVersion: 'rag1.lexical.v1',
        chunks: <RetrievalChunk>[_retrievalChunk(first.snapshot)],
      );
      retrievalIndex.beforeGenerationRemoval = () async {
        final current =
            (await artifactRepository.findCurrentByFileId('file-1'))!;
        final currentIdentity = RetrievalArtifactSnapshot(
          fileId: current.artifact.fileId,
          artifactId: current.artifact.artifactId,
          revision: current.artifact.revision,
          payloadDigest: current.payloadSha256,
        );
        await retrievalIndex.ensureBuild(
          snapshot: currentIdentity,
          chunkerVersion: 'rag1.chunk.v1',
          lexicalProjectionVersion: 'rag1.lexical.v1',
          chunks: <RetrievalChunk>[
            _retrievalChunkForIdentity(currentIdentity),
          ],
        );
      };

      final reparsed = await service.reparseArtifact(
        fileId: 'file-1',
        options: _options,
        expectedRevision: 1,
      );

      final db = await DatabaseHelper.instance.database;
      expect(reparsed.snapshot.artifact.revision, 2);
      expect(retrievalIndex.removeGenerationCalls, 1);
      final builds = await db.query('retrieval_index_builds');
      expect(builds, hasLength(1));
      expect(
          builds.single['artifact_id'], reparsed.snapshot.artifact.artifactId);
      expect(builds.single['revision'], 2);
      expect(await db.query('retrieval_chunks'), hasLength(1));
    });

    test('remove invalidates the current RAG build after removal', () async {
      await seedLibraryFile();
      final first = await ensure();
      final metadata =
          (await artifactRepository.findCurrentByFileId('file-1'))!;
      final firstIdentity = RetrievalArtifactSnapshot(
        fileId: first.snapshot.artifact.fileId,
        artifactId: first.snapshot.artifact.artifactId,
        revision: first.snapshot.artifact.revision,
        payloadDigest: metadata.payloadSha256,
      );
      await retrievalIndex.ensureBuild(
        snapshot: firstIdentity,
        chunkerVersion: 'rag1.chunk.v1',
        lexicalProjectionVersion: 'rag1.lexical.v1',
        chunks: <RetrievalChunk>[_retrievalChunk(first.snapshot)],
      );

      await service.removeCurrentArtifact(
        fileId: 'file-1',
        expectedRevision: 1,
      );

      final db = await DatabaseHelper.instance.database;
      expect(retrievalIndex.removeCalls, 1);
      expect(await db.query('parsed_artifacts'), isEmpty);
      expect(await db.query('retrieval_index_builds'), isEmpty);
      expect(await db.query('retrieval_chunks'), isEmpty);
    });

    test('RAG cleanup failure preserves committed replacement and is retryable',
        () async {
      await seedLibraryFile();
      final first = await ensure();
      final metadata =
          (await artifactRepository.findCurrentByFileId('file-1'))!;
      final firstIdentity = RetrievalArtifactSnapshot(
        fileId: first.snapshot.artifact.fileId,
        artifactId: first.snapshot.artifact.artifactId,
        revision: first.snapshot.artifact.revision,
        payloadDigest: metadata.payloadSha256,
      );
      await retrievalIndex.ensureBuild(
        snapshot: firstIdentity,
        chunkerVersion: 'rag1.chunk.v1',
        lexicalProjectionVersion: 'rag1.lexical.v1',
        chunks: <RetrievalChunk>[_retrievalChunk(first.snapshot)],
      );
      retrievalIndex.removeError = StateError('synthetic RAG cleanup failure');
      final observed = <LogRecord>[];
      LogWriter.setRecordHandler(observed.add);

      late ParsedArtifactEnsureResult reparsed;
      try {
        reparsed = await service.reparseArtifact(
          fileId: 'file-1',
          options: _options,
          expectedRevision: 1,
        );
      } finally {
        LogWriter.setRecordHandler(null);
      }

      final db = await DatabaseHelper.instance.database;
      expect(reparsed.snapshot.artifact.revision, 2);
      expect(
        observed.any(
          (record) =>
              record.module == 'ParsedArtifact' &&
              record.data['derived'] == 'rag_index' &&
              record.data['artifactId'] == firstIdentity.artifactId &&
              record.data['revision'] == firstIdentity.revision &&
              record.data['status'] == 'orphaned' &&
              record.data['retryable'] == true,
        ),
        isTrue,
      );
      expect(await db.query('parsed_artifacts'), hasLength(1));
      expect((await db.query('parsed_artifacts')).single['revision'], 2);
      expect(await db.query('retrieval_index_builds'), hasLength(1));
      expect(retrievalIndex.removeGenerationCalls, 1);

      retrievalIndex.removeError = null;
      await retrievalIndex.removeIndexGeneration(firstIdentity);
      expect(retrievalIndex.removeGenerationCalls, 2);
      expect(await db.query('retrieval_index_builds'), isEmpty);
      expect(await db.query('retrieval_chunks'), isEmpty);
    });

    test('CAS loser cleans the candidate and leaves the old current intact',
        () async {
      await seedLibraryFile();
      final injectingRepository =
          _ConflictInjectingRepository(artifactRepository);
      final casService = ParsedArtifactLifecycleService(
        libraryFileRepository: libraryRepository,
        artifactRepository: injectingRepository,
        artifactStorage: storage,
        generationPort: generation,
      );
      await casService.ensureParsedArtifact(
          fileId: 'file-1', options: _options);
      expect(artifactDirEntries(), hasLength(1));

      injectingRepository.inject = true;
      try {
        await casService.reparseArtifact(
          fileId: 'file-1',
          options: _options,
          expectedRevision: 1,
        );
        fail('expected publishConflict');
      } catch (error) {
        expectLifecycleFailure(
          error,
          failure: ParsedArtifactLifecycleFailure.publishConflict,
        );
      }
      expect(artifactDirEntries(), hasLength(1));
      final current = await casService.getCurrentArtifact('file-1');
      expect(current.artifact.revision, 1);
      expect(await artifactRepository.readRevisionHead('file-1'), 1);
    });

    test('old-sidecar cleanup failure never rolls back publication', () async {
      await seedLibraryFile();
      final failingStorage = _FailingDeleteStorage(storage);
      final cleanupService = ParsedArtifactLifecycleService(
        libraryFileRepository: libraryRepository,
        artifactRepository: artifactRepository,
        artifactStorage: failingStorage,
        generationPort: generation,
      );
      final first = await cleanupService.ensureParsedArtifact(
        fileId: 'file-1',
        options: _options,
      );
      expect(first.outcome, ParsedArtifactLifecycleOutcome.published);
      final oldKey = 'artifacts/${first.snapshot.artifact.artifactId}.json';

      failingStorage.failAllDeletes = true;
      final reparsed = await cleanupService.reparseArtifact(
        fileId: 'file-1',
        options: _options,
        expectedRevision: 1,
      );

      expect(reparsed.outcome, ParsedArtifactLifecycleOutcome.published);
      expect(reparsed.snapshot.artifact.revision, 2);
      final current = await cleanupService.getCurrentArtifact('file-1');
      expect(current.artifact.revision, 2);
      expect(File(p.join(tempDir.path, oldKey)).existsSync(), isTrue);
    });

    test('candidate cleanup failure does not replace the primary failure',
        () async {
      await seedLibraryFile();
      final injectingRepository =
          _ConflictInjectingRepository(artifactRepository);
      final failingStorage = _FailingDeleteStorage(storage);
      final casService = ParsedArtifactLifecycleService(
        libraryFileRepository: libraryRepository,
        artifactRepository: injectingRepository,
        artifactStorage: failingStorage,
        generationPort: generation,
      );
      await casService.ensureParsedArtifact(
          fileId: 'file-1', options: _options);

      injectingRepository.inject = true;
      failingStorage.failAllDeletes = true;
      try {
        await casService.reparseArtifact(
          fileId: 'file-1',
          options: _options,
          expectedRevision: 1,
        );
        fail('expected publishConflict');
      } catch (error) {
        expectLifecycleFailure(
          error,
          failure: ParsedArtifactLifecycleFailure.publishConflict,
        );
      }
      final current = await casService.getCurrentArtifact('file-1');
      expect(current.artifact.revision, 1);
      expect(artifactDirEntries(), hasLength(2));
    });

    test('remove-sidecar cleanup failure still returns removed', () async {
      await seedLibraryFile();
      final failingStorage = _FailingDeleteStorage(storage);
      final cleanupService = ParsedArtifactLifecycleService(
        libraryFileRepository: libraryRepository,
        artifactRepository: artifactRepository,
        artifactStorage: failingStorage,
        generationPort: generation,
      );
      final first = await cleanupService.ensureParsedArtifact(
        fileId: 'file-1',
        options: _options,
      );
      final oldKey = 'artifacts/${first.snapshot.artifact.artifactId}.json';

      failingStorage.failAllDeletes = true;
      await cleanupService.removeCurrentArtifact(
        fileId: 'file-1',
        expectedRevision: 1,
      );

      expect(await artifactRepository.findCurrentByFileId('file-1'), isNull);
      expect(await artifactRepository.readRevisionHead('file-1'), 1);
      expect(File(p.join(tempDir.path, oldKey)).existsSync(), isTrue);
    });
  });

  group('removeCurrentArtifact', () {
    test('removes current, retains the head, and continues revision', () async {
      await seedLibraryFile();
      await ensure();

      await service.removeCurrentArtifact(
        fileId: 'file-1',
        expectedRevision: 1,
      );

      expect(await artifactRepository.findCurrentByFileId('file-1'), isNull);
      expect(await artifactRepository.readRevisionHead('file-1'), 1);
      expect(artifactDirEntries(), isEmpty);

      final next = await ensure();
      expect(next.outcome, ParsedArtifactLifecycleOutcome.published);
      expect(next.snapshot.artifact.revision, 2);
    });

    test('repeated remove is artifactMissing', () async {
      await seedLibraryFile();
      await ensure();
      await service.removeCurrentArtifact(
        fileId: 'file-1',
        expectedRevision: 1,
      );

      try {
        await service.removeCurrentArtifact(
          fileId: 'file-1',
          expectedRevision: 1,
        );
        fail('expected artifactMissing');
      } catch (error) {
        expectLifecycleFailure(
          error,
          failure: ParsedArtifactLifecycleFailure.artifactMissing,
        );
      }
      expect(await artifactRepository.readRevisionHead('file-1'), 1);
    });

    test('stale expectedRevision is publishConflict', () async {
      await seedLibraryFile();
      await ensure();

      try {
        await service.removeCurrentArtifact(
          fileId: 'file-1',
          expectedRevision: 2,
        );
        fail('expected publishConflict');
      } catch (error) {
        expectLifecycleFailure(
          error,
          failure: ParsedArtifactLifecycleFailure.publishConflict,
        );
      }
      expect((await currentArtifact('file-1')).artifact.revision, 1);
    });

    test('remove on a missing LibraryFile is fileNotFound', () async {
      try {
        await service.removeCurrentArtifact(
          fileId: 'file-missing',
          expectedRevision: 0,
        );
        fail('expected fileNotFound');
      } catch (error) {
        expectLifecycleFailure(
          error,
          failure: ParsedArtifactLifecycleFailure.fileNotFound,
        );
      }
    });
  });

  group('concurrency', () {
    test('two concurrent ensures produce one published and one cacheHit',
        () async {
      await seedLibraryFile();

      final results = await Future.wait(<Future<ParsedArtifactEnsureResult>>[
        ensure(),
        ensure(),
      ]);

      final outcomes = results.map((result) => result.outcome).toList();
      expect(
        outcomes.where(
          (outcome) => outcome == ParsedArtifactLifecycleOutcome.published,
        ),
        hasLength(1),
      );
      expect(
        outcomes.where(
          (outcome) => outcome == ParsedArtifactLifecycleOutcome.cacheHit,
        ),
        hasLength(1),
      );
      expect(generation.generateCalls, 1);
      expect(results[0].snapshot.artifact, results[1].snapshot.artifact);
      expect(await artifactRepository.readRevisionHead('file-1'), 1);
    });

    test('two concurrent reparses produce one published and one conflict',
        () async {
      await seedLibraryFile();
      await ensure();
      final resolveBeforeReparse = generation.resolveCalls;
      final generateBeforeReparse = generation.generateCalls;

      final results = await Future.wait(<Future<Object>>[
        service
            .reparseArtifact(
              fileId: 'file-1',
              options: _options,
              expectedRevision: 1,
            )
            .then<Object>((result) => result),
        service
            .reparseArtifact(
              fileId: 'file-1',
              options: _options,
              expectedRevision: 1,
            )
            .then<Object>((result) => result, onError: (Object error) => error),
      ]);

      final successes =
          results.whereType<ParsedArtifactEnsureResult>().toList();
      final failures =
          results.whereType<ParsedArtifactLifecycleException>().toList();
      expect(successes, hasLength(1));
      expect(failures, hasLength(1));
      expect(
        failures.single.failure,
        ParsedArtifactLifecycleFailure.publishConflict,
      );
      expect(generation.resolveCalls, resolveBeforeReparse + 1);
      expect(generation.generateCalls, generateBeforeReparse + 1);
      expect(await artifactRepository.readRevisionHead('file-1'), 2);
    });

    test('different fileIds do not share one global lock', () async {
      await seedLibraryFile(fileId: 'file-1');
      await seedLibraryFile(fileId: 'file-2');

      final results = await Future.wait(<Future<ParsedArtifactEnsureResult>>[
        ensure(fileId: 'file-1'),
        ensure(fileId: 'file-2'),
      ]);

      expect(
        results.every(
          (result) =>
              result.outcome == ParsedArtifactLifecycleOutcome.published,
        ),
        isTrue,
      );
      expect(generation.generateCalls, 2);
      expect(await artifactRepository.readRevisionHead('file-1'), 1);
      expect(await artifactRepository.readRevisionHead('file-2'), 1);
    });
  });

  group('visibility during generation', () {
    test('an in-flight reparse keeps the old artifact readable', () async {
      await seedLibraryFile();
      await ensure();

      generation.pause = Completer<void>();
      final reparseFuture = service.reparseArtifact(
        fileId: 'file-1',
        options: _options,
        expectedRevision: 1,
      );
      await waitUntil(() => generation.generateCalls == 1);

      final during = await currentArtifact('file-1');
      expect(during.artifact.revision, 1);

      generation.pause!.complete();
      final result = await reparseFuture;
      expect(result.outcome, ParsedArtifactLifecycleOutcome.published);
      expect(result.snapshot.artifact.revision, 2);

      final after = await currentArtifact('file-1');
      expect(after.artifact.revision, 2);
    });

    test('a failed paused reparse leaves the old artifact readable', () async {
      await seedLibraryFile();
      await ensure();

      generation.pause = Completer<void>();
      generation.generateError = const ParsedArtifactGenerationException(
        ParsedArtifactGenerationFailure.parseFailed,
      );
      final reparseFuture = service.reparseArtifact(
        fileId: 'file-1',
        options: _options,
        expectedRevision: 1,
      );
      await waitUntil(() => generation.generateCalls == 1);

      generation.pause!.complete();
      try {
        await reparseFuture;
        fail('expected parseFailed');
      } catch (error) {
        expectLifecycleFailure(
          error,
          failure: ParsedArtifactLifecycleFailure.parseFailed,
        );
      }
      final current = await currentArtifact('file-1');
      expect(current.artifact.revision, 1);
    });
  });

  group('replacement race boundaries', () {
    ParsedArtifactLifecycleService scriptedService(
      ParsedArtifactRepositoryPort repository,
      ManagedArtifactStorage storage,
    ) {
      return ParsedArtifactLifecycleService(
        libraryFileRepository: libraryRepository,
        artifactRepository: repository,
        artifactStorage: storage,
        generationPort: generation,
      );
    }

    for (final entry in {
      'library': ['library'],
      'metadata': ['library', 'metadata'],
      'sidecar miss': ['library', 'metadata', 'sidecar miss'],
    }.entries) {
      test('withdrawal drains ${entry.key} and starts no later F1 read',
          () async {
        final calls = <String>[];
        final entered = Completer<void>();
        final resume = Completer<void>();
        Future<void> observe(String operation) async {
          calls.add(operation);
          if (operation == entry.key && !entered.isCompleted) {
            entered.complete();
            await resume.future;
          }
        }

        final service = ParsedArtifactLifecycleService(
          libraryFileRepository: _ScriptedLibraryRead(() => observe('library')),
          artifactRepository: _ScriptedCurrentRepository(
            [scriptedMetadata()],
            beforeRead: () => observe('metadata'),
          ),
          artifactStorage: _ScriptedSidecarStorage(
            {},
            beforeRead: () => observe('sidecar miss'),
          ),
          generationPort: generation,
        );
        var live = true;
        var settled = false;
        final read = CurrentArtifactReadAdmission.run(
          () {
            if (!live) throw StateError('withdrawn');
          },
          () => service.getCurrentArtifact('file-1'),
        ).whenComplete(() => settled = true);
        final denied =
            expectLater(read, throwsA(isA<ParsedArtifactLifecycleException>()));

        await entered.future;
        live = false;
        await Future<void>.delayed(Duration.zero);
        expect(settled, isFalse);
        resume.complete();
        await denied;
        expect(settled, isTrue);
        expect(calls, entry.value);
      });
    }

    test('stable generation with missing sidecar is artifactCorrupt', () async {
      await seedLibraryFile();
      final metadata = scriptedMetadata();
      final service = scriptedService(
        _ScriptedCurrentRepository(
            <ParsedArtifactMetadata?>[metadata, metadata]),
        _ScriptedSidecarStorage(const <String, List<int>>{}),
      );

      try {
        await service.getCurrentArtifact('file-1');
        fail('expected artifactCorrupt');
      } catch (error) {
        expectLifecycleFailure(
          error,
          failure: ParsedArtifactLifecycleFailure.artifactCorrupt,
        );
      }
    });

    test('changed generation recovers through the latest current', () async {
      await seedLibraryFile();
      final first = scriptedMetadata();
      final latest = scriptedMetadata(
        artifactId: 'artifact-2',
        revision: 2,
        storageKey: 'artifacts/artifact-2.json',
      );
      final service = scriptedService(
        _ScriptedCurrentRepository(<ParsedArtifactMetadata?>[first, latest]),
        _ScriptedSidecarStorage(
          <String, List<int>>{latest.storageKey: scriptedPayloadBytes(latest)},
        ),
      );

      final snapshot = await service.getCurrentArtifact('file-1');

      expect(snapshot.artifact.artifactId, 'artifact-2');
      expect(snapshot.artifact.revision, 2);
    });

    test('continuously changing generations become transient, not missing',
        () async {
      await seedLibraryFile();
      final first = scriptedMetadata();
      final second = scriptedMetadata(
        artifactId: 'artifact-2',
        revision: 2,
        storageKey: 'artifacts/artifact-2.json',
      );
      final third = scriptedMetadata(
        artifactId: 'artifact-3',
        revision: 3,
        storageKey: 'artifacts/artifact-3.json',
      );
      final service = scriptedService(
        _ScriptedCurrentRepository(
          <ParsedArtifactMetadata?>[first, second, third],
        ),
        _ScriptedSidecarStorage(const <String, List<int>>{}),
      );

      try {
        await service.getCurrentArtifact('file-1');
        fail('expected temporarilyUnavailable');
      } catch (error) {
        expectLifecycleFailure(
          error,
          failure: ParsedArtifactLifecycleFailure.temporarilyUnavailable,
        );
      }
    });
  });

  test('a failed publish leaves reconcilable ContentAsset residue', () async {
    await seedLibraryFile();
    final libraryFile = File(p.join(tempDir.path, 'library', 'file-1'));
    await libraryFile.parent.create(recursive: true);
    await libraryFile.writeAsBytes('abc'.codeUnits);
    const ocrOptions = ParsedArtifactParseOptions(
      routeSelection: ParsedArtifactRouteSelection.ocrPdf,
    );

    final contentStore = ManagedContentAssetStore(managedRoot: tempDir);
    final probe = _ResetOrderProbe();
    final adapter = OcrParsedArtifactGenerationAdapter(
      managedFileStorage: ManagedFileStorageAdapter(managedRoot: tempDir),
      ocrClient: _ImageOcrClient(_imageOcrDocument()),
      activeOcrProfileLoader: () async => _syntheticOcrProfile(),
      contentAssetStore: contentStore,
      reclamationReset: probe,
    );
    final conflicting = _ConflictInjectingRepository(artifactRepository)
      ..inject = true;
    final withRealBytes = ParsedArtifactLifecycleService(
      libraryFileRepository: libraryRepository,
      artifactRepository: conflicting,
      artifactStorage: storage,
      generationPort: _AdapterGenerationPort(adapter),
      retrievalIndex: retrievalIndex,
      reclamationReset: probe,
    );

    try {
      await withRealBytes.ensureParsedArtifact(
        fileId: 'file-1',
        options: ocrOptions,
      );
      fail('expected publishConflict');
    } catch (error) {
      expectLifecycleFailure(
        error,
        failure: ParsedArtifactLifecycleFailure.publishConflict,
      );
    }

    expect(probe.called, isTrue);
    expect(await conflicting.findCurrentByFileId('file-1'), isNull);
    final assets = await contentStore.listAssets();
    expect(assets, hasLength(1));
    expect(assets.single.localAssetId, 'img_001');
    expect(
      contentStore.readAssetBytes(
        sourceId: assets.single.sourceId,
        localAssetId: assets.single.localAssetId,
      ),
      isNotNull,
    );

    final maintenance = ContentAssetLifecycleMaintenanceService(
      rootPages: SqliteContentAssetRootPageRepository(
        databaseHelper: DatabaseHelper.instance,
      ),
      contentAssets: contentStore,
      parsedArtifacts: withRealBytes,
      observations: ContentAssetReclamationObservationRepository(
        databaseHelper: DatabaseHelper.instance,
      ),
      nowUtcSeconds: () => 1000000,
    );
    final report = await maintenance.reportOnly();
    expect(report.liveCount, 0);
    final swept = await maintenance.sweepEligible();
    expect(swept.deletedCount, 0);
    expect(await contentStore.listAssets(), hasLength(1));
  });
}

RetrievalChunk _retrievalChunk(ParsedArtifactSnapshot snapshot) {
  return RetrievalChunk(
    chunkId: 'd2a-chunk-${snapshot.artifact.artifactId}',
    fileId: snapshot.artifact.fileId,
    artifactId: snapshot.artifact.artifactId,
    revision: snapshot.artifact.revision,
    sourceId: snapshot.artifact.artifactId,
    ordinal: 0,
    kind: RetrievalContentKind.paragraph,
    locator: 'document/part:0/window:0',
    partOrdinal: 0,
    windowOrdinal: 0,
    content: 'd2a retrieval content',
    contentHash: 'd' * 64,
    sourceRef: SourceRef.document(sourceId: snapshot.artifact.artifactId),
  );
}

RetrievalChunk _retrievalChunkForIdentity(
  RetrievalArtifactSnapshot snapshot,
) {
  return RetrievalChunk(
    chunkId: 'd2a-chunk-${snapshot.artifactId}',
    fileId: snapshot.fileId,
    artifactId: snapshot.artifactId,
    revision: snapshot.revision,
    sourceId: snapshot.artifactId,
    ordinal: 0,
    kind: RetrievalContentKind.paragraph,
    locator: 'document/part:0/window:0',
    partOrdinal: 0,
    windowOrdinal: 0,
    content: 'd2a retrieval content',
    contentHash: 'd' * 64,
    sourceRef: SourceRef.document(sourceId: snapshot.artifactId),
  );
}
