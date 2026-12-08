import 'dart:collection';

import 'package:flutter_test/flutter_test.dart';
import 'package:shiroha_quiz/application/file_library/file_library_ports.dart';
import 'package:shiroha_quiz/application/file_library/library_file_deletion.dart';
import 'package:shiroha_quiz/application/file_library/library_folder_repository.dart';
import 'package:shiroha_quiz/application/file_library/library_folder_service.dart';
import 'package:shiroha_quiz/application/parsed_artifacts/current_artifact_read_admission.dart';
import 'package:shiroha_quiz/application/parsed_artifacts/parsed_artifact_lifecycle.dart';
import 'package:shiroha_quiz/application/projects/project_repository.dart';
import 'package:shiroha_quiz/application/projects/project_service.dart';
import 'package:shiroha_quiz/application/study_query/study_query_dtos.dart';
import 'package:shiroha_quiz/application/study_query/study_query_error.dart';
import 'package:shiroha_quiz/application/study_query/study_query_ports.dart';
import 'package:shiroha_quiz/application/study_query/study_query_service.dart';
import 'package:shiroha_quiz/application/u1_workspace/u1_workspace_dtos.dart';
import 'package:shiroha_quiz/application/u1_workspace/u1_workspace_facade.dart';
import 'package:shiroha_quiz/core/database/database_helper.dart';
import 'package:shiroha_quiz/data/repositories/library_file_repository.dart';
import 'package:shiroha_quiz/data/repositories/library_folder_repository.dart';
import 'package:shiroha_quiz/data/repositories/project_repository.dart';
import 'package:shiroha_quiz/data/repositories/question_repository.dart';
import 'package:shiroha_quiz/domain/assets/library_file.dart';
import 'package:shiroha_quiz/domain/assets/library_folder.dart';
import 'package:shiroha_quiz/domain/assets/parsed_artifact.dart';
import 'package:shiroha_quiz/domain/projects/project.dart';
import 'package:shiroha_quiz/domain/source/source_document.dart';
import 'package:shiroha_quiz/ui/assistant/workspace_controller.dart';
// ignore: depend_on_referenced_packages
import 'package:sqflite_common/sqflite_logger.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../support/fixture_project_summaries.dart';
import '../../support/in_memory_recent_library_files.dart';

part 'file_detail_space_cases.dart';
part 'unclassified_asset_cases.dart';

const _sha = 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad';

typedef _SqlRead = SqfliteLoggerSqlEvent<List<Map<String, Object?>>>;

Future<void> _openObservedDatabase(
    void Function(SqfliteLoggerEvent) log) async {
  sqfliteFfiInit();
  await DatabaseHelper.resetRuntimeProfileForTesting();
  final previous = databaseFactoryOrNull;
  // ignore: experimental_member_use
  databaseFactoryOrNull = SqfliteDatabaseFactoryLogger(
      databaseFactoryFfiNoIsolate,
      options: SqfliteLoggerOptions(log: log));
  addTearDown(() async {
    await DatabaseHelper.resetRuntimeProfileForTesting();
    databaseFactoryOrNull = previous;
  });
  await DatabaseHelper.instance.database;
}

LibraryFile _file(String id, int hour) => LibraryFile(
      fileId: id,
      displayName: '$id.pdf',
      mimeType: 'application/pdf',
      sizeBytes: hour,
      sha256: _sha,
      storageKey: 'library/$id',
      createdAt: DateTime.utc(2026, 8, 9, hour),
    );

final class _Files with InMemoryRecentLibraryFiles {
  final Map<String, LibraryFile> values = <String, LibraryFile>{};

  @override
  Future<List<LibraryFile>> readFixtureFiles() async => values.values.toList();

  @override
  Future<LibraryFile?> findById(String fileId) async => values[fileId];

  @override
  Future<void> save(LibraryFile file) async => values[file.fileId] = file;
}

final class _ObservedFileRepository extends LibraryFileRepository {
  int allReads = 0;
  int projectionReads = 0;

  @override
  Future<List<LibraryFile>> findAll() async {
    allReads++;
    return _observe(await super.findAll());
  }

  @override
  Future<List<LibraryFile>> findRecent({required int limit}) async =>
      _observe(await super.findRecent(limit: limit));

  // Count the metadata consumed by the Facade when it projects its summaries.
  List<LibraryFile> _observe(List<LibraryFile> files) {
    return UnmodifiableListView(files.map((file) {
      projectionReads++;
      return file;
    }));
  }
}

final class _Deletion implements LibraryFileDeletionPort {
  String? receivedFileId;
  LibraryFileDeletionResult? result;

  @override
  Future<LibraryFileDeletionResult> deleteLibraryFile(String fileId) async {
    receivedFileId = fileId;
    return result!;
  }
}

final class _Ingestion implements FileIngestionPort {
  _Ingestion(this.files);

  final _Files files;
  String? receivedMimeType;

  @override
  Future<LibraryFile> ingest({
    required String externalPath,
    required String displayName,
    String? mimeType,
  }) async {
    receivedMimeType = mimeType;
    final value = LibraryFile(
      fileId: 'ingested-file',
      displayName: displayName,
      mimeType: mimeType ?? 'application/octet-stream',
      sizeBytes: 1,
      sha256: _sha,
      storageKey: 'library/ingested-file',
      createdAt: DateTime.utc(2026, 8, 9),
    );
    await files.save(value);
    return value;
  }
}

final class _Folders extends Fake implements LibraryFolderRepositoryPort {
  _Folders(this.files);

  final _Files files;
  final Map<String, LibraryFolder> values = <String, LibraryFolder>{};
  final Map<String, String> memberships = <String, String>{};

  @override
  Future<void> createFolder(LibraryFolder folder) async {
    values[folder.folderId] = folder;
  }

