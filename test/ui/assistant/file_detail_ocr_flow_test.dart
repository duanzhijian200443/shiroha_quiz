import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shiroha_quiz/application/file_library/file_library_ports.dart';
import 'package:shiroha_quiz/application/file_library/library_folder_repository.dart';
import 'package:shiroha_quiz/application/file_library/library_folder_service.dart';
import 'package:shiroha_quiz/application/parsed_artifacts/parsed_artifact_lifecycle.dart';
import 'package:shiroha_quiz/application/projects/project_repository.dart';
import 'package:shiroha_quiz/application/projects/project_service.dart';
import 'package:shiroha_quiz/application/study_query/study_query_dtos.dart';
import 'package:shiroha_quiz/application/study_query/study_query_ports.dart';
import 'package:shiroha_quiz/application/study_query/study_query_service.dart';
import 'package:shiroha_quiz/application/u1_workspace/u1_workspace_dtos.dart';
import 'package:shiroha_quiz/application/u1_workspace/u1_workspace_facade.dart';
import 'package:shiroha_quiz/domain/assets/library_file.dart';
import 'package:shiroha_quiz/domain/assets/library_folder.dart';
import 'package:shiroha_quiz/domain/assets/parsed_artifact.dart';
import 'package:shiroha_quiz/domain/projects/project.dart';
import 'package:shiroha_quiz/domain/source/source_document.dart';
import 'package:shiroha_quiz/ui/assistant/workspace_controller.dart';
import 'package:shiroha_quiz/ui/assistant/workspace_pages.dart';

import '../../support/in_memory_recent_library_files.dart';

const _sha = 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad';

LibraryFile _pdfFile(String id) => LibraryFile(
      fileId: id,
      displayName: '$id.pdf',
      mimeType: 'application/pdf',
      sizeBytes: 1024,
      sha256: _sha,
      storageKey: 'library/$id',
      createdAt: DateTime.utc(2026, 8, 14),
    );

final class _Files with InMemoryRecentLibraryFiles {
  final readGates = <String, Completer<void>>{};
  final Map<String, LibraryFile> values = <String, LibraryFile>{};

  @override
  Future<List<LibraryFile>> readFixtureFiles() async => values.values.toList();

  @override
  Future<LibraryFile?> findById(String fileId) async {
    await readGates[fileId]?.future;
    return values[fileId];
  }

  @override
  Future<void> save(LibraryFile file) async => values[file.fileId] = file;
}

final class _Ingestion implements FileIngestionPort {
  @override
  Future<LibraryFile> ingest({
    required String externalPath,
    required String displayName,
    String? mimeType,
  }) async {
    throw UnimplementedError();
  }
}

final class _Folders extends Fake implements LibraryFolderRepositoryPort {
  @override
  Future<List<LibraryFolder>> listFolders() async => const <LibraryFolder>[];

  @override
  Future<LibraryFolder?> findFolder(String folderId) async => null;

  @override
  Future<LibraryFolder?> getFolderForFile(String fileId) async => null;
}

final class _Projects extends Fake implements ProjectRepository {
  Project? project;
  final attached = <String>{};

  @override
  Future<List<Project>> listProjects() async =>
      [if (project case final space?) space];

  @override
  Future<List<ProjectWithCounts>> listProjectsWithCounts(
          {String? linkedFileId}) async =>
      [
        if (project case final space?
            when linkedFileId == null || attached.contains(linkedFileId))
          (project: space, fileCount: attached.length, bankCount: 0),
      ];

  @override
  Future<List<String>> listProjectFileIds(String projectId) async =>
      attached.toList();

  @override
  Future<List<String>> listProjectBankNames(String projectId) async => [];

  @override
  Future<List<String>> listProjectIdsForFile(String fileId) async =>
      [if (attached.contains(fileId)) project!.projectId];

  @override
  Future<void> attachFile(
      {required String projectId, required String fileId}) async {
    attached.add(fileId);
  }
}

final class _Questions extends Fake implements StudyQuestionQueryPort {
  @override
  Future<StudyPage<QuestionBankSummary>> listStudyQuestionBanks({
    required int nowUnixSeconds,
    required int limit,
    String? afterBankName,
  }) async {
    return const StudyPage<QuestionBankSummary>(
      items: <QuestionBankSummary>[],
      hasMore: false,
    );
  }
}

