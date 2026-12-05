import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shiroha_quiz/application/agent/agent_retrieval_tool.dart';
import 'package:shiroha_quiz/application/conversations/conversation_service.dart';
import 'package:shiroha_quiz/application/parsed_artifacts/parsed_artifact_lifecycle.dart';
import 'package:shiroha_quiz/application/retrieval/retrieval.dart';
import 'package:shiroha_quiz/application/retrieval/retrieval_ports.dart';
import 'package:shiroha_quiz/application/retrieval/retrieval_scope_resolver.dart';
import 'package:shiroha_quiz/application/retrieval/retrieval_service.dart';
import 'package:shiroha_quiz/application/retrieval/semantic_retrieval_service.dart';
import 'package:shiroha_quiz/core/database/database_helper.dart';
import 'package:shiroha_quiz/core/database/retrieval_v21_schema.dart';
import 'package:shiroha_quiz/data/repositories/conversation_repository.dart';
import 'package:shiroha_quiz/data/repositories/library_file_repository.dart';
import 'package:shiroha_quiz/data/repositories/parsed_artifact_repository.dart';
import 'package:shiroha_quiz/data/repositories/project_repository.dart';
import 'package:shiroha_quiz/data/repositories/retrieval_index_repository.dart';
import 'package:shiroha_quiz/data/repositories/semantic_scope_resolver.dart';
import 'package:shiroha_quiz/domain/assets/library_file.dart';
import 'package:shiroha_quiz/domain/conversations/conversation.dart';
import 'package:shiroha_quiz/domain/projects/project.dart';
import 'package:shiroha_quiz/domain/retrieval/retrieval_chunk.dart';
import 'package:shiroha_quiz/services/file_library/managed_artifact_storage_adapter.dart';
import 'package:shiroha_quiz/services/file_library/managed_file_storage_adapter.dart';
import 'package:shiroha_quiz/services/parsed_artifacts/deterministic_parsed_artifact_generation_adapter.dart';
import 'package:shiroha_quiz/services/parsed_artifacts/parsed_artifact_lifecycle_service.dart';
import 'package:shiroha_quiz/services/retrieval/deterministic_source_chunker.dart';
import 'package:shiroha_quiz/services/retrieval/parsed_artifact_retrieval_source.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'lexical_quality_baseline.dart';
import 'lexical_quality_fixture.dart';
import 'semantic_quality_baseline.dart';
import 'assistant_lexical_cases.dart';