  @override
  Future<List<LibraryFolder>> listFolders() async => values.values.toList();

  @override
  Future<LibraryFolder?> findFolder(String folderId) async => values[folderId];

  @override
  Future<LibraryFolder> renameFolder({
    required String folderId,
    required String displayName,
  }) async {
    final old = values[folderId]!;
    return values[folderId] = LibraryFolder(
      folderId: folderId,
      displayName: displayName,
      createdAt: old.createdAt,
    );
  }

  @override
  Future<void> deleteFolder(String folderId) async {
    values.remove(folderId);
    memberships.removeWhere((_, value) => value == folderId);
  }

  @override
  Future<LibraryFolder?> getFolderForFile(String fileId) async {
    final folderId = memberships[fileId];
    return folderId == null ? null : values[folderId];
  }

  @override
  Future<void> moveFileToFolder({
    required String fileId,
    required String folderId,
  }) async {
    memberships[fileId] = folderId;
  }

  @override
  Future<void> removeFileFromFolder(String fileId) async {
    memberships.remove(fileId);
  }

  @override
  Future<List<LibraryFile>> listFilesInFolder(String folderId) async =>
      files.values.values
          .where((file) => memberships[file.fileId] == folderId)
          .toList();

  @override
  Future<List<LibraryFile>> listUnclassifiedFiles() async => files.values.values
      .where((file) => !memberships.containsKey(file.fileId))
      .toList();
}

final class _Projects implements ProjectRepository {
  final Map<String, Project> projects = <String, Project>{};
  final Map<String, Set<String>> files = <String, Set<String>>{};
  final Map<String, Set<String>> banks = <String, Set<String>>{};

  @override
  Future<void> attachBank({
    required String projectId,
    required String bankName,
  }) async =>
      banks.putIfAbsent(projectId, () => <String>{}).add(bankName);

  @override
  Future<void> attachFile({
    required String projectId,
    required String fileId,
  }) async =>
      files.putIfAbsent(projectId, () => <String>{}).add(fileId);

  @override
  Future<void> createProject(Project project) async {
    projects[project.projectId] = project;
  }

  @override
  Future<void> deleteProject(String projectId) async {
    projects.remove(projectId);
    files.remove(projectId);
    banks.remove(projectId);
  }

  @override
  Future<void> detachBank({
    required String projectId,
    required String bankName,
  }) async =>
      banks[projectId]?.remove(bankName);

  @override
  Future<void> detachFile({
    required String projectId,
    required String fileId,
  }) async =>
      files[projectId]?.remove(fileId);

  @override
  Future<Project?> getProject(String projectId) async => projects[projectId];

  @override
  Future<List<Project>> listProjects() async => projects.values.toList();

  @override
  Future<List<ProjectWithCounts>> listProjectsWithCounts(
          {String? linkedFileId}) async =>
      fixtureProjectSummaries(projects.values,
          files: files, banks: banks, linkedFileId: linkedFileId);

  @override
  Future<List<String>> listProjectBankNames(String projectId) async =>
      (banks[projectId]?.toList() ?? <String>[])..sort();

  @override
  Future<List<String>> listProjectFileIds(String projectId) async =>
      (files[projectId]?.toList() ?? <String>[])..sort();

  @override
  Future<Set<String>> findLinkedFileIds(Iterable<String> fileIds) =>
      fixtureLinkedKeys(fileIds, listProjectIdsForFile);

  @override
  Future<Set<String>> findLinkedBankNames(Iterable<String> bankNames) =>
      fixtureLinkedKeys(bankNames, listProjectIdsForBank);

  @override
  Future<List<String>> listProjectIdsForBank(String bankName) async =>
      projects.keys
          .where((id) => banks[id]?.contains(bankName) ?? false)
          .toList();

  @override
  Future<List<String>> listProjectIdsForFile(String fileId) async =>
      projects.keys
          .where((id) => files[id]?.contains(fileId) ?? false)
          .toList();

  @override
  Future<Project> renameProject({
    required String projectId,
    required String displayName,
  }) async {
    final old = projects[projectId]!;
    final value = Project(
      projectId: projectId,
      displayName: displayName,
      createdAt: old.createdAt,
    );
    projects[projectId] = value;
    return value;
  }
}

final class _QuestionPort extends Fake implements StudyQuestionQueryPort {
  _QuestionPort(this.banks, {this.nextPage});

  final List<QuestionBankSummary> banks;
  final StudyPage<QuestionBankSummary> Function(String afterBankName)? nextPage;

  @override
  Future<StudyPage<QuestionBankSummary>> listStudyQuestionBanks({
    required int nowUnixSeconds,
    required int limit,
    String? afterBankName,
  }) async {
    final readNext = nextPage;
    if (afterBankName != null && readNext != null) {
      return readNext(afterBankName);
    }
    final start = afterBankName == null
        ? 0
        : banks.indexWhere((bank) => bank.bankName == afterBankName) + 1;
    final remaining = banks.skip(start).toList();
    return StudyPage.byTextKey(
      items: remaining.take(limit).toList(),
      nextTextKey:
          remaining.length > limit ? remaining[limit - 1].bankName : null,
    );
  }
}

final class _MetricsPort extends Fake implements StudyMetricsQueryPort {}