final class _Metrics extends Fake implements StudyMetricsQueryPort {}

final class _RecordingLifecycle implements ParsedArtifactLifecyclePort {
  final Map<String, ParsedArtifactSnapshot> artifacts =
      <String, ParsedArtifactSnapshot>{};
  final statusGates = <String, Completer<void>>{};
  int autoCalls = 0;
  int ocrCalls = 0;
  int ensureCalls = 0;
  bool corrupt = false;
  final reparseRevisions = <int>[];
  Completer<void>? ensureGate;
  Object? deterministicError;
  Object? ocrError;

  @override
  Future<ParsedArtifactSnapshot> getCurrentArtifact(String fileId) async {
    await statusGates[fileId]?.future;
    final artifact = artifacts[fileId];
    if (artifact == null) {
      throw const ParsedArtifactLifecycleException(
        ParsedArtifactLifecycleFailure.artifactMissing,
      );
    }
    if (corrupt) {
      throw ParsedArtifactLifecycleException(
        ParsedArtifactLifecycleFailure.artifactCorrupt,
        observedRevision: artifact.artifact.revision,
      );
    }
    return artifact;
  }

  @override
  Future<ParsedArtifactEnsureResult> ensureParsedArtifact({
    required String fileId,
    required ParsedArtifactParseOptions options,
  }) async {
    ensureCalls++;
    if (artifacts.containsKey(fileId)) {
      return ParsedArtifactEnsureResult(
        outcome: ParsedArtifactLifecycleOutcome.cacheHit,
        snapshot: await getCurrentArtifact(fileId),
      );
    }
    return _generate(fileId, options, 1);
  }

  @override
  Future<ParsedArtifactEnsureResult> reparseArtifact({
    required String fileId,
    required ParsedArtifactParseOptions options,
    required int expectedRevision,
  }) async {
    reparseRevisions.add(expectedRevision);
    if (artifacts[fileId]?.artifact.revision != expectedRevision) {
      throw const ParsedArtifactLifecycleException(
          ParsedArtifactLifecycleFailure.publishConflict);
    }
    return _generate(fileId, options, expectedRevision + 1);
  }

  Future<ParsedArtifactEnsureResult> _generate(
      String fileId, ParsedArtifactParseOptions options, int revision) async {
    if (ensureGate != null) await ensureGate!.future;
    final ocr = options.routeSelection == ParsedArtifactRouteSelection.ocrPdf;
    if (ocr) {
      ocrCalls++;
      if (ocrError != null) throw ocrError!;
    } else {
      autoCalls++;
      if (deterministicError != null) throw deterministicError!;
    }
    final created = seed(fileId, revision, route: ocr ? 'ocr_pdf' : 'pdf_text');
    corrupt = false;
    return ParsedArtifactEnsureResult(
      outcome: ParsedArtifactLifecycleOutcome.published,
      snapshot: created,
    );
  }

  ParsedArtifactSnapshot seed(String fileId, int revision,
      {String route = 'pdf_text'}) {
    final id = 'art-$fileId-$revision';
    return artifacts[fileId] = ParsedArtifactSnapshot(
      artifact: ParsedArtifact(
          fileId: fileId,
          artifactId: id,
          revision: revision,
          payloadSchemaVersion: 1),
      sourceDocument: SourceDocument(sourceId: id),
      parserRoute: route,
    );
  }

  @override
  Future<void> removeCurrentArtifact({
    required String fileId,
    required int expectedRevision,
  }) async {
    artifacts.remove(fileId);
  }
}