const _hiddenFact = '今天的隐藏数字是 59271';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;
  late LibraryFileRepository libraryRepository;
  late ParsedArtifactRepository artifactRepository;
  late ManagedFileStorageAdapter originalStorage;
  late RetrievalService retrievalService;
  late ParsedArtifactLifecycleService lifecycle;
  late _CurrentReadsOnly readOnly;
  late SqliteProjectRepository projects;
  late ConversationService conversations;
  late ApplicationRetrievalScopeResolver resolver;
  late SqliteRetrievalIndexRepository index;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    await DatabaseHelper.resetRuntimeProfileForTesting();
    tempDir = await Directory.systemTemp.createTemp('rag_lazy_');
    libraryRepository = LibraryFileRepository();
    artifactRepository = ParsedArtifactRepository();
    originalStorage = ManagedFileStorageAdapter(managedRoot: tempDir);
    lifecycle = ParsedArtifactLifecycleService(
      libraryFileRepository: libraryRepository,
      artifactRepository: artifactRepository,
      artifactStorage: ManagedArtifactStorageAdapter(managedRoot: tempDir),
      generationPort: DeterministicParsedArtifactGenerationAdapter(
        managedFileStorage: originalStorage,
      ),
    );
    readOnly = _CurrentReadsOnly(lifecycle);
    projects = SqliteProjectRepository();
    conversations = ConversationService(
        repository: SqliteConversationRepository(),
        conversationIdFactory: () => 'fixture-conversation',
        messageIdFactory: () => 'fixture-message');
    resolver = ApplicationRetrievalScopeResolver(
        projectRepository: projects, conversationService: conversations);
    index = SqliteRetrievalIndexRepository();
    retrievalService = RetrievalService(
      scopeResolver: resolver,
      artifactSource: ParsedArtifactRetrievalSource(
        lifecycle: lifecycle,
        metadata: artifactRepository,
      ),
      index: index,
      chunker: const DeterministicSourceChunker(),
    );
  });

  tearDown(() async {
    await DatabaseHelper.resetRuntimeProfileForTesting();
    if (await tempDir.exists()) await tempDir.delete(recursive: true);
  });

  Future<void> ingestMarkdown(String fileId, String markdown) => _ingestBytes(
      tempDir: tempDir,
      storage: originalStorage,
      libraryRepository: libraryRepository,
      fileId: fileId,
      displayName: '$fileId.md',
      mimeType: 'text/markdown',
      storageKey: originalStorage.allocateStorageKey(fileId),
      bytes: utf8.encode(markdown));

  Future<ParsedArtifactSnapshot> seed(String id) async {
    final result = await lifecycle.ensureParsedArtifact(
        fileId: id,
        options: const ParsedArtifactParseOptions(
            routeSelection: ParsedArtifactRouteSelection.markdown));
    expect(result.outcome, ParsedArtifactLifecycleOutcome.published);
    return result.snapshot;
  }

  SemanticRetrievalService semanticService(
      {CorpusFixtureEncoder? encoder,
      SemanticLimits limits = const SemanticLimits()}) {
    return SemanticRetrievalService(
        scopeResolver: SqliteSemanticScopeResolver(),
        source: F1SemanticArtifactSource(
            lifecycle: readOnly,
            metadata: artifactRepository,
            // This fixture exclusively owns all files. Injected writes settle
            // inside the encoder, before the next F1 verification starts.
            guardSources: (_) => () {}),
        chunker: const DeterministicSourceChunker(),
        authority: _FixtureAuthority(allowRemote: encoder?.remote ?? false),
        encoder: encoder,
        fallbackIndex: index,
        limits: limits);
  }

  test('offline Chinese and mixed-language lexical quality baseline', () async {
    expect(await _indexBuildCount(), 0);
    await checkLexicalQualityBaseline(
      retrieval: retrievalService,
      ingest: ingestMarkdown,
    );
  });

  registerAssistantLexicalCases(
    ingest: ingestMarkdown,
    directory: () => tempDir,
    service: () => retrievalService,
    conversations: () => conversations,
    semantic: () => semanticService(),
  );

  test(
      'offline semantic fixture and lexical retrieval share the labeled F1 corpus',
      () async {
    final chunks = <RetrievalChunk>[];
    final ids = lexicalCorpus.keys.toList()..sort();
    for (final id in ids) {
      await ingestMarkdown(id, lexicalCorpus[id]!);
      final document = await seed(id);
      chunks.addAll(const DeterministicSourceChunker()
          .project(
              fileId: id,
              artifactId: document.artifact.artifactId,
              revision: document.artifact.revision,
              document: document.sourceDocument)
          .chunks);
    }
    expect(chunks, hasLength(22));
    final encoder = CorpusFixtureEncoder();
    final semantic = semanticService(encoder: encoder);
    await checkSemanticQualityBaseline(
        lexical: retrievalService,
        semantic: semantic,
        encoder: encoder,
        chunks: chunks);

    await projects.createProject(Project(
        projectId: 'fixture-project',
        displayName: 'Fixture',
        createdAt: DateTime.utc(2026, 8, 14)));
    for (final id in ['catalog', 'cache']) {
      await projects.attachFile(projectId: 'fixture-project', fileId: id);
    }
    await conversations.startWithUserMessage(
        scope: ConversationScope.global(),
        content: 'fixture',
        fileIds: ['weather', 'motion']);
    for (final (scope, members) in <(RetrievalScopeRequest, List<String>)>[
      (const RetrievalProjectScope('fixture-project'), ['cache', 'catalog']),
      (
        const RetrievalConversationAttachmentsScope('fixture-conversation'),
        ['motion', 'weather']
      ),
    ]) {
      encoder.documents.clear();
      final result = await semantic.search(
          scope: scope,
          query: 'LRU 淘汰',
          limit: 20,
          space: corpusFixtureSpace,
          request: SemanticRequest());
      final admitted = chunks.where((c) => members.contains(c.fileId)).toList();
      expect(result.frozenScope.files.map((f) => f.fileId), members);
      expect(result.hits.map((h) => h.chunk.chunkId),
          unorderedEquals(admitted.map((c) => c.chunkId)));
      expect(encoder.documents.length, admitted.length);
      for (final (i, chunk) in admitted.indexed) {
        expect(encoder.documents[i] == chunk.content, isTrue);
      }
    }
    expect(readOnly.otherCalls, 0);
  });

  test('lexical fallback uses verified generations and never starts the parser',
      () async {
    const id = 'cache';
    await ingestMarkdown(id, lexicalCorpus[id]!);
    final scope = RetrievalFilesScope([id]);
    Future<SemanticSearchResult> search(SemanticRetrievalService service) =>
        service.search(
            scope: scope,
            query: 'LRU 淘汰',
            limit: 3,
            space: corpusFixtureSpace,
            request: SemanticRequest(),
            allowLexicalFallback: true);
    final missing = throwsA(isA<SemanticException>()
        .having((e) => e.failure, 'failure', SemanticFailure.artifactMissing));
    await expectLater(search(semanticService()), missing);
    expect(await artifactRepository.readRevisionHead(id), 0);
    expect(await _indexBuildCount(), 0);

    final document = await seed(id);
    await expectLater(
        search(semanticService()),
        throwsA(isA<SemanticException>().having(
            (e) => e.failure, 'failure', SemanticFailure.fallbackUnverified)));
    expect(await _indexBuildCount(), 0);
    final local = await retrievalService.retrieve(
        scope: scope, query: 'LRU 淘汰', limit: 3);
    final fallback = await search(semanticService());
    expect(fallback.strategy, SemanticEffectiveStrategy.lexicalV1);
    expect(fallback.fallbackReason, SemanticFailure.embeddingUnavailable);
    expect(fallback.hits, isNotEmpty);
    expect(
        fallback.hits
            .map((h) => (h.chunk.chunkId, h.lexicalScore, h.embeddingScore)),
        local.rankedHits
            .map((h) => (h.chunkId, h.lexicalScore, h.embeddingScore)));

    // The encoder settles its temporary error after the source disappears,
    // while the managed original remains parseable.
    final encoder = CorpusFixtureEncoder(afterDocumentBatch: () async {
      await lifecycle.removeCurrentArtifact(
          fileId: id, expectedRevision: document.artifact.revision);
      throw const SemanticException(
          SemanticFailure.embeddingTemporarilyUnavailable);
    });
    await expectLater(search(semanticService(encoder: encoder)), missing);
    expect(encoder.documentBatches, 1);
    expect(encoder.queries, isEmpty);
    expect(await artifactRepository.findCurrentByFileId(id), isNull);
    expect(await artifactRepository.readRevisionHead(id),
        document.artifact.revision);
    expect(readOnly.otherCalls, 0);
  });

  for (final batchSize in [1, 16]) {
    final nextSend = batchSize == 1 ? 'the second document batch' : 'the query';
    test('same-tuple F1 sidecar corruption blocks $nextSend', () async {
      for (final id in ['cache', 'weather']) {
        await ingestMarkdown(id, lexicalCorpus[id]!);
      }
      final scope = RetrievalFilesScope(['weather', 'cache']);
      final warmLexical =
          await retrievalService.retrieve(scope: scope, query: 'LRU');
      expect(warmLexical.rankedHits, isNotEmpty);
      final before = (await artifactRepository.findCurrentByFileId('weather'))!;
      final sidecar = File(p.join(tempDir.path, before.storageKey));
      final db = await DatabaseHelper.instance.database;
      final heads = await db.query('retrieval_index_heads', orderBy: 'file_id');
      expect(heads, hasLength(2));

      var corrupted = false, released = 0;
      final encoder = CorpusFixtureEncoder(
          remote: true,
          afterDocumentBatch: () async {
            if (corrupted) return;
            corrupted = true;
            final bytes = await sidecar.readAsBytes();
            bytes[bytes.length ~/ 2] ^= 1;
            await sidecar.writeAsBytes(bytes, flush: true);
          });
      final service = semanticService(
          encoder: encoder, limits: SemanticLimits(batchSize: batchSize));
      await expectLater(
          service.search(
              scope: scope,
              query: 'LRU',
              space: corpusFixtureSpace,
              request: SemanticRequest(),
              allowLexicalFallback: true,
              recipient: SemanticHitRecipient(
                  id: 'fixture-receiver', receive: (_) => released++)),
          throwsA(isA<SemanticException>().having(
              (e) => e.failure, 'failure', SemanticFailure.artifactCorrupt)));
      expect(corrupted, isTrue);
      expect(await sidecar.length(), before.sizeBytes);
      expect(await artifactRepository.findCurrentByFileId('weather'), before);
      expect(
          await db.query('retrieval_index_heads', orderBy: 'file_id'), heads);
      expect(encoder.documentBatches, 1);
      expect(encoder.queries, isEmpty);
      expect(released, 0);
      expect(readOnly.otherCalls, 0);
    });
  }

  test(
      'ordinary retrieval provisions TXT once, reuses it and repairs drifted lexical terms',
      () async {
    await _ingestTxt(
      tempDir: tempDir,
      storage: originalStorage,
      libraryRepository: libraryRepository,
      fileId: 'file-1',
      displayName: 'hidden-number.txt',
      storageKey: 'library/file-1',
      content: _hiddenFact,
    );

    expect(await artifactRepository.findCurrentByFileId('file-1'), isNull);
    expect(await artifactRepository.readRevisionHead('file-1'), 0);

    final first = await retrievalService.retrieve(
      scope: RetrievalFilesScope(const ['file-1']),
      query: '59271',
    );

    expect(first.perFileIssues, isEmpty);
    expect(first.rankedHits, isNotEmpty);
    expect(first.rankedHits.first.fileId, 'file-1');
    expect(first.rankedHits.first.revision, 1);
    expect(first.rankedHits.first.content, contains('59271'));
    expect(first.frozenScopeSnapshot.files.single.revision, 1);
    final metadata = (await artifactRepository.findCurrentByFileId('file-1'))!;
    expect(metadata.revision, 1);
    expect(metadata.parserRoute, 'txt');
    expect(await artifactRepository.readRevisionHead('file-1'), 1);

    final second = await retrievalService.retrieve(
      scope: RetrievalFilesScope(const ['file-1']),
      query: '59271',
    );

    expect(second.rankedHits, isNotEmpty);
    expect(second.rankedHits.first.content, contains('59271'));
    final after = (await artifactRepository.findCurrentByFileId('file-1'))!;
    expect(after.artifactId, metadata.artifactId);
    expect(after.revision, 1);
    expect(await artifactRepository.readRevisionHead('file-1'), 1);

    final db = await DatabaseHelper.instance.database;
    await db.update('retrieval_chunks', {'body': 'spurious'},
        where: 'chunk_id = ?', whereArgs: [first.rankedHits.first.chunkId]);
    expect(
        await db.rawQuery(
            'SELECT rowid FROM retrieval_chunks_fts WHERE retrieval_chunks_fts MATCH ?',
            ['"59271"']),
        isEmpty);
    final evidence = RetrievalExecutionEvidence();
    final repaired = await retrievalService.retrieve(
        scope: RetrievalFilesScope(['file-1']),
        query: '59271',
        executionEvidence: evidence);
    expect(evidence.derivedCacheWritten, isTrue);
    expect(repaired.perFileIssues, isEmpty);
    expect(repaired.rankedHits.single.chunkId, first.rankedHits.single.chunkId);
    expect(await artifactRepository.findCurrentByFileId('file-1'), metadata);
  });

  const orphanWithMissingInsert =
      'orphan indexed row with insert trigger absent';
  for (final fault in [
    'missing indexed row',
    'delete trigger absent',
    'insert trigger absent',
    orphanWithMissingInsert,
  ]) {
    test('ordinary retrieval excludes only the failed file for $fault',
        () async {
      const failedFile = 'book';
      final healthyFile =
          fault == orphanWithMissingInsert ? 'appendix' : 'notes';
      for (final id in [failedFile, healthyFile]) {
        await ingestMarkdown(id, 'quadratic lesson');
      }
      final scope = RetrievalFilesScope([failedFile, healthyFile]);
      final first =
          await retrievalService.retrieve(scope: scope, query: 'quadratic');
      expect(first.perFileIssues, isEmpty);
      final chunkId =
          first.rankedHits.singleWhere((h) => h.fileId == failedFile).chunkId;
      final file = (await libraryRepository.findById(failedFile))!;
      final original = originalStorage.resolveManagedFile(file.storageKey);
      final originalBytes = await original.readAsBytes();
      final artifact =
          (await artifactRepository.findCurrentByFileId(failedFile))!;
      final sidecar = File(p.join(tempDir.path, artifact.storageKey));
      final artifactBytes = await sidecar.readAsBytes();
      final db = await DatabaseHelper.instance.database;
      if (fault == 'missing indexed row') {
        await db.execute('''
          INSERT INTO retrieval_chunks_fts(retrieval_chunks_fts, rowid, heading, body)
          SELECT 'delete', rowid, heading, body FROM retrieval_chunks WHERE chunk_id = ?
        ''', [chunkId]);
        // External-content reads still expose both rows after the index entry is gone.
        expect(await db.query('retrieval_chunks_fts', columns: ['rowid']),
            hasLength(2));
        expect(await db.query('retrieval_chunks_fts_docsize'), hasLength(1));
      } else if (fault == orphanWithMissingInsert) {
        // The healthy file sorts first. The target's missing content leaves
        // its FTS row at the next rowid SQLite would assign to a chunk.
        await db.execute('DROP TRIGGER retrieval_chunks_ad');
        await db.delete('retrieval_chunks',
            where: 'chunk_id = ?', whereArgs: [chunkId]);
        await db.execute(retrievalDeleteTriggerDdl);
        await db.execute('DROP TRIGGER retrieval_chunks_ai');
      } else {
        await db.update('retrieval_chunks', {'body': 'spurious'},
            where: 'chunk_id = ?', whereArgs: [chunkId]);
        await db.execute(fault == 'delete trigger absent'
            ? 'DROP TRIGGER retrieval_chunks_ad'
            : 'DROP TRIGGER retrieval_chunks_ai');
      }
      Future<List<Object?>> cacheState() async => [
            await db.query('retrieval_index_heads', orderBy: 'file_id'),
            await db.query('retrieval_index_builds', orderBy: 'build_id'),
            await db.query('retrieval_chunks', orderBy: 'chunk_id'),
            await db.rawQuery(
                'SELECT id, hex(sz) AS size FROM retrieval_chunks_fts_docsize ORDER BY id'),
            await db.rawQuery(
                'SELECT rowid, bm25(retrieval_chunks_fts) AS rank FROM retrieval_chunks_fts WHERE retrieval_chunks_fts MATCH ? ORDER BY rowid',
                ['"quadratic" OR "spurious"']),
          ];
      final before = await cacheState();
      final evidence = RetrievalExecutionEvidence();
      final result = await retrievalService.retrieve(
          scope: scope, query: 'quadratic', executionEvidence: evidence);
      expect(result.perFileIssues.map((issue) => (issue.fileId, issue.code)),
          [(failedFile, RetrievalFileIssueCode.indexBuildFailed)]);
      expect(
          result.frozenScopeSnapshot.files.map((f) => f.fileId), [healthyFile]);
      expect(result.rankedHits.map((h) => h.fileId), [healthyFile]);
      expect(evidence.derivedCacheWritten, isFalse);
      expect(evidence.effectKnown, isFalse);
      expect(await cacheState(), before);
      expect(await libraryRepository.findById(failedFile), file);
      expect(await original.readAsBytes(), originalBytes);
      expect(
          await artifactRepository.findCurrentByFileId(failedFile), artifact);
      expect(await artifactRepository.readRevisionHead(failedFile),
          artifact.revision);
      expect(await sidecar.readAsBytes(), artifactBytes);
    });
  }

  test('agent path without approval never provisions body retrieval', () async {
    await _ingestTxt(
      tempDir: tempDir,
      storage: originalStorage,
      libraryRepository: libraryRepository,
      fileId: 'file-1',
      displayName: 'hidden-number.txt',
      storageKey: 'library/file-1',
      content: _hiddenFact,
    );
    final dispatcher = AgentRetrievalToolDispatcher(
      retrieval: retrievalService,
    );

    final output = await dispatcher.dispatch(
      argumentsJson: jsonEncode({
        'query': '59271',
        'file_ids': ['file-1'],
      }),
      grant: null,
      turnRequestId: 'turn-1',
      conversationId: 'conversation-1',
      sourceUserMessageId: 'message-1',
      providerProfileId: 'profile-1',
      currentFileIds: ['file-1'],
      serializationAllowed: () async => true,
    );

    expect(jsonDecode(output)['error']['code'], 'access_denied');
    expect(await artifactRepository.findCurrentByFileId('file-1'), isNull);
    expect(await artifactRepository.readRevisionHead('file-1'), 0);
    expect(await _indexBuildCount(), 0);
  });

  test('unsupported scanned source is never silently OCRed or fabricated',
      () async {
    await _ingestBytes(
      tempDir: tempDir,
      storage: originalStorage,
      libraryRepository: libraryRepository,
      fileId: 'file-2',
      displayName: 'scan.png',
      mimeType: 'image/png',
      storageKey: 'library/file-2',
      bytes: <int>[137, 80, 78, 71, 13, 10, 26, 10],
    );

    final result = await retrievalService.retrieve(
      scope: RetrievalFilesScope(const ['file-2']),
      query: 'hidden',
    );

    expect(result.rankedHits, isEmpty);
    expect(result.perFileIssues, hasLength(1));
    expect(result.perFileIssues.single.fileId, 'file-2');
    expect(await artifactRepository.findCurrentByFileId('file-2'), isNull);
    expect(await artifactRepository.readRevisionHead('file-2'), 0);
    expect(await _indexBuildCount(), 0);
  });

  test('artifactCorrupt stays a hard per-file issue and is never auto-repaired',
      () async {
    await _ingestTxt(
      tempDir: tempDir,
      storage: originalStorage,
      libraryRepository: libraryRepository,
      fileId: 'file-1',
      displayName: 'hidden-number.txt',
      storageKey: 'library/file-1',
      content: _hiddenFact,
    );
    final first = await retrievalService.retrieve(
      scope: RetrievalFilesScope(const ['file-1']),
      query: '59271',
    );
    expect(first.rankedHits, isNotEmpty);
    final metadata = (await artifactRepository.findCurrentByFileId('file-1'))!;
    final sidecar = File(p.join(tempDir.path, metadata.storageKey));
    await sidecar.writeAsBytes(utf8.encode('corrupted sidecar bytes'));

    final result = await retrievalService.retrieve(
      scope: RetrievalFilesScope(const ['file-1']),
      query: '59271',
    );

    expect(result.rankedHits, isEmpty);
    expect(result.perFileIssues.single.code,
        RetrievalFileIssueCode.artifactCorrupt);
    expect(
        (await artifactRepository.findCurrentByFileId('file-1'))!.revision, 1);
    expect(await artifactRepository.readRevisionHead('file-1'), 1);
  });
}