final class _FakeParsedArtifactLifecycle
    implements ParsedArtifactLifecyclePort {
  final Map<String, ParsedArtifactSnapshot> artifacts =
      <String, ParsedArtifactSnapshot>{};
  final List<(String, ParsedArtifactParseOptions)> ensureCalls =
      <(String, ParsedArtifactParseOptions)>[];
  Object? ensureError;
  Object? currentError;

  @override
  Future<ParsedArtifactSnapshot> getCurrentArtifact(String fileId) async {
    if (currentError != null) {
      throw currentError!;
    }
    final artifact = artifacts[fileId];
    if (artifact == null) {
      throw const ParsedArtifactLifecycleException(
        ParsedArtifactLifecycleFailure.artifactMissing,
      );
    }
    return artifact;
  }

  @override
  Future<ParsedArtifactEnsureResult> ensureParsedArtifact({
    required String fileId,
    required ParsedArtifactParseOptions options,
  }) async {
    ensureCalls.add((fileId, options));
    if (ensureError != null) {
      throw ensureError!;
    }
    final existing = artifacts[fileId];
    if (existing != null) {
      return ParsedArtifactEnsureResult(
        outcome: ParsedArtifactLifecycleOutcome.cacheHit,
        snapshot: existing,
      );
    }
    final created = ParsedArtifactSnapshot(
      artifact: ParsedArtifact(
        fileId: fileId,
        artifactId: 'artifact-$fileId',
        revision: 1,
        payloadSchemaVersion: 1,
      ),
      sourceDocument: SourceDocument(sourceId: 'artifact-$fileId'),
      parserRoute: options.routeSelection == ParsedArtifactRouteSelection.ocrPdf
          ? 'ocr_pdf'
          : 'pdf_text',
    );
    artifacts[fileId] = created;
    return ParsedArtifactEnsureResult(
      outcome: ParsedArtifactLifecycleOutcome.published,
      snapshot: created,
    );
  }

  @override
  Future<ParsedArtifactEnsureResult> reparseArtifact({
    required String fileId,
    required ParsedArtifactParseOptions options,
    required int expectedRevision,
  }) =>
      ensureParsedArtifact(fileId: fileId, options: options);

  @override
  Future<void> removeCurrentArtifact({
    required String fileId,
    required int expectedRevision,
  }) async {
    artifacts.remove(fileId);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _Files files;
  late _Ingestion ingestion;
  late _Projects projects;
  late _Folders folders;
  late _FakeParsedArtifactLifecycle lifecycle;
  late _Deletion deletion;
  late U1WorkspaceFacade facade;

  U1WorkspaceFacade buildFacade(LibraryFileRepositoryPort repository,
      {ProjectRepository? projectRepository,
      LibraryFolderRepositoryPort? folderRepository,
      StudyQuestionQueryPort? banks}) {
    return U1WorkspaceFacade(
      projectService: ProjectService(
        repository: projectRepository ?? projects,
        projectIdFactory: () => 'project-new',
      ),
      fileRepository: repository,
      fileIngestion: ingestion,
      folderService: LibraryFolderService(
        repository: folderRepository ?? folders,
        folderIdFactory: () => 'folder-new',
      ),
      studyQueryService: StudyQueryService(
        questionQuery: banks ??
            _QuestionPort(const <QuestionBankSummary>[
              QuestionBankSummary(
                bankName: 'existing-bank',
                folderName: '未分类',
                questionCount: 3,
                dueCount: 1,
                masteredCount: 1,
              ),
            ]),
        metricsQuery: _MetricsPort(),
      ),
      parsedArtifactLifecycle: lifecycle,
      libraryFileDeletion: deletion,
      mcpProjection: McpWorkspaceProjection(
        state: McpCapabilityState.configuredAvailable,
        transport: McpTransport.localStdio,
        permission: McpPermission.readOnly,
        toolNames: const <String>['list_question_banks'],
      ),
    );
  }

  setUp(() {
    files = _Files();
    ingestion = _Ingestion(files);
    projects = _Projects();
    folders = _Folders(files);
    lifecycle = _FakeParsedArtifactLifecycle();
    deletion = _Deletion();
    facade = buildFacade(files);
  });

  _unclassifiedAssetCases((banks) => buildFacade(LibraryFileRepository(),
      projectRepository: SqliteProjectRepository(), banks: banks));

  _fileDetailSpaceCases(() => buildFacade(LibraryFileRepository(),
      projectRepository: SqliteProjectRepository(),
      folderRepository: SqliteLibraryFolderRepository()));

  test('recent reads and projects only the legacy top twenty on SQLite',
      () async {
    final queries = <({String sql, int rows})>[];
    var capture = false;
    await _openObservedDatabase((event) {
      if (capture && event is _SqlRead) {
        queries.add((sql: event.sql, rows: event.result!.length));
      }
    });
    final repository = _ObservedFileRepository();
    final sqliteFacade = buildFacade(repository);
    final seeded = <LibraryFile>[];
    for (final count in [0, 19, 20, 21, 1024]) {
      while (seeded.length < count) {
        final i = seeded.length;
        final prefix = i % 3 == 0 ? 'File' : 'file';
        // Reversed IDs and repeated timestamps put ties across the cutoff.
        final id = '$prefix-${(1024 - i).toString().padLeft(4, '0')}';
        final file = _file(id, i % 8);
        await repository.save(file);
        seeded.add(file);
      }
      final legacyOrder = List.of(seeded)
        ..sort((left, right) {
          final created = right.createdAt.compareTo(left.createdAt);
          return created != 0 ? created : left.fileId.compareTo(right.fileId);
        });
      final expected = legacyOrder.take(20);
      queries.clear();
      repository.allReads = 0;
      repository.projectionReads = 0;
      capture = true;
      final all = await sqliteFacade.listLibraryFiles();
      capture = false;
      expect(queries.single.rows, count);
      expect(repository.allReads, 1);
      expect(repository.projectionReads, count);
      expect(all.map((f) => f.fileId), legacyOrder.map((f) => f.fileId));

      queries.clear();
      repository.allReads = 0;
      repository.projectionReads = 0;
      capture = true;
      final recent =
          await sqliteFacade.listLibraryFiles(view: FileLibraryView.recent);
      capture = false;

      expect(queries.single.sql, contains('LIMIT 20'), reason: 'rows=$count');
      expect(queries.single.rows, expected.length, reason: 'rows=$count');
      expect(repository.allReads, isZero, reason: 'Recent must avoid findAll');
      expect(repository.projectionReads, expected.length,
          reason: 'rows=$count');
      expect(
          recent.map((f) =>
              (f.fileId, f.displayName, f.mimeType, f.sizeBytes, f.createdAt)),
          expected.map((f) =>
              (f.fileId, f.displayName, f.mimeType, f.sizeBytes, f.createdAt)),
          reason: 'rows=$count');
      expect(recent.clear, throwsUnsupportedError);
    }
  });

  test('search stays within recent and other file sources stay complete',
      () async {
    final folder = await facade.createLibraryFolder('Synthetic');
    final space = await facade.createLearningSpace('Synthetic');
    final ids = <String>[];
    for (var i = 0; i < 48; i++) {
      final id = 'file-${i.toString().padLeft(2, '0')}';
      await files.save(_file(id, i));
      ids.add(id);
      if (i.isEven) {
        await facade.moveLibraryFileToFolder(
            fileId: id, folderId: folder.folderId);
      }
    }
    projects.files[space.projectId] = {ids.last};
    final controller = FileLibraryController(facade);
    addTearDown(controller.dispose);
    await controller.load();
    expect(controller.view, FileLibraryView.all);
    expect(controller.files.map((file) => file.fileId), ids.reversed);
    controller.setQuery('FILE-00');
    expect(controller.visibleFiles.single.fileId, ids.first);
    await controller.load(nextView: FileLibraryView.recent);
    expect(controller.files.map((file) => file.fileId), ids.reversed.take(20));
    expect(controller.visibleFiles, isEmpty);

    final inFolder = await facade.listFilesInLibraryFolder(folder.folderId);
    expect(inFolder.map((file) => file.fileId),
        [for (var i = 46; i >= 0; i -= 2) ids[i]]);
    final unclassified =
        await facade.listLibraryFiles(view: FileLibraryView.unclassified);
    expect(unclassified.map((file) => file.fileId),
        [for (var i = 47; i >= 0; i -= 2) ids[i]]);
    final attachable = await facade.listAttachableLibraryFiles(space.projectId);
    expect(attachable!.map((file) => file.fileId), ids.reversed.skip(1));
  });

  test('space list reads ordered metadata and relation counts in one query',
      () async {
    final events = <SqfliteLoggerEvent>[];
    await _openObservedDatabase(events.add);
    final repository = SqliteProjectRepository();
    final library = LibraryFileRepository();
    final sqliteFacade = buildFacade(library, projectRepository: repository);

    Future<void> addSpace(String id, int hour,
        {List<String> files = const [], List<String> banks = const []}) async {
      await repository.createProject(Project(
          projectId: id,
          displayName: 'Space $id',
          createdAt: DateTime.utc(2026, 8, 9, hour)));
      for (final fileId in files) {
        await repository.attachFile(projectId: id, fileId: fileId);
      }
      for (final bank in banks) {
        await repository.attachBank(projectId: id, bankName: bank);
      }
    }

    Future<void> checkList(List<String> expectedIds) async {
      final legacy = [
        for (final p in await repository.listProjects())
          (
            p.projectId,
            p.displayName,
            p.createdAt,
            (await repository.listProjectFileIds(p.projectId)).length,
            (await repository.listProjectBankNames(p.projectId)).length,
          ),
      ];
      events.clear();
      final summaries = await sqliteFacade.listLearningSpaces();
      expect(events, hasLength(1), reason: 'spaces=${expectedIds.length}');
      final rows = (events.single as _SqlRead).result!;
      expect(rows, hasLength(expectedIds.length));
      for (final row in rows) {
        expect(row.keys.toSet(), {
          'project_id',
          'display_name',
          'created_at',
          'file_count',
          'bank_count'
        });
      }
      expect(summaries.map((s) => s.projectId), expectedIds);
      expect(
          summaries.map((s) => (
                s.projectId,
                s.displayName,
                s.createdAt,
                s.fileCount,
                s.bankCount
              )),
          legacy);
      expect(summaries.clear, throwsUnsupportedError);
    }

    await checkList([]);
    await addSpace('empty', 2);
    await checkList(['empty']);
    await library.save(_file('shared', 1));
    await library.save(_file('second', 2));
    final db = await DatabaseHelper.instance.database;
    for (final id in ['q1', 'q2']) {
      await db.insert('questions', {
        'id': id,
        'type': 0,
        'content': 'Synthetic question',
        'standard_answer': 'A',
        'created_at': 1,
        'bank_name': 'existing-bank',
      });
    }
    await addSpace('b', 1, files: ['shared'], banks: ['existing-bank']);
    await addSpace('B', 1,
        files: ['shared', 'second'],
        banks: ['existing-bank', 'missing-bank', 'other-bank']);
    await addSpace('files', 0, files: ['shared']);
    await addSpace('banks', 0, banks: ['missing-bank']);
    const firstFive = ['banks', 'files', 'B', 'b', 'empty'];
    await checkList(firstFive);

    final extraIds =
        List.generate(32, (i) => 'space-${i.toString().padLeft(2, '0')}');
    for (final id in extraIds.reversed) {
      await addSpace(id, 3);
    }
    await checkList([...firstFive, ...extraIds]);
  });

  test('space detail batches only its linked metadata on SQLite', () async {
    final events = <SqfliteLoggerEvent>[];
    await _openObservedDatabase(events.add);
    final db = await DatabaseHelper.instance.database;
    final library = LibraryFileRepository();
    final sqliteFacade = buildFacade(library,
        projectRepository: SqliteProjectRepository(),
        banks: QuestionRepository());
    final space = await sqliteFacade.createLearningSpace('Synthetic');
    final linked = <LibraryFile>[];

    for (var i = 0; i < 1024; i++) {
      await library.save(_file('outside-$i', 9));
    }
    // This key satisfies SQLite's non-empty check but fails F0 row decoding.
    await db.update('library_files', {'storage_key': '..'},
        where: 'file_id = ?', whereArgs: ['outside-0']);
    final questions = db.batch();
    for (var i = 0; i <= 100; i++) {
      questions.insert('questions', {
        'id': 'question-$i',
        'type': 0,
        'content': 'Synthetic question',
        'standard_answer': 'A',
        'created_at': 1,
        'bank_name': 'bank-${i.toString().padLeft(3, '0')}',
      });
    }
    await questions.commit(noResult: true);
    await db.insert('bank_folders',
        {'bank_name': 'bank-100', 'folder_name': 'Synthetic folder'});
    for (final name in ['missing-bank', 'bank-100']) {
      await sqliteFacade.attachBank(projectId: space.projectId, bankName: name);
    }

    for (final (count, sizes) in [
      (0, <int>[]),
      (256, [256]),
      (257, [256, 1]),
    ]) {
      while (linked.length < count) {
        final i = linked.length;
        final id = 'linked-${(257 - i).toString().padLeft(3, '0')}';
        // The second batch supplies linked-257, a member of the newest group.
        final file = _file(id, i == 0 ? 4 : i % 5);
        await library.save(file);
        await sqliteFacade.attachFile(projectId: space.projectId, fileId: id);
        linked.add(file);
      }
      events.clear();
      final detail = (await sqliteFacade.getLearningSpace(space.projectId))!;
      expect(events, everyElement(isA<_SqlRead>()));
      final reads = events.cast<_SqlRead>().toList();
      final fileReads = reads.where((e) => e.sql.contains('library_files'));
      final boundIds =
          fileReads.map((e) => (e.arguments as List).cast<String>());
      expect(boundIds.map((ids) => ids.length), sizes);
      expect(boundIds.expand((ids) => ids),
          unorderedEquals(linked.map((file) => file.fileId)));
      for (final query in fileReads) {
        expect(query.sql, contains('file_id IN ('));
        final placeholders = '?'.allMatches(query.sql).length;
        expect(query.arguments, hasLength(placeholders));
        expect(query.result, hasLength(placeholders));
        final plan = await db.rawQuery('EXPLAIN QUERY PLAN ${query.sql}',
            (query.arguments as List).cast<Object?>());
        final steps = plan.map((row) => row['detail']).join('\n');
        expect(steps, contains('SEARCH library_files'));
        expect(steps, contains('file_id=?'));
      }
      final bankReads = reads.where((e) => e.sql.contains('FROM questions q'));
      expect(bankReads.map((e) => e.result!.length), [101, 1]);
      expect(detail.summary.bankCount, 2);
      expect(detail.banks.map((b) => (b.bankName, b.summary?.folderName)),
          [('bank-100', 'Synthetic folder'), ('missing-bank', null)]);
      expect(detail.banks.last.isMissing, isTrue);
      final expected = List.of(linked)
        ..sort((a, b) {
          final time = b.createdAt.compareTo(a.createdAt);
          return time != 0 ? time : a.fileId.compareTo(b.fileId);
        });
      expect(detail.summary.fileCount, count);
      expect(
          detail.files.map((f) =>
              (f.fileId, f.displayName, f.mimeType, f.sizeBytes, f.createdAt)),
          expected.map((f) =>
              (f.fileId, f.displayName, f.mimeType, f.sizeBytes, f.createdAt)));
      if (count == 257) {
        expect(boundIds.last, ['linked-257']);
        expect(detail.files.take(sizes.first).map((file) => file.fileId),
            contains('linked-257'));
      }
      expect(detail.files.clear, throwsUnsupportedError);
    }

    // Model an id whose file disappeared after the project relation was read.
    await db.execute('PRAGMA foreign_keys = OFF');
    try {
      await db.insert('project_files',
          {'project_id': space.projectId, 'file_id': 'unavailable'});
    } finally {
      await db.execute('PRAGMA foreign_keys = ON');
    }
    final detail = (await sqliteFacade.getLearningSpace(space.projectId))!;
    expect(detail.summary.fileCount, 258);
    expect(detail.files, hasLength(257));
    expect(detail.files.map((file) => file.fileId),
        isNot(contains('unavailable')));

    // The last linked id falls in batch two. Its failure rejects the detail.
    await db.update('library_files', {'storage_key': '../invalid'},
        where: 'file_id = ?', whereArgs: ['linked-257']);
    await expectLater(
        sqliteFacade.getLearningSpace(space.projectId), throwsFormatException);
  });

  test('batch file lookups check read admission before each SQL statement',
      () async {
    final reads = <_SqlRead>[];
    await _openObservedDatabase((event) {
      if (event is _SqlRead && event.sql.contains('library_files')) {
        reads.add(event);
      }
    });
    final library = LibraryFileRepository();
    final existing = _file('existing', 1);
    await library.save(existing);
    reads.clear();
    final found = await CurrentArtifactReadAdmission.run(
        () {}, () => library.findByIds(['existing', 'missing', 'existing']));
    expect(found, [existing]);
    expect(reads.single.arguments, ['existing', 'missing']);

    reads.clear();
    final revoked = StateError('Synthetic read revoked');
    final ids = List.generate(257, (i) => 'file-$i');
    await expectLater(
      CurrentArtifactReadAdmission.run(() {
        if (reads.isNotEmpty) throw revoked;
      }, () => library.findByIds(ids)),
      throwsA(same(revoked)),
    );
    expect(reads.single.arguments, hasLength(256));

    await DatabaseHelper.instance.close();
    await expectLater(
      CurrentArtifactReadAdmission.run(() {}, () => library.findByIds(ids)),
      throwsA(isA<DatabaseRuntimeException>().having(
          (e) => e.failure, 'failure', DatabaseRuntimeFailure.unavailable)),
    );
    expect(DatabaseHelper.instance.alreadyOpenDatabase, isNull);
  });

  test('projects aggregate counts and preserve dangling bank references',
      () async {
    final project = Project(
      projectId: 'project-a',
      displayName: '深度学习',
      createdAt: DateTime.utc(2026, 8, 9),
    );
    projects.projects[project.projectId] = project;
    files.values['file-a'] = _file('file-a', 1);
    projects.files[project.projectId] = <String>{'file-a'};
    projects.banks[project.projectId] = <String>{
      'existing-bank',
      'missing-bank',
    };

    final detail = await facade.getLearningSpace(project.projectId);

    expect(detail!.summary.fileCount, 1);
    expect(detail.summary.bankCount, 2);
    expect(
      detail.banks
          .singleWhere((bank) => bank.bankName == 'missing-bank')
          .isMissing,
      isTrue,
    );
  });

  test('Folder and Learning Space unclassified projections stay independent',
      () async {
    files.values['free-file'] = _file('free-file', 1);
    files.values['folder-only-file'] = _file('folder-only-file', 2);
    folders.values['folder-a'] = LibraryFolder(
      folderId: 'folder-a',
      displayName: '论文',
      createdAt: DateTime.utc(2026, 8, 9),
    );
    folders.memberships['folder-only-file'] = 'folder-a';

    final folderUnclassified = await facade.listLibraryFiles(
      view: FileLibraryView.unclassified,
    );
    final projectUnclassified = await facade.getUnclassifiedAssets();

    expect(
        folderUnclassified.map((file) => file.fileId), <String>['free-file']);
    expect(
      projectUnclassified.files.map((file) => file.fileId),
      <String>['folder-only-file', 'free-file'],
    );
    expect(projectUnclassified.banks.single.bankName, 'existing-bank');
  });

  test('Folder CRUD, move, detail, and delete project-independence', () async {
    files.values['file-a'] = _file('file-a', 1);
    final project = Project(
      projectId: 'project-a',
      displayName: '深度学习',
      createdAt: DateTime.utc(2026, 8, 9),
    );
    projects.projects[project.projectId] = project;
    projects.files[project.projectId] = <String>{'file-a'};

    final folder = await facade.createLibraryFolder('  论文  ');
    await facade.moveLibraryFileToFolder(
      fileId: 'file-a',
      folderId: folder.folderId,
    );
    final detail = await facade.getLibraryFileDetail('file-a');
    expect(detail!.folder!.displayName, '论文');
    expect(detail.relatedSpaces.single.projectId, project.projectId);

    await facade.deleteLibraryFolder(folder.folderId);
    expect((await facade.getLibraryFileDetail('file-a'))!.folder, isNull);
    expect(projects.files[project.projectId], contains('file-a'));
  });

  test('ingestion infers known MIME types and safely falls back', () async {
    await facade.ingestSelectedFile(
      externalPath: 'ephemeral-input',
      displayName: 'notes.md',
    );
    expect(ingestion.receivedMimeType, 'text/markdown');
    expect(
      U1WorkspaceFacade.mimeTypeForDisplayName('unknown.data'),
      'application/octet-stream',
    );
  });

  test('MCP projection describes capability without a running state', () {
    expect(facade.mcpProjection.state, McpCapabilityState.configuredAvailable);
    expect(facade.mcpProjection.transport, McpTransport.localStdio);
    expect(facade.mcpProjection.permission, McpPermission.readOnly);
    expect(facade.mcpProjection.toolNames, <String>['list_question_banks']);
  });

  test('formal LibraryFile deletion entry delegates to the application port',
      () async {
    const result = LibraryFileDeletionResult(
      fileId: 'file-a',
      projectReferenceCount: 1,
      conversationReferenceCount: 2,
      managedBytesCleanup: LibraryFileManagedBytesCleanup.deleted,
      parsedArtifactCleanup: LibraryFileParsedArtifactCleanup.notPresent,
    );
    deletion.result = result;

    expect(await facade.deleteLibraryFile('file-a'), same(result));
    expect(deletion.receivedFileId, 'file-a');
  });

  test('formal LibraryFile deletion fails closed when authority is absent',
      () async {
    final facadeWithoutDeletion = U1WorkspaceFacade(
      projectService: ProjectService(
        repository: projects,
        projectIdFactory: () => 'project-new',
      ),
      fileRepository: files,
      fileIngestion: ingestion,
      folderService: LibraryFolderService(
        repository: folders,
        folderIdFactory: () => 'folder-new',
      ),
      studyQueryService: StudyQueryService(
        questionQuery: _QuestionPort(const <QuestionBankSummary>[]),
        metricsQuery: _MetricsPort(),
      ),
      mcpProjection: facade.mcpProjection,
    );

    expect(
      () => facadeWithoutDeletion.deleteLibraryFile('file-a'),
      throwsA(
        isA<LibraryFileDeletionException>().having(
          (error) => error.failure,
          'failure',
          LibraryFileDeletionFailure.unavailable,
        ),
      ),
    );
  });

  group('OCR-UX ParsedArtifact Application lifecycle seam', () {
    test('no current artifact -> state none', () async {
      lifecycle.artifacts.clear();
      final status = await facade.getLibraryFileArtifactStatus('file-a');
      expect(status.status, LibraryFileArtifactStatus.none);
      expect(status.parserRoute, isNull);
      expect(status.revision, isNull);
    });

    test('valid current artifact -> state available', () async {
      lifecycle.artifacts['file-a'] = ParsedArtifactSnapshot(
        artifact: ParsedArtifact(
          fileId: 'file-a',
          artifactId: 'art-1',
          revision: 2,
          payloadSchemaVersion: 1,
        ),
        sourceDocument: SourceDocument(sourceId: 'art-1'),
        parserRoute: 'pdf_text',
      );
      final status = await facade.getLibraryFileArtifactStatus('file-a');
      expect(status.status, LibraryFileArtifactStatus.available);
      expect(status.parserRoute, 'pdf_text');
      expect(status.revision, 2);
      expect(status.document, lifecycle.artifacts['file-a']!.sourceDocument);
      expect(lifecycle.ensureCalls, isEmpty);
      lifecycle.currentError = const ParsedArtifactLifecycleException(
          ParsedArtifactLifecycleFailure.artifactCorrupt);
      final corrupt = await facade.getLibraryFileArtifactStatus('file-a');
      expect(corrupt.status, LibraryFileArtifactStatus.failed);
      expect(corrupt.document, isNull);
      expect(lifecycle.ensureCalls, isEmpty);
    });

    test('deterministic PDF parse success -> available, OCR never called',
        () async {
      files.values['file-a'] = _file('file-a', 1);
      final res = await facade.ensureLibraryFileParsed('file-a');
      expect(res.status, LibraryFileArtifactStatus.available);
      expect(res.parserRoute, 'pdf_text');
      expect(lifecycle.ensureCalls, hasLength(1));
      expect(
        lifecycle.ensureCalls.single.$2.routeSelection,
        ParsedArtifactRouteSelection.auto,
      );
    });

    test('PDF deterministic sourceUnavailable -> typed ocrRecommended',
        () async {
      files.values['pdf-file'] = _file('pdf-file', 1);
      lifecycle.ensureError = const ParsedArtifactLifecycleException(
        ParsedArtifactLifecycleFailure.sourceUnavailable,
      );
      final res = await facade.ensureLibraryFileParsed('pdf-file');
      expect(res.status, LibraryFileArtifactStatus.ocrRecommended);
    });

    test('non-PDF sourceUnavailable -> NOT ocrRecommended (state unavailable)',
        () async {
      files.values['txt-file'] = LibraryFile(
        fileId: 'txt-file',
        displayName: 'notes.txt',
        mimeType: 'text/plain',
        sizeBytes: 1,
        sha256: _sha,
        storageKey: 'library/txt-file',
        createdAt: DateTime.utc(2026, 8, 9),
      );
      lifecycle.ensureError = const ParsedArtifactLifecycleException(
        ParsedArtifactLifecycleFailure.sourceUnavailable,
      );
      final res = await facade.ensureLibraryFileParsed('txt-file');
      expect(res.status, LibraryFileArtifactStatus.unavailable);
      expect(res.status, isNot(LibraryFileArtifactStatus.ocrRecommended));
      expect(res.errorMessage, '文件内容当前不可读取。');
    });

    test('explicit OCR command uses ocrPdf route and publishes revision',
        () async {
      files.values['pdf-file'] = _file('pdf-file', 1);
      lifecycle.ensureError = null;
      final res = await facade.ensureLibraryFileOcrPdf('pdf-file');
      expect(res.status, LibraryFileArtifactStatus.available);
      expect(res.parserRoute, 'ocr_pdf');
      expect(res.revision, 1);
      expect(
        lifecycle.ensureCalls.last.$2.routeSelection,
        ParsedArtifactRouteSelection.ocrPdf,
      );
    });

    test('OCR temporarilyUnavailable -> bounded unavailable result', () async {
      files.values['pdf-file'] = _file('pdf-file', 1);
      lifecycle.ensureError = const ParsedArtifactLifecycleException(
        ParsedArtifactLifecycleFailure.temporarilyUnavailable,
      );
      final res = await facade.ensureLibraryFileOcrPdf('pdf-file');
      expect(res.status, LibraryFileArtifactStatus.unavailable);
      expect(
        res.errorMessage,
        '当前 OCR 服务不可用，请检查 OCR 引擎配置后重试。',
      );
    });

    test('artifactMissing does not break File Detail', () async {
      files.values['file-a'] = _file('file-a', 1);
      lifecycle.currentError = const ParsedArtifactLifecycleException(
        ParsedArtifactLifecycleFailure.artifactMissing,
      );
      final detail = await facade.getLibraryFileDetail('file-a');
      expect(detail, isNotNull);
      expect(detail!.file.fileId, 'file-a');
      final status = await facade.getLibraryFileArtifactStatus('file-a');
      expect(status.status, LibraryFileArtifactStatus.none);
    });

    test('artifactCorrupt maps safely without hiding file metadata', () async {
      files.values['file-a'] = _file('file-a', 1);
      lifecycle.currentError = const ParsedArtifactLifecycleException(
        ParsedArtifactLifecycleFailure.artifactCorrupt,
      );
      final detail = await facade.getLibraryFileDetail('file-a');
      expect(detail, isNotNull);
      expect(detail!.file.displayName, 'file-a.pdf');
      final status = await facade.getLibraryFileArtifactStatus('file-a');
      expect(status.status, LibraryFileArtifactStatus.failed);
      expect(status.errorMessage, '文件内容解析数据已损坏');
    });

    test('lifecycle null -> unavailable with fixed safe message', () async {
      final facadeWithoutLifecycle = U1WorkspaceFacade(
        projectService: ProjectService(
          repository: projects,
          projectIdFactory: () => 'project-new',
        ),
        fileRepository: files,
        fileIngestion: ingestion,
        folderService: LibraryFolderService(
          repository: folders,
          folderIdFactory: () => 'folder-new',
        ),
        studyQueryService: StudyQueryService(
          questionQuery: _QuestionPort(const <QuestionBankSummary>[]),
          metricsQuery: _MetricsPort(),
        ),
        parsedArtifactLifecycle: null,
        mcpProjection: McpWorkspaceProjection(
          state: McpCapabilityState.configuredAvailable,
          transport: McpTransport.localStdio,
          permission: McpPermission.readOnly,
          toolNames: const <String>['list_question_banks'],
        ),
      );
      final status =
          await facadeWithoutLifecycle.getLibraryFileArtifactStatus('file-a');
      expect(status.status, LibraryFileArtifactStatus.unavailable);
      expect(status.errorMessage, '解析服务未初始化');
    });

    test('temporarilyUnavailable -> unavailable with safe message', () async {
      files.values['file-a'] = _file('file-a', 1);
      lifecycle.currentError = const ParsedArtifactLifecycleException(
        ParsedArtifactLifecycleFailure.temporarilyUnavailable,
      );
      final status = await facade.getLibraryFileArtifactStatus('file-a');
      expect(status.status, LibraryFileArtifactStatus.unavailable);
      expect(status.errorMessage, '暂时无法读取解析状态，请稍后重试');
    });

    test(
        'fileNotFound and sourceUnavailable -> unavailable (not ocrRecommended)',
        () async {
      files.values['file-a'] = _file('file-a', 1);
      lifecycle.currentError = const ParsedArtifactLifecycleException(
        ParsedArtifactLifecycleFailure.sourceUnavailable,
      );
      final statusSource = await facade.getLibraryFileArtifactStatus('file-a');
      expect(statusSource.status, LibraryFileArtifactStatus.unavailable);
      expect(
          statusSource.status, isNot(LibraryFileArtifactStatus.ocrRecommended));
      expect(statusSource.errorMessage, '文件内容当前不可读取');

      lifecycle.currentError = const ParsedArtifactLifecycleException(
        ParsedArtifactLifecycleFailure.fileNotFound,
      );
      final statusNotFound =
          await facade.getLibraryFileArtifactStatus('file-a');
      expect(statusNotFound.status, LibraryFileArtifactStatus.unavailable);
      expect(statusNotFound.errorMessage, '文件内容当前不可读取');
    });

    test('payloadUnsupported -> failed with safe message', () async {
      files.values['file-a'] = _file('file-a', 1);
      lifecycle.currentError = const ParsedArtifactLifecycleException(
        ParsedArtifactLifecycleFailure.payloadUnsupported,
      );
      final status = await facade.getLibraryFileArtifactStatus('file-a');
      expect(status.status, LibraryFileArtifactStatus.failed);
      expect(status.errorMessage, '文件内容解析数据已损坏');
    });

    test('internalError and other typed failures -> failed with safe message',
        () async {
      files.values['file-a'] = _file('file-a', 1);
      for (final failure in <ParsedArtifactLifecycleFailure>[
        ParsedArtifactLifecycleFailure.internalError,
        ParsedArtifactLifecycleFailure.invalidRequest,
        ParsedArtifactLifecycleFailure.unsupportedRoute,
        ParsedArtifactLifecycleFailure.parseFailed,
        ParsedArtifactLifecycleFailure.publishConflict,
      ]) {
        lifecycle.currentError = ParsedArtifactLifecycleException(failure);
        final status = await facade.getLibraryFileArtifactStatus('file-a');
        expect(status.status, LibraryFileArtifactStatus.failed,
            reason: 'failure $failure should map to failed');
        expect(status.errorMessage, '暂时无法读取解析状态，请稍后重试');
      }
    });

    test(
        'unexpected exception -> failed with safe message, never leaks toString',
        () async {
      files.values['file-a'] = _file('file-a', 1);
      lifecycle.currentError = Exception('SECRET_DATABASE_LEAK');
      final status = await facade.getLibraryFileArtifactStatus('file-a');
      expect(status.status, LibraryFileArtifactStatus.failed);
      expect(status.errorMessage, '暂时无法读取解析状态，请稍后重试');
      expect(status.errorMessage, isNot(contains('SECRET_DATABASE_LEAK')));
    });

    test('status query failure never triggers ensureParsedArtifact or OCR',
        () async {
      files.values['file-a'] = _file('file-a', 1);
      lifecycle.currentError = const ParsedArtifactLifecycleException(
        ParsedArtifactLifecycleFailure.sourceUnavailable,
      );
      final status = await facade.getLibraryFileArtifactStatus('file-a');
      expect(status.status, LibraryFileArtifactStatus.unavailable);
      expect(lifecycle.ensureCalls, isEmpty);
    });

    test(
        'FileLibraryController.loadArtifactStatus unexpected throw maps to failed',
        () async {
      files.values['file-a'] = _file('file-a', 1);
      lifecycle.currentError = StateError('Unexpected crash in lifecycle');
      final controller = FileLibraryController(facade);
      await controller.loadArtifactStatus('file-a');
      expect(
          controller.artifactState?.status, LibraryFileArtifactStatus.failed);
      expect(controller.artifactState?.errorMessage, '暂时无法读取解析状态，请稍后重试');
    });

    test(
        'FileLibraryController.loadArtifactStatus artifactMissing maps to none',
        () async {
      files.values['file-a'] = _file('file-a', 1);
      lifecycle.currentError = const ParsedArtifactLifecycleException(
        ParsedArtifactLifecycleFailure.artifactMissing,
      );
      final controller = FileLibraryController(facade);
      await controller.loadArtifactStatus('file-a');
      expect(controller.artifactState?.status, LibraryFileArtifactStatus.none);
      expect(controller.artifactState?.errorMessage, isNull);
    });
  });
}