void main() {
  late _Files files;
  late _Projects projects;
  late _RecordingLifecycle lifecycle;
  late U1WorkspaceFacade facade;
  late FileLibraryController controller;

  setUp(() {
    files = _Files();
    projects = _Projects();
    lifecycle = _RecordingLifecycle();
    facade = U1WorkspaceFacade(
      projectService: ProjectService(
        repository: projects,
        projectIdFactory: () => 'proj',
      ),
      fileRepository: files,
      fileIngestion: _Ingestion(),
      folderService: LibraryFolderService(
        repository: _Folders(),
        folderIdFactory: () => 'fld',
      ),
      studyQueryService: StudyQueryService(
        questionQuery: _Questions(),
        metricsQuery: _Metrics(),
      ),
      parsedArtifactLifecycle: lifecycle,
      mcpProjection: McpWorkspaceProjection(
        state: McpCapabilityState.configuredAvailable,
        transport: McpTransport.localStdio,
        permission: McpPermission.readOnly,
        toolNames: const <String>[],
      ),
    );
    controller = FileLibraryController(facade);
  });

  Widget buildApp(String fileId) {
    return MaterialApp(
      home: FileLibraryWorkspace(controller: controller),
    );
  }

  testWidgets('File Detail shows “解析内容” button and starts command once',
      (tester) async {
    files.values['scan'] = _pdfFile('scan');
    await controller.load();
    await tester.pumpWidget(buildApp('scan'));
    await tester.pumpAndSettle();

    // Tap file to navigate to detail
    await tester.tap(find.byKey(const ValueKey<String>('u1-ux01-file-scan')));
    await tester.pumpAndSettle();

    expect(find.text('内容解析'), findsOneWidget);
    expect(find.text('尚未解析文件内容'), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('file-detail-parse-button')),
      findsOneWidget,
    );

    // Tap "解析内容"
    await tester
        .tap(find.byKey(const ValueKey<String>('file-detail-parse-button')));
    await tester.pumpAndSettle();

    expect(lifecycle.autoCalls, 1);
    expect(lifecycle.ocrCalls, 0);
    expect(find.text('内容已解析'), findsOneWidget);
    expect(find.textContaining('PDF 文本'), findsOneWidget);
  });

  Future<void> openExisting(WidgetTester tester, {bool corrupt = false}) async {
    files.values['scan'] = _pdfFile('scan');
    lifecycle.seed('scan', 7);
    lifecycle.corrupt = corrupt;
    await controller.load();
    await tester.pumpWidget(buildApp('scan'));
    await tester.tap(find.byKey(const ValueKey<String>('u1-ux01-file-scan')));
    await tester.pumpAndSettle();
    expect(lifecycle.ensureCalls, 0);
    expect(lifecycle.reparseRevisions, isEmpty);
    expect(lifecycle.ocrCalls, 0);
  }

  Future<void> tapLabel(WidgetTester tester, String label) async {
    final target = find.text(label);
    await tester.ensureVisible(target);
    await tester.pumpAndSettle();
    await tester.tap(target.hitTestable());
    await tester.pumpAndSettle();
  }

  testWidgets('corrupt generation is repaired using the observed revision',
      (tester) async {
    await openExisting(tester, corrupt: true);
    expect(find.text('文件内容解析数据已损坏'), findsOneWidget);
    expect(find.text('查看已解析正文'), findsNothing);
    await tapLabel(tester, '重新解析');
    expect(lifecycle.reparseRevisions, [7]);
    expect(lifecycle.ensureCalls, 0);
    expect(lifecycle.ocrCalls, 0);
    expect(find.textContaining('revision 8'), findsOneWidget);
    expect(find.text('查看已解析正文'), findsOneWidget);
  });

  testWidgets('healthy reparse failure keeps the readable current generation',
      (tester) async {
    await openExisting(tester);
    final old = lifecycle.artifacts['scan'];
    lifecycle.deterministicError = const ParsedArtifactLifecycleException(
        ParsedArtifactLifecycleFailure.parseFailed);
    await tapLabel(tester, '重新解析');
    expect(lifecycle.reparseRevisions, [7]);
    expect(lifecycle.artifacts['scan'], same(old));
    expect(find.text('文件解析失败，请稍后重试。'), findsOneWidget);
    expect(find.text('查看已解析正文'), findsOneWidget);
    expect(find.textContaining('revision 7'), findsOneWidget);

    lifecycle.deterministicError = null;
    await tapLabel(tester, '重新解析');
    expect(lifecycle.reparseRevisions, [7, 7]);
    expect(lifecycle.ensureCalls, 0);
    expect(find.textContaining('revision 8'), findsOneWidget);
  });

  for (final slowRead in ['metadata', 'artifact']) {
    testWidgets(
        'late $slowRead selection cannot cover a newer file or add a route',
        (tester) async {
      files.values['slow'] = _pdfFile('slow');
      files.values['fast'] = _pdfFile('fast');
      final gate = Completer<void>();
      (slowRead == 'metadata'
          ? files.readGates
          : lifecycle.statusGates)['slow'] = gate;

      await controller.load();
      await tester.pumpWidget(buildApp('slow'));
      await tester.tap(find.byKey(const ValueKey('u1-ux01-file-slow')));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('u1-ux01-file-fast')));
      await tester.pumpAndSettle();
      expect(find.text('文件详情'), findsOneWidget);
      expect(find.text('fast.pdf'), findsOneWidget);

      gate.complete();
      await tester.pumpAndSettle();
      expect(find.text('fast.pdf'), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('u1-ux01-file-slow')), findsOneWidget);
      expect(find.text('文件详情'), findsNothing);
    });
  }

  testWidgets('an old file parse cannot offer OCR on the new detail',
      (tester) async {
    files.values['slow'] = _pdfFile('slow');
    files.values['fast'] = _pdfFile('fast');
    lifecycle.deterministicError = const ParsedArtifactLifecycleException(
      ParsedArtifactLifecycleFailure.sourceUnavailable,
    );
    final gate = lifecycle.ensureGate = Completer<void>();
    await controller.load();
    await tester.pumpWidget(buildApp('slow'));
    await tester.tap(find.byKey(const ValueKey('u1-ux01-file-slow')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('file-detail-parse-button')));
    await tester.pump();
    expect(controller.isArtifactBusy, isTrue);
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('u1-ux01-file-fast')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(
        find.descendant(
            of: find.widgetWithText(ListTile, '名称'),
            matching: find.text('fast.pdf')),
        findsOneWidget);
    gate.complete();
    await tester.pumpAndSettle();
    expect(controller.artifactActionFailure, isNull);
    expect(find.text('尚未解析文件内容'), findsOneWidget);
    expect(find.text('使用 OCR 识别'), findsNothing);
    expect(find.byType(AlertDialog), findsNothing);
    expect(lifecycle.ocrCalls, 0);
  });

  Future<Completer<void>> startPendingScan(WidgetTester tester,
      {bool published = true, bool recommendsOcr = false}) async {
    await tester.binding.setSurfaceSize(const Size(1100, 1000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    if (published) lifecycle.seed('scan', 7);
    if (recommendsOcr) {
      lifecycle.deterministicError = const ParsedArtifactLifecycleException(
          ParsedArtifactLifecycleFailure.sourceUnavailable);
    }
    final gate = lifecycle.ensureGate = Completer<void>();
    files.values['scan'] = _pdfFile('scan');
    await controller.load();
    await tester.pumpWidget(buildApp('scan'));
    await tester.tap(find.byKey(const ValueKey('u1-ux01-file-scan')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('file-detail-parse-button')));
    await tester.pump();
    expect(controller.isArtifactBusy, isTrue);
    return gate;
  }

  for (final operation in ['first parse', 'reparse', 'old recommendation']) {
    testWidgets(
        'reopening the same file during $operation observes the current generation',
        (tester) async {
      final first = operation == 'first parse';
      final recommends = operation == 'old recommendation';
      final gate = await startPendingScan(tester,
          published: !first, recommendsOcr: recommends);
      await tester.pageBack();
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('u1-ux01-file-scan')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(first ? find.text('尚未解析文件内容') : find.textContaining('revision 7'),
          findsOneWidget);

      gate.complete();
      await tester.pumpAndSettle();
      expect(lifecycle.ocrCalls, 0);
      expect(controller.artifactActionFailure, isNull);
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.text('使用 OCR 识别'), findsNothing);
      expect(find.text('查看已解析正文'), findsOneWidget);
      if (recommends) {
        expect(find.textContaining('revision 7'), findsOneWidget);
      } else {
        final committed = first ? 1 : 8;
        expect(find.textContaining('revision $committed'), findsOneWidget);
        await tapLabel(tester, '重新解析');
        expect(lifecycle.reparseRevisions, first ? [1] : [7, 8]);
        expect(
            find.textContaining('revision ${committed + 1}'), findsOneWidget);
      }
    });
  }

  testWidgets('popping the detail suppresses OCR during the exit animation',
      (tester) async {
    final gate = await startPendingScan(tester, recommendsOcr: true);
    final detailContext =
        tester.element(find.byKey(const ValueKey('file-detail-parse-button')));
    final detailRoute = ModalRoute.of(detailContext)!;
    await tester.tap(find.byType(BackButton));
    await tester.pump();
    expect(detailContext.mounted, isTrue);
    expect(detailRoute.isCurrent, isFalse);
    gate.complete();
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('u1-ux01-file-scan')), findsOneWidget);
    expect(find.byType(AlertDialog), findsNothing);
    expect(lifecycle.ocrCalls, 0);
  });

  testWidgets(
      'covering detail with its body keeps the recommendation on detail',
      (tester) async {
    final gate = await startPendingScan(tester, recommendsOcr: true);
    await tester.tap(find.byKey(const ValueKey('file-detail-read-body')));
    await tester.pumpAndSettle();
    expect(find.text('已解析正文'), findsOneWidget);
    gate.complete();
    await tester.pumpAndSettle();
    expect(find.text('已解析正文'), findsOneWidget);
    expect(find.byType(AlertDialog), findsNothing);
    expect(lifecycle.ocrCalls, 0);

    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    await tapLabel(tester, '使用 OCR 识别');
    await tapLabel(tester, '使用 OCR');
    expect(lifecycle.ocrCalls, 1);
    expect(lifecycle.reparseRevisions, [7, 7]);
  });

  for (final changed in ['route', 'selection']) {
    testWidgets('accepted dialog cannot start OCR after its $changed changes',
        (tester) async {
      final gate = await startPendingScan(tester, recommendsOcr: true);
      gate.complete();
      await tester.pumpAndSettle();
      final button = find.byKey(const ValueKey('ocr-dialog-confirm'));
      if (changed == 'route') {
        final navigator = Navigator.of(tester.element(button));
        // Navigation and the dialog result can arrive in the same event turn.
        tester.widget<FilledButton>(button).onPressed!();
        unawaited(navigator.push(MaterialPageRoute<void>(
            builder: (_) => const Scaffold(body: Text('覆盖详情的页面')))));
        await tester.pumpAndSettle();
        expect(find.text('覆盖详情的页面'), findsOneWidget);
      } else {
        await controller.select('scan');
        await tester.tap(button);
        await tester.pumpAndSettle();
        expect(find.textContaining('revision 7'), findsOneWidget);
      }
      expect(lifecycle.ocrCalls, 0);
      expect(lifecycle.reparseRevisions, [7]);
    });
  }

  for (final operation in [
    'first parse',
    'reparse',
    'OCR recommendation',
    'confirmed OCR'
  ]) {
    testWidgets('file relation refresh preserves running $operation',
        (tester) async {
      await tester.binding.setSurfaceSize(const Size(1100, 1100));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      projects.project = Project(
          projectId: 'proj',
          displayName: '测试空间',
          createdAt: DateTime.utc(2025));
      final firstParse = operation == 'first parse';
      final recommendsOcr = operation == 'OCR recommendation';
      final confirmedOcr = operation == 'confirmed OCR';
      if (!firstParse) lifecycle.seed('scan', 7);
      if (recommendsOcr || confirmedOcr) {
        lifecycle.deterministicError = const ParsedArtifactLifecycleException(
            ParsedArtifactLifecycleFailure.sourceUnavailable);
      }
      files.values['scan'] = _pdfFile('scan');
      await controller.load();
      await tester.pumpWidget(buildApp('scan'));
      await tester.tap(find.byKey(const ValueKey('u1-ux01-file-scan')));
      await tester.pumpAndSettle();

      final gate = Completer<void>();
      if (confirmedOcr) {
        await tapLabel(tester, '重新解析');
        expect(lifecycle.ocrCalls, 0);
        lifecycle.ensureGate = gate;
        await tester.tap(find.byKey(const ValueKey('ocr-dialog-confirm')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
      } else {
        lifecycle.ensureGate = gate;
        await tester
            .tap(find.byKey(const ValueKey('file-detail-parse-button')));
        await tester.pump();
      }
      expect(controller.isArtifactBusy, isTrue);
      final toggle = find.byKey(const ValueKey('u1-file-space-proj'));
      await tester.tap(toggle);
      await tester.pump();
      expect(projects.attached, contains('scan'));
      expect(tester.widget<SwitchListTile>(toggle).value, isTrue);
      gate.complete();
      await tester.pumpAndSettle();

      expect(lifecycle.ensureCalls, firstParse ? 1 : 0);
      expect(
          lifecycle.reparseRevisions,
          firstParse
              ? []
              : confirmedOcr
                  ? [7, 7]
                  : [7]);
      expect(lifecycle.ocrCalls, confirmedOcr ? 1 : 0);
      if (recommendsOcr) {
        await tapLabel(tester, '取消');
        expect(find.text('使用 OCR 识别'), findsOneWidget);
        expect(find.textContaining('revision 7'), findsOneWidget);
      } else {
        expect(find.text('查看已解析正文'), findsOneWidget);
        expect(find.textContaining(firstParse ? 'revision 1' : 'revision 8'),
            findsOneWidget);
      }
    });
  }

  testWidgets('explicit OCR confirmation replaces a corrupt PDF generation',
      (tester) async {
    await openExisting(tester, corrupt: true);
    lifecycle.deterministicError = const ParsedArtifactLifecycleException(
        ParsedArtifactLifecycleFailure.sourceUnavailable);
    await tapLabel(tester, '重新解析');
    expect(lifecycle.ocrCalls, 0);
    await tapLabel(tester, '使用 OCR');
    expect(lifecycle.ocrCalls, 1);
    expect(lifecycle.ensureCalls, 0);
    expect(lifecycle.reparseRevisions, [7, 7]);
    expect(find.text('内容已通过 OCR 解析'), findsOneWidget);
    expect(find.textContaining('revision 8'), findsOneWidget);
  });

  testWidgets('OCR reparse confirmation keeps the originally observed revision',
      (tester) async {
    await openExisting(tester, corrupt: true);
    lifecycle.deterministicError = const ParsedArtifactLifecycleException(
        ParsedArtifactLifecycleFailure.sourceUnavailable);
    await tapLabel(tester, '重新解析');
    await tapLabel(tester, '取消');
    expect(lifecycle.ocrCalls, 0);
    expect(lifecycle.reparseRevisions, [7]);
    await tapLabel(tester, '使用 OCR 识别');
    lifecycle.seed('scan', 8);
    lifecycle.corrupt = false;
    await tapLabel(tester, '使用 OCR');
    expect(lifecycle.reparseRevisions, [7, 7]);
    expect(lifecycle.ensureCalls, 0);
    expect(lifecycle.ocrCalls, 0);
    expect(find.text('解析版本已更改，请刷新后再操作。'), findsOneWidget);
    expect(find.text('重新解析'), findsNothing);
    await tapLabel(tester, '刷新解析状态');
    expect(find.textContaining('revision 8'), findsOneWidget);
    expect(lifecycle.reparseRevisions, [7, 7]);
  });

  testWidgets('duplicate tap while busy triggers one command only',
      (tester) async {
    files.values['scan'] = _pdfFile('scan');
    lifecycle.ensureGate = Completer<void>();
    await controller.load();
    await tester.pumpWidget(buildApp('scan'));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey<String>('u1-ux01-file-scan')));
    await tester.pumpAndSettle();

    // Tap "解析内容"
    await tester
        .tap(find.byKey(const ValueKey<String>('file-detail-parse-button')));
    await tester.pump();

    // Progress indicator visible
    expect(
      find.byKey(const ValueKey<String>('artifact-progress-indicator')),
      findsOneWidget,
    );

    // Button should be disabled or ignore clicks while busy
    controller.parseFile('scan',
        expectedRevision: null); // Duplicate programmatic / rapid tap
    expect(lifecycle.autoCalls, 0); // Still blocked on gate

    // Release gate
    lifecycle.ensureGate!.complete();
    await tester.pumpAndSettle();

    expect(lifecycle.autoCalls, 1);
    expect(find.text('内容已解析'), findsOneWidget);
  });

  testWidgets('deterministic success -> no OCR confirmation dialog',
      (tester) async {
    files.values['scan'] = _pdfFile('scan');
    await controller.load();
    await tester.pumpWidget(buildApp('scan'));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey<String>('u1-ux01-file-scan')));
    await tester.pumpAndSettle();

    await tester
        .tap(find.byKey(const ValueKey<String>('file-detail-parse-button')));
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey<String>('ocr-confirmation-dialog')),
      findsNothing,
    );
    expect(lifecycle.ocrCalls, 0);
  });

  testWidgets(
      'PDF sourceUnavailable shows confirmation dialog with required notice and cancel makes zero OCR call',
      (tester) async {
    files.values['scan'] = _pdfFile('scan');
    lifecycle.deterministicError = const ParsedArtifactLifecycleException(
      ParsedArtifactLifecycleFailure.sourceUnavailable,
    );
    await controller.load();
    await tester.pumpWidget(buildApp('scan'));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey<String>('u1-ux01-file-scan')));
    await tester.pumpAndSettle();

    await tester
        .tap(find.byKey(const ValueKey<String>('file-detail-parse-button')));
    await tester.pumpAndSettle();

    // Dialog appears
    expect(
      find.byKey(const ValueKey<String>('ocr-confirmation-dialog')),
      findsOneWidget,
    );
    expect(find.text('未检测到可提取文本'), findsOneWidget);
    expect(
      find.textContaining('这个 PDF 可能是扫描版'),
      findsOneWidget,
    );
    expect(
      find.textContaining('发送到当前配置的 OCR 服务'),
      findsOneWidget,
    );
    expect(
      find.textContaining('不会自动生成或修改题目'),
      findsOneWidget,
    );

    // Cancel
    await tester.tap(find.byKey(const ValueKey<String>('ocr-dialog-cancel')));
    await tester.pumpAndSettle();

    expect(lifecycle.ocrCalls, 0);
    expect(
      find.text('未检测到可提取文本，可能是扫描版 PDF。'),
      findsOneWidget,
    );
  });

  testWidgets(
      'PDF sourceUnavailable confirm triggers explicit OCR and shows “内容已通过 OCR 解析”',
      (tester) async {
    files.values['scan'] = _pdfFile('scan');
    lifecycle.deterministicError = const ParsedArtifactLifecycleException(
      ParsedArtifactLifecycleFailure.sourceUnavailable,
    );
    await controller.load();
    await tester.pumpWidget(buildApp('scan'));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey<String>('u1-ux01-file-scan')));
    await tester.pumpAndSettle();

    await tester
        .tap(find.byKey(const ValueKey<String>('file-detail-parse-button')));
    await tester.pumpAndSettle();

    // Confirm OCR
    await tester.tap(find.byKey(const ValueKey<String>('ocr-dialog-confirm')));
    await tester.pumpAndSettle();

    expect(lifecycle.ocrCalls, 1);
    expect(find.text('内容已通过 OCR 解析'), findsOneWidget);
    expect(find.textContaining('OCR (PDF)'), findsOneWidget);
    expect(find.textContaining('revision 1'), findsOneWidget);
  });

  testWidgets('OCR temporarilyUnavailable shows bounded safe error message',
      (tester) async {
    files.values['scan'] = _pdfFile('scan');
    lifecycle.deterministicError = const ParsedArtifactLifecycleException(
      ParsedArtifactLifecycleFailure.sourceUnavailable,
    );
    lifecycle.ocrError = const ParsedArtifactLifecycleException(
      ParsedArtifactLifecycleFailure.temporarilyUnavailable,
    );
    await controller.load();
    await tester.pumpWidget(buildApp('scan'));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey<String>('u1-ux01-file-scan')));
    await tester.pumpAndSettle();

    await tester
        .tap(find.byKey(const ValueKey<String>('file-detail-parse-button')));
    await tester.pumpAndSettle();

    // Confirm OCR
    await tester.tap(find.byKey(const ValueKey<String>('ocr-dialog-confirm')));
    await tester.pumpAndSettle();

    expect(lifecycle.ocrCalls, 1);
    expect(
      find.text('当前 OCR 服务不可用，请检查 OCR 引擎配置后重试。'),
      findsOneWidget,
    );
  });
}