Future<void> _ingestTxt({
  required Directory tempDir,
  required ManagedFileStorageAdapter storage,
  required LibraryFileRepository libraryRepository,
  required String fileId,
  required String displayName,
  required String storageKey,
  required String content,
}) {
  return _ingestBytes(
    tempDir: tempDir,
    storage: storage,
    libraryRepository: libraryRepository,
    fileId: fileId,
    displayName: displayName,
    mimeType: 'text/plain',
    storageKey: storageKey,
    bytes: utf8.encode(content),
  );
}

Future<void> _ingestBytes({
  required Directory tempDir,
  required ManagedFileStorageAdapter storage,
  required LibraryFileRepository libraryRepository,
  required String fileId,
  required String displayName,
  required String mimeType,
  required String storageKey,
  required List<int> bytes,
}) async {
  final fixture = File(p.join(tempDir.path, displayName));
  await fixture.writeAsBytes(bytes);
  final copy = await storage.copyIntoManagedStorage(
    externalPath: fixture.path,
    storageKey: storageKey,
  );
  await fixture.delete();
  await libraryRepository.save(
    LibraryFile(
      fileId: fileId,
      displayName: displayName,
      mimeType: mimeType,
      sizeBytes: copy.sizeBytes,
      sha256: copy.sha256,
      storageKey: storageKey,
      createdAt: DateTime.utc(2026, 8, 14),
    ),
  );
}

Future<int> _indexBuildCount() async {
  final db = await DatabaseHelper.instance.database;
  final rows = await db.rawQuery('SELECT count(*) AS count '
      'FROM retrieval_index_builds');
  return rows.single['count']! as int;
}

final class _CurrentReadsOnly extends Fake
    implements ParsedArtifactLifecyclePort {
  _CurrentReadsOnly(this.lifecycle);
  final ParsedArtifactLifecyclePort lifecycle;
  int otherCalls = 0;

  @override
  Future<ParsedArtifactSnapshot> getCurrentArtifact(String fileId) =>
      lifecycle.getCurrentArtifact(fileId);

  @override
  dynamic noSuchMethod(Invocation invocation) {
    otherCalls++;
    return super.noSuchMethod(invocation);
  }
}

final class _FixtureAuthority implements SemanticAuthority {
  const _FixtureAuthority({required this.allowRemote});
  final bool allowRemote;

  @override
  void checkSelection(SemanticRequest request, RetrievalScopeRequest scope,
      EmbeddingSpace space) {
    expect(space, corpusFixtureSpace);
  }

  @override
  void checkScope(RetrievalScopeRequest scope, List<String> fileIds,
      EmbeddingSpace space) {}

  @override
  void checkConsent(SemanticRequest request, EmbeddingRole role,
      EmbeddingSpace space, RetrievalScopeSnapshot scope) {
    expect(allowRemote, isTrue,
        reason: 'Local encoding must not request transfer consent');
    expect(space, corpusFixtureSpace);
  }

  @override
  void checkRelease(
      SemanticRequest request, String recipient, RetrievalScopeSnapshot scope) {
    expect(recipient, 'fixture-receiver');
  }
}
