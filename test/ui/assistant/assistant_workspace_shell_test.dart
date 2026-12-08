import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import '../generated_question/generated_ui_test_support.dart';
import 'package:shiroha_quiz/application/agent/agent_config.dart';
import 'package:shiroha_quiz/application/agent/agent_config_service.dart';
import 'package:shiroha_quiz/application/agent/agent_provider.dart';
import 'package:shiroha_quiz/application/agent/agent_turn.dart';
import 'package:shiroha_quiz/application/appearance/appearance_settings_service.dart';
import 'package:shiroha_quiz/application/exam/exam_mutation_command.dart';
import 'package:shiroha_quiz/application/profile/profile_study_stats_query.dart';
import 'package:shiroha_quiz/application/conversations/conversation_repository.dart';
import 'package:shiroha_quiz/application/conversations/conversation_service.dart';
import 'package:shiroha_quiz/application/file_library/file_library_ports.dart';
import 'package:shiroha_quiz/application/file_library/library_file_deletion.dart';
import 'package:shiroha_quiz/application/file_library/library_folder_repository.dart';
import 'package:shiroha_quiz/application/file_library/library_folder_service.dart';
import 'package:shiroha_quiz/application/projects/project_repository.dart';
import 'package:shiroha_quiz/application/projects/project_service.dart';
import 'package:shiroha_quiz/application/study_query/study_query_dtos.dart';
import 'package:shiroha_quiz/application/study_query/study_query_ports.dart';
import 'package:shiroha_quiz/application/study_query/study_query_service.dart';
import 'package:shiroha_quiz/application/u1_workspace/u1_workspace_dtos.dart';
import 'package:shiroha_quiz/application/u1_workspace/u1_workspace_facade.dart';
import 'package:shiroha_quiz/application/safe_write/agent_write_persistence.dart';
import 'package:shiroha_quiz/application/safe_write/agent_write_proposal.dart';
import 'package:shiroha_quiz/application/safe_write/agent_write_proposal_service.dart';
import 'package:shiroha_quiz/domain/content/content_node.dart';
import 'package:shiroha_quiz/domain/content/rich_content.dart';
import 'package:shiroha_quiz/domain/assets/library_file.dart';
import 'package:shiroha_quiz/domain/assets/library_folder.dart';
import 'package:shiroha_quiz/domain/conversations/conversation.dart';
import 'package:shiroha_quiz/domain/conversations/conversation_message.dart';
import 'package:shiroha_quiz/domain/projects/project.dart';
import 'package:shiroha_quiz/domain/question/question_draft_v2.dart';
import 'package:shiroha_quiz/core/database/database_helper.dart';
import 'package:shiroha_quiz/data/repositories/conversation_repository.dart';
import 'package:shiroha_quiz/data/repositories/library_file_repository.dart';
import 'package:shiroha_quiz/data/repositories/question_repository.dart';
import 'package:shiroha_quiz/ui/assistant/assistant_screen.dart';
import 'package:shiroha_quiz/ui/assistant/assistant_content_renderer.dart';
import 'package:shiroha_quiz/ui/assistant/assistant_workspace_shell.dart';
import 'package:shiroha_quiz/ui/assistant/conversation_controller.dart';
import 'package:shiroha_quiz/ui/assistant/global_sidebar.dart';
import 'package:shiroha_quiz/ui/assistant/learning_spaces_screen.dart';
import 'package:shiroha_quiz/ui/assistant/workspace_controller.dart'
    show FileLibraryController, LearningSpacesController, workspaceSafeError;
import 'package:shiroha_quiz/ui/assistant/workspace_pages.dart';
import 'package:shiroha_quiz/ui/theme/app_theme.dart';
import 'package:shiroha_quiz/ui/pages/question_list_screen.dart';
import 'package:shiroha_quiz/ui/pages/main_screen.dart';

import '../../support/activity_widget_dependencies.dart';
import '../../support/fixture_project_summaries.dart';
import '../../support/in_memory_agent_profiles.dart';
import '../../support/in_memory_recent_library_files.dart';

const _sha = 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad';

final class _AgentConfigStore implements AgentConfigStorePort {
  Completer<void>? readGate;
  String? encoded = const AgentConfigCodec().encode(
    AgentConfig(
      providerKind: AgentProviderKind.deepSeekResponses,
      mainProfileId: 'profile-test',
    ),
  );

  @override
  Future<String?> readAgentConfig() async {
    if (readGate != null) await readGate!.future;
    return encoded;
  }

  @override
  Future<void> writeAgentConfig(String encodedConfig) async {
    encoded = encodedConfig;
  }
}

final class _AgentProfiles with InMemoryAgentProfiles {
  @override
  List<AgentProfileSummary> get profiles => <AgentProfileSummary>[
        AgentProfileSummary(
          profileId: 'profile-test',
          displayName: 'Test model',
          modelName: 'deepseek-v4-flash',
        ),
      ];
}

AgentSettingsService _agentSettingsService() => AgentSettingsService(
      configStore: _AgentConfigStore(),
      profileCatalog: _AgentProfiles(),
    );

AgentTurnSession _failedAgentTurn({
  required String conversationId,
  required String userMessageId,
}) {
  return AgentTurnSession(
    events: const Stream<AgentTurnEvent>.empty(),
    result: Future<AgentTurnResult>.value(
      const AgentTurnFailed(AgentTurnFailure.temporarilyUnavailable),
    ),
    cancel: () {},
  );
}

final class _UiTurnHarness {
  final StreamController<AgentTurnEvent> events =
      StreamController<AgentTurnEvent>.broadcast();
  final Completer<AgentTurnResult> result = Completer<AgentTurnResult>();
  bool cancelled = false;

  late final AgentTurnSession session = AgentTurnSession(
    events: events.stream,
    result: result.future,
    cancel: _cancel,
  );

  AgentTurnSession start({
    required String conversationId,
    required String userMessageId,
  }) =>
      session;

  void complete(AgentTurnResult terminal) {
    if (result.isCompleted) return;
    result.complete(terminal);
    if (!events.isClosed) unawaited(events.close());
  }

  void _cancel() {
    cancelled = true;
    complete(const AgentTurnFailed(AgentTurnFailure.cancelled));
  }
}

final class _EmptyConversations extends Fake
    implements ConversationRepositoryPort {
  @override
  Future<List<ConversationFileRef>> listAttachableFiles(
          {required int limit}) async =>
      const <ConversationFileRef>[];

  @override
  Future<List<Conversation>> listRecentConversations(
          {required int limit}) async =>
      const <Conversation>[];
}

final class _MemoryConversations extends Fake
    implements ConversationRepositoryPort {
  bool failListReads = false;
  int recentReads = 0;
  int fileReads = 0;
  FutureOr<ConversationThreadSlice>? olderPage;
  _PendingRead<void>? nextThreadRead;
  _PendingRead<void>? nextRecentRead;
  _PendingRead<List<ConversationFileRef>>? nextFileRead;

  @override
  Future<ConversationThreadSlice> loadConversation({
    required String conversationId,
    required int limit,
    int? beforeSequence,
  }) async {
    if (beforeSequence == null && nextThreadRead != null) {
      final pending = nextThreadRead!;
      nextThreadRead = null;
      await pending.read();
    }
    if (olderPage case final page?) return page;
    return ConversationThreadSlice(
      conversation: conversations
          .singleWhere((row) => row.conversationId == conversationId),
      messages: messages
          .where((row) => row.conversationId == conversationId)
          .toList(),
      files: const [],
      hasMoreBefore: false,
      nextBeforeSequence: null,
    );
  }

  final List<Conversation> conversations = <Conversation>[];
  final List<ConversationMessage> messages = <ConversationMessage>[];
  final List<ConversationFileRef> candidates = <ConversationFileRef>[
    const ConversationFileRef(
      fileId: 'file-notes',
      displayName: 'notes.md',
      mimeType: 'text/markdown',
      sizeBytes: 12,
    ),
  ];

  @override
  Future<ConversationThreadSlice> createWithFirstMessage({
    required Conversation conversation,
    required ConversationMessage firstMessage,
    required List<String> fileIds,
    required DateTime attachedAt,
  }) async {
    conversations.add(conversation);
    messages.add(firstMessage);
    return ConversationThreadSlice(
      conversation: conversation,
      messages: <ConversationMessage>[firstMessage],
      files: candidates
          .where((file) => fileIds.contains(file.fileId))
          .toList(growable: false),
      hasMoreBefore: false,
      nextBeforeSequence: null,
    );
  }

  @override
  Future<List<ConversationFileRef>> listAttachableFiles(
      {required int limit}) async {
    fileReads++;
    final pending = nextFileRead;
    nextFileRead = null;
    if (pending != null) return pending.read();
    return candidates.take(limit).toList(growable: false);
  }

  @override
  Future<AppendMessageResult> appendMessage({
    required String conversationId,
    required String messageId,
    required ConversationMessageRole role,
    required String content,
    required DateTime createdAt,
  }) async {
    final index =
        conversations.indexWhere((row) => row.conversationId == conversationId);
    final updated = conversations[index].withUpdatedAt(createdAt);
    final message = ConversationMessage(
      conversationId: conversationId,
      messageId: messageId,
      role: role,
      sequence:
          messages.where((row) => row.conversationId == conversationId).length +
              1,
      content: content,
      createdAt: createdAt,
    );
    conversations[index] = updated;
    messages.add(message);
    return AppendMessageResult(conversation: updated, message: message);
  }

  @override
  Future<List<Conversation>> listRecentConversations(
      {required int limit}) async {
    recentReads++;
    if (failListReads) throw StateError('list read failure');
    final rows = conversations.reversed.take(limit).toList(growable: false);
    final pending = nextRecentRead;
    nextRecentRead = null;
    if (pending != null) await pending.read();
    return rows;
  }
}

ConversationService _conversationService({ConversationRepositoryPort? repo}) =>
    ConversationService(
      repository: repo ?? _EmptyConversations(),
      conversationIdFactory: () => 'conversation-test',
      messageIdFactory: () => 'message-test',
      clock: () => DateTime.fromMillisecondsSinceEpoch(1, isUtc: true),
    );

final class _PendingRead<T> {
  final started = Completer<void>();
  final result = Completer<T>();

  Future<T> read() {
    started.complete();
    return result.future;
  }
}

typedef _PendingListRead<T> = _PendingRead<List<T>>;

final class _UnusedMainPorts extends Fake
    implements AppearanceSettingsPort, ExamMutationPersistencePort {}

final class _SpaceRouteObserver extends NavigatorObserver {
  int pushedPages = 0;
  int poppedPages = 0;

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (route is PageRoute) pushedPages++;
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (route is PageRoute) poppedPages++;
  }
}

final class _CountingFileLibraryController extends FileLibraryController {
  _CountingFileLibraryController(super.facade);

  int visibleReads = 0;
  int notifications = 0;

  @override
  void notifyListeners() {
    ++notifications;
    super.notifyListeners();
  }

  @override
  List<LibraryFileSummary> get visibleFiles {
    ++visibleReads;
    return super.visibleFiles;
  }
}

final class _Files with InMemoryRecentLibraryFiles {
  bool failReads = false;
  Completer<void>? listGate;
  _PendingRead<LibraryFile?>? pendingFile;
  int allReads = 0;
  int detailReads = 0;
  final Map<String, LibraryFile> values = <String, LibraryFile>{};

  @override
  Future<List<LibraryFile>> findAll() {
    ++allReads;
    return readFixtureFiles();
  }

  @override
  Future<List<LibraryFile>> readFixtureFiles() async {
    await listGate?.future;
    if (failReads) throw StateError('file read failure');
    return values.values.toList();
  }

  @override
  Future<LibraryFile?> findById(String fileId) async {
    ++detailReads;
    if (pendingFile case final pending?) return pending.read();
    if (failReads) throw StateError('file read failure');
    return values[fileId];
  }

  @override
  Future<void> save(LibraryFile file) async => values[file.fileId] = file;
}

final class _FileWrites {
  int calls = 0;
  _PendingRead<void>? next;

  Future<void> record() async {
    ++calls;
    final pending = next;
    next = null;
    if (pending != null) await pending.read();
  }
}

final class _UploadPicker extends FilePicker {
  _UploadPicker(this.selection);

  final FilePickerResult? selection;
  final multipleRequests = <bool>[];

  @override
  Future<FilePickerResult?> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    bool allowCompression = true,
    int compressionQuality = 30,
    bool allowMultiple = false,
    bool withData = false,
    bool withReadStream = false,
    bool lockParentWindow = false,
    bool readSequential = false,
  }) async {
    multipleRequests.add(allowMultiple);
    return selection;
  }
}

final class _Ingestion implements FileIngestionPort {
  _Ingestion(this.files, [this.writes]);

  final _Files files;
  final _FileWrites? writes;
  final paths = <String>[];
  String? unreadablePath;
  int _saved = 0;

  @override
  Future<LibraryFile> ingest({
    required String externalPath,
    required String displayName,
    String? mimeType,
  }) async {
    paths.add(externalPath);
    await writes?.record();
    if (externalPath == unreadablePath) {
      throw StateError('synthetic read failure');
    }
    final fileId = 'file-picked-${++_saved}';
    return files.values[fileId] = LibraryFile(
      fileId: fileId,
      displayName: displayName,
      mimeType: mimeType!,
      sizeBytes: 3,
      sha256: _sha,
      storageKey: 'library/$fileId',
      createdAt: DateTime.utc(2026),
    );
  }
}

final class _Deletion implements LibraryFileDeletionPort {
  _Deletion(this.files, {this.writes});

  final _Files files;
  final _FileWrites? writes;
  int calls = 0;
  bool fail = false;
  bool orphan = false;
  Completer<void>? release;

  @override
  Future<LibraryFileDeletionResult> deleteLibraryFile(String fileId) async {
    calls++;
    await writes?.record();
    final pendingRelease = release;
    if (pendingRelease != null) await pendingRelease.future;
    if (fail) throw StateError('synthetic delete failure');
    files.values.remove(fileId);
    return LibraryFileDeletionResult(
      fileId: fileId,
      projectReferenceCount: 1,
      conversationReferenceCount: 1,
      managedBytesCleanup: orphan
          ? LibraryFileManagedBytesCleanup.orphaned
          : LibraryFileManagedBytesCleanup.deleted,
      parsedArtifactCleanup: LibraryFileParsedArtifactCleanup.notPresent,
    );
  }
}

final class _Folders extends Fake implements LibraryFolderRepositoryPort {
  _Folders(this.files, {this.writes});

  final _Files files;
  final _FileWrites? writes;
  int listReads = 0;
  final Map<String, LibraryFolder> values = <String, LibraryFolder>{};
  final Map<String, String> memberships = <String, String>{};
  _PendingListRead<LibraryFolder>? pendingFolders;
  _PendingListRead<LibraryFile>? pendingFiles;
  final fileReadTargets = <String>[];

  @override
  Future<void> createFolder(LibraryFolder folder) async {
    await writes?.record();
    values[folder.folderId] = folder;
  }

  @override
  Future<List<LibraryFolder>> listFolders() async {
    ++listReads;
    if (pendingFolders case final pending?) return pending.read();
    return values.values.toList();
  }

  @override
  Future<LibraryFolder?> findFolder(String folderId) async => values[folderId];

  @override
  Future<LibraryFolder> renameFolder({
    required String folderId,
    required String displayName,
  }) async {
    await writes?.record();
    final old = values[folderId]!;
    return values[folderId] = LibraryFolder(
      folderId: folderId,
      displayName: displayName,
      createdAt: old.createdAt,
    );
  }

  @override
  Future<void> deleteFolder(String folderId) async {
    await writes?.record();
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
    await writes?.record();
    memberships[fileId] = folderId;
  }

  @override
  Future<void> removeFileFromFolder(String fileId) async {
    await writes?.record();
    memberships.remove(fileId);
  }

  @override
  Future<List<LibraryFile>> listFilesInFolder(String folderId) async {
    fileReadTargets.add(folderId);
    if (pendingFiles case final pending?) return pending.read();
    return files.values.values
        .where((file) => memberships[file.fileId] == folderId)
        .toList();
  }

  @override
  Future<List<LibraryFile>> listUnclassifiedFiles() async => files.values.values
      .where((file) => !memberships.containsKey(file.fileId))
      .toList();
}

final class _Projects extends Fake implements ProjectRepository {
  _Projects({this.fileWrites});

  final _FileWrites? fileWrites;
  bool failReads = false;
  _PendingListRead<Project>? pendingProjects;
  Completer<void>? detachGate;
  final pendingDetails = <String, _PendingRead<Project?>>{};
  final detailReads = <String>[];
  int listReads = 0;
  late _Files library;
  final Map<String, Project> projects = <String, Project>{};
  final Map<String, Set<String>> files = <String, Set<String>>{};
  final Map<String, Set<String>> banks = <String, Set<String>>{};

  @override
  Future<List<Project>> listProjects() async {
    ++listReads;
    if (pendingProjects case final pending?) return pending.read();
    if (failReads) throw StateError('project read failure');
    return projects.values.toList();
  }

  @override
  Future<List<ProjectWithCounts>> listProjectsWithCounts(
          {String? linkedFileId}) async =>
      fixtureProjectSummaries(await listProjects(),
          files: files, banks: banks, linkedFileId: linkedFileId);

  @override
  Future<Project?> getProject(String projectId) async {
    detailReads.add(projectId);
    if (pendingDetails.remove(projectId) case final pending?) {
      return pending.read();
    }
    if (failReads) throw StateError('project read failure');
    return projects[projectId];
  }

  @override
  Future<List<String>> listProjectFileIds(String projectId) async {
    if (failReads) throw StateError('project read failure');
    return (files[projectId]?.toList() ?? <String>[])..sort();
  }

  @override
  Future<List<String>> listProjectBankNames(String projectId) async {
    if (failReads) throw StateError('project read failure');
    return (banks[projectId]?.toList() ?? <String>[])..sort();
  }

  @override
  Future<Set<String>> findLinkedFileIds(Iterable<String> fileIds) =>
      fixtureLinkedKeys(fileIds, listProjectIdsForFile);

  @override
  Future<Set<String>> findLinkedBankNames(Iterable<String> bankNames) =>
      fixtureLinkedKeys(bankNames, listProjectIdsForBank);

  @override
  Future<List<String>> listProjectIdsForFile(String fileId) async {
    if (failReads) throw StateError('project read failure');
    return projects.keys
        .where((id) => files[id]?.contains(fileId) ?? false)
        .toList();
  }

  @override
  Future<List<String>> listProjectIdsForBank(String bankName) async {
    if (failReads) throw StateError('project read failure');
    return projects.keys
        .where((id) => banks[id]?.contains(bankName) ?? false)
        .toList();
  }

  @override
  Future<void> attachFile({
    required String projectId,
    required String fileId,
  }) async {
    await fileWrites?.record();
    if (!projects.containsKey(projectId)) {
      throw const ProjectRepositoryException(
          ProjectRepositoryFailure.projectNotFound);
    }
    if (!library.values.containsKey(fileId)) {
      throw const ProjectRepositoryException(
          ProjectRepositoryFailure.fileNotFound);
    }
    files.putIfAbsent(projectId, () => <String>{}).add(fileId);
  }

  @override
  Future<void> detachFile({
    required String projectId,
    required String fileId,
  }) async {
    await fileWrites?.record();
    await detachGate?.future;
    files[projectId]?.remove(fileId);
  }

  @override
  Future<void> attachBank({
    required String projectId,
    required String bankName,
  }) async =>
      banks.putIfAbsent(projectId, () => <String>{}).add(bankName);
  @override
  Future<void> detachBank({
    required String projectId,
    required String bankName,
  }) async =>
      banks[projectId]?.remove(bankName);
  @override
  Future<void> createProject(Project project) async {
    projects[project.projectId] = project;
  }

  @override
  Future<Project> renameProject({
    required String projectId,
    required String displayName,
  }) async {
    final existing = projects[projectId]!;
    return projects[projectId] = Project(
      projectId: projectId,
      displayName: displayName,
      createdAt: existing.createdAt,
    );
  }

  @override
  Future<void> deleteProject(String projectId) async {
    projects.remove(projectId);
    files.remove(projectId);
    banks.remove(projectId);
  }
}

final class _QuestionPort extends Fake implements StudyQuestionQueryPort {
  @override
  Future<StudyPage<QuestionBankSummary>> listStudyQuestionBanks({
    required int nowUnixSeconds,
    required int limit,
    String? afterBankName,
  }) async =>
      const StudyPage<QuestionBankSummary>(
        items: <QuestionBankSummary>[
          QuestionBankSummary(
            bankName: '真实题库',
            folderName: '未分类',
            questionCount: 42,
            dueCount: 2,
            masteredCount: 5,
          ),
        ],
        hasMore: false,
      );
}

final class _Metrics extends Fake implements StudyMetricsQueryPort {}

U1WorkspaceFacade _facade({
  _Files? files,
  _Projects? projects,
  _Folders? folders,
  LibraryFileDeletionPort? deletion,
  FileIngestionPort? ingestion,
}) {
  final resolvedFiles = files ?? _Files();
  resolvedFiles.values['file-notes'] = LibraryFile(
    fileId: 'file-notes',
    displayName: 'notes.md',
    mimeType: 'text/markdown',
    sizeBytes: 1024,
    sha256: _sha,
    storageKey: 'library/file-notes',
    createdAt: DateTime.utc(2026, 8, 9),
  );
  final resolvedProjects = projects ?? _Projects();
  resolvedProjects.library = resolvedFiles;
  final resolvedFolders = folders ?? _Folders(resolvedFiles);
  resolvedFolders.values['folder-papers'] = LibraryFolder(
    folderId: 'folder-papers',
    displayName: '论文',
    createdAt: DateTime.utc(2026, 8, 9),
  );
  resolvedFolders.memberships['file-notes'] = 'folder-papers';
  resolvedProjects.projects['project-deep'] = Project(
    projectId: 'project-deep',
    displayName: '深度学习',
    createdAt: DateTime.utc(2026, 8, 9),
  );
  resolvedProjects.files['project-deep'] = <String>{'file-notes'};
  resolvedProjects.banks['project-deep'] = <String>{'真实题库', '失效题库'};
  return U1WorkspaceFacade(
    projectService: ProjectService(
      repository: resolvedProjects,
      projectIdFactory: () => 'project-created',
    ),
    fileRepository: resolvedFiles,
    fileIngestion: ingestion ?? _Ingestion(resolvedFiles),
    folderService: LibraryFolderService(
      repository: resolvedFolders,
      folderIdFactory: () => 'folder-created',
    ),
    libraryFileDeletion: deletion,
    studyQueryService: StudyQueryService(
      questionQuery: _QuestionPort(),
      metricsQuery: _Metrics(),
    ),
    mcpProjection: McpWorkspaceProjection(
      state: McpCapabilityState.configuredAvailable,
      transport: McpTransport.localStdio,
      permission: McpPermission.readOnly,
      toolNames: const <String>[
        'list_question_banks',
        'get_study_overview',
        'get_due_review_summary',
        'search_questions',
        'get_question_detail',
        'get_weak_questions',
      ],
    ),
  );
}

final class _PreparedAssistantPresentation {
  _PreparedAssistantPresentation({
    required this.spacesController,
    required this.fileController,
    required this.conversationController,
  });

  final LearningSpacesController spacesController;
  final FileLibraryController fileController;
  final ConversationController conversationController;

  void dispose() {
    spacesController.dispose();
    fileController.dispose();
    conversationController.dispose();
  }
}

Future<void> _waitForControllerState(
  ConversationController controller,
  bool Function() condition,
) async {
  if (condition()) return;
  final ready = Completer<void>();
  void listener() {
    if (condition() && !ready.isCompleted) {
      ready.complete();
    }
  }

  controller.addListener(listener);
  try {
    listener();
    await ready.future.timeout(const Duration(seconds: 2));
  } finally {
    controller.removeListener(listener);
  }
}

Future<_PreparedAssistantPresentation> _prepareSuccessPresentation() async {
  final facade = _facade();
  final turn = _UiTurnHarness();
  final controller = ConversationController(
    _conversationService(repo: _MemoryConversations()),
    agentSettingsService: _agentSettingsService(),
    startAgentTurn: turn.start,
  );
  await controller.load();
  await controller.send('terminal success');
  final assistant = ConversationMessage(
    messageId: 'assistant-ui',
    conversationId: 'conversation-test',
    sequence: 2,
    role: ConversationMessageRole.assistant,
    content: 'done',
    createdAt: DateTime.fromMillisecondsSinceEpoch(2, isUtc: true),
  );
  final terminal = _waitForControllerState(
    controller,
    () {
      final messages = controller.activeThread?.messages;
      return !controller.hasActiveTurn &&
          !controller.isSending &&
          controller.turnPhase == AssistantTurnPhase.idle &&
          messages != null &&
          messages.length == 2 &&
          messages.last.role == ConversationMessageRole.assistant;
    },
  );
  turn.complete(AgentTurnSuccess(assistantMessage: assistant));
  await terminal;
  return _PreparedAssistantPresentation(
    spacesController: LearningSpacesController(facade),
    fileController: FileLibraryController(facade),
    conversationController: controller,
  );
}

Future<_PreparedAssistantPresentation> _prepareFailurePresentation() async {
  final facade = _facade();
  final turn = _UiTurnHarness();
  final controller = ConversationController(
    _conversationService(repo: _MemoryConversations()),
    agentSettingsService: _agentSettingsService(),
    startAgentTurn: turn.start,
  );
  await controller.load();
  await controller.send('terminal failure');
  final streamed = _waitForControllerState(
    controller,
    () => controller.transientAssistantText == 'partial',
  );
  turn.events.add(const AgentTurnTextDelta('partial'));
  await streamed;
  final terminal = _waitForControllerState(
    controller,
    () =>
        !controller.hasActiveTurn &&
        !controller.isSending &&
        controller.turnPhase == AssistantTurnPhase.failed &&
        controller.transientAssistantText == 'partial' &&
        controller.canRetry,
  );
  turn.complete(
    const AgentTurnFailed(AgentTurnFailure.temporarilyUnavailable),
  );
  await terminal;
  return _PreparedAssistantPresentation(
    spacesController: LearningSpacesController(facade),
    fileController: FileLibraryController(facade),
    conversationController: controller,
  );
}

ConversationThreadSlice _syntheticHistory(
  int count, {
  int firstSequence = 1,
  bool hasMoreBefore = false,
}) =>
    ConversationThreadSlice(
      conversation: Conversation(
        conversationId: 'conversation-test',
        scope: ConversationScope.global(),
        title: 'Synthetic history',
        createdAt: DateTime.utc(2026),
        updatedAt: DateTime.utc(2026),
      ),
      messages: List.generate(count, (index) {
        final sequence = firstSequence + index;
        return ConversationMessage(
          messageId: 'history-$sequence',
          conversationId: 'conversation-test',
          sequence: sequence,
          role: ConversationMessageRole.assistant,
          content:
              'synthetic $sequence${List.filled(sequence % 4, "\nvariable height").join()}',
          createdAt: DateTime.utc(2026),
        );
      }),
      files: const [],
      hasMoreBefore: hasMoreBefore,
      nextBeforeSequence: hasMoreBefore ? firstSequence : null,
    );

Finder get _timeline =>
    find.byKey(const ValueKey<String>('u1-ux0-assistant-content'));

ScrollPosition _timelinePosition(WidgetTester tester) => tester
    .state<ScrollableState>(
      find.descendant(of: _timeline, matching: find.byType(Scrollable)),
    )
    .position;

Finder _visibleHistory(WidgetTester tester) {
  final viewport = tester.getRect(_timeline);
  return find.byWidgetPredicate((widget) {
    final key = widget.key;
    if (key is! ValueKey<String> ||
        !key.value.startsWith('c0-message-history-')) {
      return false;
    }
    final rect = tester.getRect(find.byKey(key));
    return rect.top >= viewport.top && rect.bottom <= viewport.bottom;
  }).first;
}

Future<void> _pumpProjectedSuccess(
  WidgetTester tester,
  ConversationController controller, {
  required int count,
  required String lastMessageId,
}) async {
  for (var frame = 0; frame < 8; frame++) {
    // Result projection awaits stream cancellation, not just a scheduled frame.
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump();
    if (controller.turnPhase == AssistantTurnPhase.idle &&
        controller.activeThread!.messages.length == count) {
      break;
    }
  }
  await tester.pumpAndSettle();
  expect(controller.turnPhase, AssistantTurnPhase.idle);
  expect(controller.hasActiveTurn, isFalse);
  expect(controller.isSending, isFalse);
  expect(controller.transientAssistantText, isEmpty);
  expect(controller.activeThread!.messages, hasLength(count));
  expect(controller.activeThread!.messages.last.messageId, lastMessageId);
  expect(find.byKey(const ValueKey<String>('a0-transient-assistant')),
      findsNothing);
}

void main() {
  group('learning space selection ownership', () {
    const a = 'project-deep', b = 'project-second';
    late _Projects projects;
    late _Files files;
    late U1WorkspaceFacade facade;

    setUp(() {
      files = _Files();
      projects = _Projects();
      facade = _facade(projects: projects, files: files);
      projects.projects[b] = Project(
        projectId: b,
        displayName: '第二空间',
        createdAt: DateTime.utc(2026),
      );
    });

    _PendingRead<Project?> hold(String id) =>
        projects.pendingDetails[id] = _PendingRead<Project?>();

    Finder key(String name) => find.byKey(ValueKey(name));

    Future<_SpaceRouteObserver> pumpShell(WidgetTester tester,
        {bool mobile = false,
        bool main = false,
        ConversationService? conversationService}) async {
      await tester.binding.setSurfaceSize(
          mobile ? const Size(390, 844) : const Size(1300, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final observer = _SpaceRouteObserver();
      final ports = _UnusedMainPorts();
      final service = conversationService ?? _conversationService();
      final settings = _agentSettingsService();
      await tester.pumpWidget(MaterialApp(
        theme: AppTheme.lightTheme,
        navigatorObservers: [observer],
        home: main
            ? activityWidgetDependencies(
                exam: ports,
                child: MainScreen(
                  u1WorkspaceFacade: facade,
                  conversationService: service,
                  agentSettingsService: settings,
                  startAgentTurn: _failedAgentTurn,
                  appearanceSettings: AppearanceSettingsService(ports),
                  profileStudyStatsQuery:
                      ProfileStudyStatsQuery(() async => {}),
                ))
            : AssistantWorkspaceShell(
                facade: facade,
                conversationService: service,
                agentSettingsService: settings,
                startAgentTurn: _failedAgentTurn,
              ),
      ));
      await tester.pumpAndSettle();
      if (main) {
        await tester.tap(find.text('助手'));
        await tester.pumpAndSettle();
      }
      return observer;
    }

    Future<void> openDrawer(WidgetTester tester) async {
      await tester.tap(key('u1-ux0-open-drawer'));
      await tester.pumpAndSettle();
    }

    for (final (mobile, destination, readFails) in [
      (false, 'Library', false),
      (false, 'Library', true),
      (false, 'file detail', false),
      (false, 'Today', false),
      (true, 'Library', false),
      (true, 'Today', false),
      (true, 'scope picker', false),
      (true, 'conversation', false),
    ]) {
      testWidgets(
          'pending history after navigation to $destination (mobile=$mobile, failure=$readFails)',
          (tester) async {
        final repo = _MemoryConversations();
        final service = _conversationService(repo: repo);
        final history = await service.startWithUserMessage(
            scope: ConversationScope.global(), content: 'saved history');
        await pumpShell(tester,
            main: true, mobile: mobile, conversationService: service);
        final controller = tester
            .widget<AssistantScreen>(find.byType(AssistantScreen))
            .conversationController;
        await controller.refreshAttachableFiles();
        await controller.toggleFile('file-notes');
        controller.setRetrievalApproval(true);
        final composer = key('u1-ux0-composer');
        await tester.enterText(composer, 'current temporary draft');
        final visit = controller.selectionRevision;
        if (destination == 'file detail') {
          await tester.tap(key('u1-ux01-open-file-library'));
          await tester.pumpAndSettle();
        }
        if (mobile) await openDrawer(tester);
        final read = repo.nextThreadRead = _PendingRead<void>();
        await tester.tap(key('c0-recent-conversation-test'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(read.started.isCompleted, isTrue);
        final navBar = find.byType(BottomNavigationBar);
        if (destination == 'Library') {
          if (mobile) {
            await tester.tap(key('u1-ux0-open-drawer'));
            // The main scaffold starts the drawer from a post-frame callback.
            await tester.pump();
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 400));
          }
          await tester.tap(key('u1-ux01-open-file-library').hitTestable());
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));
          expect(find.byType(FileLibraryWorkspace), findsOneWidget);
        } else if (destination == 'file detail') {
          await tester.tap(key('u1-ux01-file-file-notes'));
          await tester.pumpAndSettle();
          expect(find.text('文件详情'), findsOneWidget);
          await tester.pageBack();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));
        } else if (destination == 'Today') {
          await tester
              .tap(find.descendant(of: navBar, matching: find.text('今日')));
          await tester.pump();
        } else if (destination == 'scope picker') {
          await tester.tap(key('u1-ux0-space-selector'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));
          await tester.tap(key('assistant-scope-$a'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));
          expect(controller.currentScope, ConversationScope.learningSpace(a));
        }
        if (readFails) {
          read.result.completeError(StateError('abandoned history'));
        } else {
          read.result.complete();
        }
        await tester.pumpAndSettle();
        if (destination == 'Library' || destination == 'file detail') {
          expect(find.byType(FileLibraryWorkspace), findsOneWidget);
          if (mobile) {
            await tester.pageBack();
          } else {
            await tester.tap(key('u1-workspace-return-assistant'));
          }
        } else if (destination == 'Today') {
          await tester
              .tap(find.descendant(of: navBar, matching: find.text('助手')));
        }
        await tester.pumpAndSettle();
        final input = tester.widget<TextField>(composer).controller!.text;
        if (destination == 'conversation') {
          expect(controller.activeThread!.conversation, history.conversation);
          expect(input, isEmpty);
          expect(controller.selectedFiles, isEmpty);
          expect(controller.retrievalApprovedForNextTurn, isFalse);
        } else {
          expect(controller.isDraft, isTrue);
          expect(controller.selectionRevision, visit);
          expect(input, 'current temporary draft');
          expect(controller.selectedFiles.single.fileId, 'file-notes');
          expect(controller.retrievalApprovedForNextTurn, isTrue);
        }
        expect(controller.errorMessage, isNull);
        expect(repo.messages, hasLength(1));
      });
    }

    Future<void> openFromMenu(WidgetTester tester, String id) async {
      await tester.tap(key('u1-space-menu-$id'));
      await tester.pumpAndSettle();
      await tester.tap(key('u1-ux01-space-home-$id'));
      await tester.pump();
    }

    test(
        'stale same-ID read and unrelated failures leave the current detail pending',
        () async {
      final spaces = LearningSpacesController(facade);
      addTearDown(spaces.dispose);
      final first = hold(a);
      final older = spaces.select(a);
      final second = hold(a);
      final newer = spaces.select(a);
      final list = projects.pendingProjects = _PendingListRead<Project>();
      final listRead = spaces.load();
      files.failReads = true;
      await spaces.loadUnclassified();
      first.result.completeError(StateError('old detail'));
      list.result.completeError(StateError('list'));
      expect(await older, isFalse);
      await listRead;
      expect(spaces.isLoadingDetail, isTrue);
      expect(spaces.selectedDetail, isNull);
      expect(spaces.detailErrorMessage, isNull);
      expect(spaces.unclassifiedErrorMessage, workspaceSafeError);
      expect(spaces.listErrorMessage, workspaceSafeError);
      files.failReads = false;
      second.result.complete(projects.projects[a]);
      expect(await newer, isTrue);
      expect(spaces.selectedDetail?.summary.projectId, a);
      expect(spaces.isLoadingDetail, isFalse);
      expect(spaces.unclassifiedErrorMessage, workspaceSafeError);
      expect(spaces.listErrorMessage, workspaceSafeError);
    });

    test(
        'older list and unclassified completions preserve their newer results and a detail error',
        () async {
      final spaces = LearningSpacesController(facade);
      addTearDown(spaces.dispose);
      final list = projects.pendingProjects = _PendingListRead<Project>();
      final oldList = spaces.load();
      projects.pendingProjects = null;
      final fileGate = files.listGate = Completer<void>();
      final oldAssets = spaces.loadUnclassified();
      files.listGate = null;
      final detail = hold(a);
      final current = spaces.select(a);
      detail.result.complete(null);
      expect(await current, isTrue);
      await spaces.load();
      await spaces.loadUnclassified();
      final freshAssets = spaces.unclassifiedAssets;
      list.result.complete([]);
      files.failReads = true;
      fileGate.complete();
      await Future.wait([oldList, oldAssets]);
      expect(spaces.spaces.map((s) => s.projectId), containsAll([a, b]));
      expect(spaces.unclassifiedAssets, same(freshAssets));
      expect(spaces.unclassifiedErrorMessage, isNull);
      expect(spaces.detailErrorMessage, '学习空间已不存在');
    });

    test('disposing while reading suppresses publication on all three views',
        () async {
      final spaces = LearningSpacesController(facade);
      final detail = hold(a);
      final list = projects.pendingProjects = _PendingListRead<Project>();
      final filesGate = files.listGate = Completer<void>();
      final details = spaces.select(a);
      final reads = [spaces.load(), spaces.loadUnclassified()];
      spaces.dispose();
      detail.result.completeError(StateError('late'));
      list.result.complete([projects.projects[a]!]);
      filesGate.complete();
      expect(await details, isFalse);
      await Future.wait(reads);
      expect(spaces.spaces, isEmpty);
      expect(spaces.unclassifiedAssets, isNull);
      expect(spaces.detailErrorMessage, isNull);
    });

    for (final action in ['rename', 'attach', 'detach']) {
      test(
          'a delayed $action refresh and deletion of A preserve the selected B',
          () async {
        final spaces = LearningSpacesController(facade);
        addTearDown(spaces.dispose);
        await spaces.select(a);
        final list = projects.pendingProjects = _PendingListRead<Project>();
        final mutation = switch (action) {
          'rename' => spaces.rename(a, '新名称'),
          'attach' => spaces.attachBank(a, '新题库'),
          _ => spaces.detachFile(a, 'file-notes'),
        };
        await list.started.future;
        projects.pendingProjects = null;
        await spaces.select(b);
        list.result.complete(projects.projects.values.toList());
        await mutation;
        expect(await spaces.delete(a), isTrue);
        expect(spaces.spaces.single.projectId, b);
        expect(spaces.selectedDetail?.summary.projectId, b);
        expect(projects.detailReads, [a, b]);
      });
    }

    test(
        'deleting A keeps pending B and discards a pending read of the deleted home',
        () async {
      final spaces = LearningSpacesController(facade);
      addTearDown(spaces.dispose);
      await spaces.select(a);
      final second = hold(b);
      final readingB = spaces.select(b);
      expect(await spaces.delete(a), isTrue);
      expect(spaces.isLoadingDetail, isTrue);
      expect(spaces.selectedProjectId, b);
      second.result.complete(projects.projects[b]);
      expect(await readingB, isTrue);

      final deleted = projects.projects[b];
      final stale = hold(b);
      final readingDeleted = spaces.select(b);
      expect(await spaces.delete(b), isTrue);
      stale.result.complete(deleted);
      expect(await readingDeleted, isFalse);
      expect(spaces.selectedProjectId, isNull);
      expect(spaces.selectedDetail, isNull);
    });

    for (final (firstId, lastId, oldFails) in [
      (a, b, false),
      (b, a, true),
      (a, a, false)
    ]) {
      testWidgets(
          'mobile list $firstId then $lastId pushes only the latest home',
          (tester) async {
        final observer = await pumpShell(tester, mobile: true);
        await openDrawer(tester);
        await tester.tap(key('u1-ux01-open-learning-spaces'));
        await tester.pumpAndSettle();
        final initialPages = observer.pushedPages;
        final first = hold(firstId);
        await tester.tap(key('u1-learning-space-$firstId'));
        await tester.pump();
        final last = hold(lastId);
        await tester.tap(key('u1-learning-space-$lastId'));
        await tester.pump();
        expect(first.started.isCompleted && last.started.isCompleted, isTrue);
        expect(observer.pushedPages, initialPages);
        last.result.complete(projects.projects[lastId]);
        await tester.pumpAndSettle();
        if (oldFails) {
          first.result.completeError(StateError('late'));
        } else {
          first.result.complete(Project(
              projectId: firstId,
              displayName: '过期详情',
              createdAt: DateTime.utc(2026)));
        }
        await tester.pumpAndSettle();
        expect(observer.pushedPages, initialPages + 1);
        expect(
            find.text(projects.projects[lastId]!.displayName), findsOneWidget);
        expect(find.text('过期详情'), findsNothing);
        expect(find.byType(WorkspaceErrorState), findsNothing);
        await tester.pageBack();
        await tester.pumpAndSettle();
        expect(observer.poppedPages, 1);
        expect(key('u1-ux0-learning-spaces-list'), findsOneWidget);
      });
    }

    testWidgets('mobile back from list drops the unfinished route push',
        (tester) async {
      final observer = await pumpShell(tester, mobile: true);
      await openDrawer(tester);
      await tester.tap(key('u1-ux01-open-learning-spaces'));
      await tester.pumpAndSettle();
      final first = hold(a);
      await tester.tap(key('u1-learning-space-$a'));
      await tester.pageBack();
      first.result.complete(projects.projects[a]);
      await tester.pumpAndSettle();
      expect(observer.pushedPages, 2);
      expect(observer.poppedPages, 1);
      expect(find.byType(AssistantScreen), findsOneWidget);
    });

    testWidgets(
        'late unclassified read cannot cover a current error or its explicit retry',
        (tester) async {
      final observer = await pumpShell(tester, mobile: true);
      await openDrawer(tester);
      await tester.tap(key('u1-ux01-open-learning-spaces'));
      await tester.pumpAndSettle();
      final assets = files.listGate = Completer<void>();
      await tester.tap(key('u1-ux0-unclassified-view'));
      final detail = hold(b);
      await tester.tap(key('u1-learning-space-$b'));
      detail.result.completeError(StateError('current'));
      await tester.pumpAndSettle();
      assets.complete();
      await tester.pumpAndSettle();
      expect(observer.pushedPages, 3);
      expect(key('u1-ux0-error-state'), findsOneWidget);
      expect(projects.detailReads, [b]);
      await tester.tap(key('u1-ux0-error-retry'));
      await tester.pumpAndSettle();
      expect(projects.detailReads, [b, b]);
      expect(find.text('第二空间'), findsOneWidget);
      expect(observer.pushedPages, 3);
    });

    for (final global in [false, true]) {
      testWidgets(
          'drawer close and reopen abandons its old home (global=$global)',
          (tester) async {
        final observer = await pumpShell(tester, mobile: true, main: global);
        await openDrawer(tester);
        final pending = hold(a);
        await openFromMenu(tester, a);
        expect(pending.started.isCompleted, isTrue);
        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();
        await openDrawer(tester);
        pending.result.complete(projects.projects[a]);
        await tester.pumpAndSettle();
        expect(observer.pushedPages, 1);
        expect(observer.poppedPages, 0);
        expect(key('u1-ux01-close-sidebar').hitTestable(), findsOneWidget);
        await openFromMenu(tester, b);
        await tester.pumpAndSettle();
        expect(observer.pushedPages, 2);
        expect(find.text('第二空间'), findsOneWidget);
      });
    }

    for (final mobile in [false, true]) {
      for (final duringDialog in [false, true]) {
        testWidgets(
            'deleting B preserves A home (drawer=$mobile, while dialog=$duringDialog)',
            (tester) async {
          final observer =
              await pumpShell(tester, mobile: mobile, main: mobile);
          if (mobile) await openDrawer(tester);
          final pending = hold(a);
          await openFromMenu(tester, a);
          await tester.tap(key('u1-space-menu-$b'));
          await tester.pumpAndSettle();
          await tester.tap(key('u1-space-delete-$b'));
          await tester.pumpAndSettle();
          final dialog = find.byType(AlertDialog);
          expect(dialog, findsOneWidget);
          if (duringDialog) {
            pending.result.complete(projects.projects[a]);
            await tester.pumpAndSettle();
            expect(dialog.hitTestable(), findsOneWidget);
            expect(observer.pushedPages, 1);
          }
          final reload = projects.pendingProjects = _PendingListRead<Project>();
          await tester
              .tap(find.descendant(of: dialog, matching: find.text('删除')));
          await tester.pump();
          expect(reload.started.isCompleted, isTrue);
          if (!duringDialog) pending.result.complete(projects.projects[a]);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 450));
          final home = find.byType(LearningSpaceHomeWorkspace);
          final displayedDuringRefresh = tester
              .widgetList<LearningSpaceHomeWorkspace>(home)
              .map((w) => w.projectId)
              .toList();
          reload.result.complete(projects.projects.values.toList());
          await tester.pumpAndSettle();
          expect(displayedDuringRefresh, [a]);
          expect(projects.projects.containsKey(b), isFalse);
          expect(projects.detailReads, [a]);
          expect(tester.widget<LearningSpaceHomeWorkspace>(home).projectId, a);
          expect(observer.pushedPages, mobile ? 2 : 1);
          expect(observer.poppedPages, 0);
          if (mobile) {
            await tester.pageBack();
            await tester.pumpAndSettle();
            expect(find.byType(AssistantScreen), findsOneWidget);
            expect(observer.poppedPages, 1);
          }
        });
      }
    }

    for (final chooseB in [false, true]) {
      testWidgets('drawer waits for the open menu decision (choose B=$chooseB)',
          (tester) async {
        final observer = await pumpShell(tester, mobile: true);
        await openDrawer(tester);
        final aRead = hold(a);
        await openFromMenu(tester, a);
        await tester.tap(key('u1-space-menu-$b'));
        await tester.pumpAndSettle();
        aRead.result.complete(projects.projects[a]);
        await tester.pumpAndSettle();
        final bAction = key('u1-ux01-space-home-$b');
        expect(bAction.hitTestable(), findsOneWidget);
        expect(observer.pushedPages, 1);
        if (chooseB) {
          await tester.tap(bAction);
        } else {
          await tester.binding.handlePopRoute();
        }
        await tester.pumpAndSettle();
        expect(
            tester
                .widget<LearningSpaceHomeWorkspace>(
                    find.byType(LearningSpaceHomeWorkspace))
                .projectId,
            chooseB ? b : a);
        expect(observer.pushedPages, 2);
        expect(observer.poppedPages, 0);
      });
    }

    testWidgets(
        'deleting the pending drawer home does not push the deleted space',
        (tester) async {
      final observer = await pumpShell(tester, mobile: true);
      await openDrawer(tester);
      final pending = hold(a);
      await openFromMenu(tester, a);
      await tester.tap(key('u1-space-menu-$a'));
      await tester.pumpAndSettle();
      await tester.tap(key('u1-space-delete-$a'));
      await tester.pumpAndSettle();
      pending.result.complete(projects.projects[a]);
      await tester.pumpAndSettle();
      await tester.tap(find.descendant(
          of: find.byType(AlertDialog), matching: find.text('删除')));
      await tester.pumpAndSettle();
      expect(key('u1-ux01-close-sidebar').hitTestable(), findsOneWidget);
      expect(projects.projects.containsKey(a), isFalse);
      expect(observer.pushedPages, 1);
      expect(observer.poppedPages, 0);
    });

    Future<void> advanceRoutes(WidgetTester tester) async {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 450));
      await tester.pump();
    }

    Future<void> displayB(WidgetTester tester, {bool failed = false}) async {
      final read = hold(b);
      await openFromMenu(tester, b);
      if (failed) {
        read.result.completeError(StateError('B detail'));
      } else {
        read.result.complete(projects.projects[b]);
      }
      await advanceRoutes(tester);
    }

    void expectHome(WidgetTester tester, String id, {bool failed = false}) {
      final home = find.byType(LearningSpaceHomeWorkspace);
      final workspace = tester.widget<LearningSpaceHomeWorkspace>(home);
      expect(workspace.projectId, id);
      expect(workspace.controller.isLoadingDetail, isFalse);
      expect(workspace.controller.selectedProjectId, id);
      expect(
          find.descendant(
              of: home,
              matching: key(failed
                  ? 'u1-ux0-error-retry'
                  : 'u1-ux01-space-home-workspace')),
          findsOneWidget);
      if (failed) {
        expect(workspace.controller.detailErrorMessage, workspaceSafeError);
      } else {
        expect(workspace.controller.selectedDetail?.summary.projectId, id);
      }
    }

    for (final (confirm, readyFirst, failedB) in [
      (true, true, false),
      (true, true, true),
      (true, false, false),
      (false, true, false)
    ]) {
      testWidgets(
          'displayed B and candidate A deletion (confirm=$confirm ready=$readyFirst errorB=$failedB)',
          (tester) async {
        await pumpShell(tester);
        await displayB(tester, failed: failedB);
        expectHome(tester, b, failed: failedB);
        final pendingA = hold(a);
        final originalA = projects.projects[a];
        await openFromMenu(tester, a);
        await tester.tap(key('u1-space-menu-$a'));
        await advanceRoutes(tester);
        await tester.tap(key('u1-space-delete-$a'));
        await advanceRoutes(tester);
        if (readyFirst) {
          pendingA.result.complete(originalA);
          await advanceRoutes(tester);
        }
        final dialog = find.byType(AlertDialog);
        expect(dialog.hitTestable(), findsOneWidget);
        expectHome(tester, b, failed: failedB);
        await tester.tap(find.descendant(
            of: dialog, matching: find.text(confirm ? '删除' : '取消')));
        await advanceRoutes(tester);
        if (!readyFirst) pendingA.result.complete(originalA);
        await advanceRoutes(tester);
        expect(projects.projects.containsKey(a), !confirm);
        expectHome(tester, confirm ? b : a, failed: confirm && failedB);
        if (failedB) {
          await tester.tap(key('u1-ux0-error-retry'));
          await advanceRoutes(tester);
          expectHome(tester, b);
        }
      });
    }

    for (final failedB in [false, true]) {
      testWidgets(
          'displayed B survives replacing staged A and leaving the tab (errorB=$failedB)',
          (tester) async {
        await pumpShell(tester, main: true);
        await displayB(tester, failed: failedB);
        final first = hold(a);
        await openFromMenu(tester, a);
        await tester.tap(key('u1-space-menu-$b'));
        await advanceRoutes(tester);
        first.result.complete(projects.projects[a]);
        await advanceRoutes(tester);
        final next = hold(b);
        await tester.tap(key('u1-ux01-space-home-$b'));
        await advanceRoutes(tester);
        expect(next.started.isCompleted, isTrue);
        await tester.tap(find.descendant(
            of: find.byType(BottomNavigationBar), matching: find.text('今日')));
        await advanceRoutes(tester);
        await tester.tap(find.text('助手'));
        await advanceRoutes(tester);
        expectHome(tester, b, failed: failedB);
        next.result.completeError(StateError('abandoned B'));
        await advanceRoutes(tester);
        expectHome(tester, b, failed: failedB);
        expect(projects.detailReads, [b, a, b]);
      });
    }

    testWidgets('deleting displayed B from its settings preserves pending A',
        (tester) async {
      await pumpShell(tester);
      await displayB(tester);
      await tester.tap(find.text('设置'));
      await advanceRoutes(tester);
      final candidate = hold(a);
      await openFromMenu(tester, a);
      await advanceRoutes(tester);
      await tester.tap(find.descendant(
          of: find.byType(LearningSpaceHomeWorkspace),
          matching: find.text('删除学习空间')));
      await advanceRoutes(tester);
      candidate.result.complete(projects.projects[a]);
      await advanceRoutes(tester);
      final dialog = find.byType(AlertDialog);
      expect(dialog.hitTestable(), findsOneWidget);
      expectHome(tester, b);
      await tester.tap(find.descendant(of: dialog, matching: find.text('删除')));
      await advanceRoutes(tester);
      expect(projects.projects.containsKey(b), isFalse);
      expectHome(tester, a);
    });

    testWidgets(
        'a write to staged A refreshes the candidate without publishing over B',
        (tester) async {
      await pumpShell(tester);
      await openFromMenu(tester, a);
      await advanceRoutes(tester);
      final write = projects.detachGate = Completer<void>();
      await tester.tap(find.byTooltip('从学习空间移除'));
      await displayB(tester);
      final read = hold(a);
      await openFromMenu(tester, a);
      await tester.tap(key('u1-space-menu-$b'));
      await advanceRoutes(tester);
      read.result.complete(projects.projects[a]);
      await advanceRoutes(tester);
      expectHome(tester, b);
      write.complete();
      await advanceRoutes(tester);
      expect(projects.files[a], isEmpty);
      expectHome(tester, b);
      await tester.binding.handlePopRoute();
      await advanceRoutes(tester);
      expectHome(tester, a);
      expect(find.text('尚未关联文件'), findsOneWidget);
      expect(projects.detailReads, [a, b, a, a]);
    });

    for (final fails in [false, true]) {
      testWidgets(
          'a pending B refresh cannot replace committed A (failure=$fails)',
          (tester) async {
        projects.files[b] = {'file-notes'};
        await pumpShell(tester);
        await displayB(tester);
        final write = projects.detachGate = Completer<void>();
        await tester.tap(find.byTooltip('从学习空间移除'));
        final readA = hold(a);
        await openFromMenu(tester, a);
        final refreshB = hold(b);
        write.complete();
        await advanceRoutes(tester);
        expect(refreshB.started.isCompleted, isTrue);
        readA.result.complete(projects.projects[a]);
        await advanceRoutes(tester);
        expectHome(tester, a);
        if (fails) {
          refreshB.result.completeError(StateError('abandoned refresh'));
        } else {
          refreshB.result.complete(projects.projects[b]);
        }
        await advanceRoutes(tester);
        expectHome(tester, a);
        expect(find.text('notes.md'), findsOneWidget);
      });
    }

    test('same-entry same-project reads publish only the latest candidate',
        () async {
      final spaces = LearningSpacesController(facade);
      addTearDown(spaces.dispose);
      await spaces.select(b);
      final intent = spaces.beginNavigation();
      final first = hold(a);
      final old = spaces.openHome(a,
          navigation: intent,
          canOpen: () => true,
          open: () => fail('old navigation opened'));
      final second = hold(a);
      var opened = 0;
      final latest = spaces.openHome(a,
          navigation: intent, canOpen: () => true, open: () => opened++);
      first.result.completeError(StateError('stale same-project failure'));
      await old;
      expect(spaces.selectedProjectId, b);
      expect(spaces.selectedDetail?.summary.projectId, b);
      second.result.complete(projects.projects[a]);
      await latest;
      expect(opened, 1);
      expect(spaces.selectedProjectId, a);
    });

    test(
        'a route that rejects a ready candidate preserves the displayed snapshot',
        () async {
      final spaces = LearningSpacesController(facade);
      addTearDown(spaces.dispose);
      await spaces.select(b);
      final displayed = spaces.selectedDetail;
      final pending = hold(a);
      final opening = spaces.openHome(a,
          navigation: spaces.beginNavigation(),
          canOpen: () => false,
          open: () => fail('departed route opened'));
      pending.result.completeError(StateError('abandoned candidate'));
      await opening;
      expect(spaces.selectedProjectId, b);
      expect(spaces.selectedDetail, same(displayed));
      expect(spaces.detailErrorMessage, isNull);
      expect(spaces.isLoadingDetail, isFalse);
    });

    testWidgets('a space write refresh keeps the open B menu actionable',
        (tester) async {
      await pumpShell(tester);
      await openFromMenu(tester, a);
      await tester.pumpAndSettle();
      final write = projects.detachGate = Completer<void>();
      await tester.tap(find.byTooltip('从学习空间移除'));
      await tester.tap(key('u1-space-menu-$b'));
      await tester.pumpAndSettle();
      final menuAction = key('u1-ux01-space-home-$b');
      final reload = projects.pendingProjects = _PendingListRead<Project>();
      write.complete();
      await tester.pump();
      await tester.pump();
      expect(reload.started.isCompleted, isTrue);
      expect(menuAction.hitTestable(), findsOneWidget);
      await tester.tap(menuAction);
      await tester.pump();
      final readsDuringRefresh = projects.detailReads.toList();
      reload.result.complete(projects.projects.values.toList());
      await tester.pumpAndSettle();
      expect(readsDuringRefresh, [a, b]);
      expect(projects.detailReads, [a, b]);
      expect(projects.files[a], isEmpty);
      expect(
          tester
              .widget<LearningSpaceHomeWorkspace>(
                  find.byType(LearningSpaceHomeWorkspace))
              .projectId,
          b);
    });

    testWidgets(
        'desktop navigates to the last space and keeps the library on a later failure',
        (tester) async {
      await pumpShell(tester);
      final old = hold(a);
      await openFromMenu(tester, a);
      final latest = hold(b);
      await openFromMenu(tester, b);
      latest.result.complete(projects.projects[b]);
      await tester.pumpAndSettle();
      old.result.complete(projects.projects[a]);
      await tester.pumpAndSettle();
      expect(
          tester
              .widget<LearningSpaceHomeWorkspace>(
                  find.byType(LearningSpaceHomeWorkspace))
              .projectId,
          b);
      final leaving = hold(a);
      await openFromMenu(tester, a);
      await tester.tap(key('u1-ux01-open-file-library'));
      leaving.result.completeError(StateError('late'));
      await tester.pumpAndSettle();
      expect(find.byType(FileLibraryWorkspace), findsOneWidget);
      expect(find.byType(WorkspaceErrorState), findsNothing);
    });

    testWidgets(
        'opening and returning from a file cancels an earlier sidebar home',
        (tester) async {
      await pumpShell(tester);
      await tester.tap(key('u1-ux01-open-file-library'));
      await tester.pumpAndSettle();
      final pending = hold(a);
      await openFromMenu(tester, a);
      await tester.tap(key('u1-ux01-file-file-notes'));
      await tester.pumpAndSettle();
      expect(find.text('文件详情'), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
      pending.result.complete(projects.projects[a]);
      await tester.pumpAndSettle();
      expect(find.byType(FileLibraryWorkspace), findsOneWidget);
      expect(find.byType(LearningSpaceHomeWorkspace), findsNothing);
    });

    testWidgets(
        'hiding and restoring the Assistant tab drops the pending desktop selection',
        (tester) async {
      await pumpShell(tester, main: true);
      await tester.tap(key('u1-ux01-open-learning-spaces'));
      await tester.pumpAndSettle();
      final pending = hold(a);
      await tester.tap(key('u1-learning-space-$a'));
      await tester.tap(find.descendant(
          of: find.byType(BottomNavigationBar), matching: find.text('今日')));
      await tester.pumpAndSettle();
      pending.result.complete(projects.projects[a]);
      await tester.pumpAndSettle();
      await tester.tap(find.text('助手'));
      await tester.pumpAndSettle();
      expect(key('u1-ux0-learning-spaces-list'), findsOneWidget);
      expect(find.byType(LearningSpaceHomeWorkspace), findsNothing);
    });
  });

  group('wide desktop return to Assistant', () {
    final composer = find.byKey(const ValueKey('u1-ux0-composer'));
    final library = find.byKey(const ValueKey('u1-ux01-open-file-library'));
    final returnToAssistant =
        find.byKey(const ValueKey('u1-workspace-return-assistant'));

    Future<void> sendFromDesktop(WidgetTester tester, _MemoryConversations repo,
        _UiTurnHarness turn, _AgentConfigStore settings) async {
      await tester.binding.setSurfaceSize(const Size(1300, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(MaterialApp(
          home: AssistantWorkspaceShell(
        facade: _facade(),
        conversationService: _conversationService(repo: repo),
        agentSettingsService: AgentSettingsService(
            configStore: settings, profileCatalog: _AgentProfiles()),
        startAgentTurn: turn.start,
      )));
      await tester.pumpAndSettle();
      await tester.enterText(composer, '  keep my input  ');
      await tester.tap(find.byKey(const ValueKey('u1-ux0-send')));
      await tester.pump();
    }

    testWidgets('browse Library and return to stop the active turn',
        (tester) async {
      final turn = _UiTurnHarness();
      final repo = _MemoryConversations();
      await sendFromDesktop(tester, repo, turn, _AgentConfigStore());
      final stop = find.byKey(const ValueKey('a0-agent-cancel'));
      await tester.pump();
      expect(stop.hitTestable(), findsOneWidget);
      await tester.tap(library);
      await tester.pumpAndSettle();
      expect(find.byType(FileLibraryWorkspace), findsOneWidget);
      final history = find.descendant(
        of: find.byKey(const ValueKey('c0-recent-conversation-test')),
        matching: find.byType(ListTile),
      );
      expect(tester.widget<ListTile>(history).onTap, isNull);
      await tester.tap(returnToAssistant);
      await tester.pump();
      expect(tester.widget<TextField>(composer).controller!.text, isEmpty);
      await tester.tap(stop);
      await tester.pump();
      // Stream subscription cancellation may finish on the outer event loop.
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pumpAndSettle();
      expect(turn.cancelled, isTrue);
      expect(repo.messages.single.content, 'keep my input');
      final controller = tester
          .widget<AssistantScreen>(find.byType(AssistantScreen))
          .conversationController;
      expect(controller.turnPhase, AssistantTurnPhase.cancelled);
      expect(stop, findsNothing);
    });

    testWidgets(
        'settings failure while in Library preserves exact unsent input',
        (tester) async {
      final settings = _AgentConfigStore()..readGate = Completer<void>();
      final repo = _MemoryConversations();
      await sendFromDesktop(tester, repo, _UiTurnHarness(), settings);
      await tester.tap(library);
      await tester.pump();
      expect(find.byType(FileLibraryWorkspace), findsOneWidget);
      settings.encoded = null;
      settings.readGate!.complete();
      await tester.pumpAndSettle();
      await tester.tap(returnToAssistant);
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(composer).controller!.text,
          '  keep my input  ');
      expect(find.textContaining('请先在“我的”中配置'), findsWidgets);
      expect(repo.messages, isEmpty);
      await tester.tap(find.byKey(const ValueKey('u1-ux01-new-conversation')));
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(composer).controller!.text, isEmpty);
    });
  });

  testWidgets('sidebar restores unsent text for each saved conversation',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(1300, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final repo = _MemoryConversations();
    final turn = _UiTurnHarness();
    final ids = ['A', 'B'];
    var nextMessage = 0;
    final service = ConversationService(
      repository: repo,
      conversationIdFactory: () => ids.removeAt(0),
      messageIdFactory: () => 'message-${++nextMessage}',
    );
    for (final scope in [
      ConversationScope.global(),
      ConversationScope.learningSpace('project-deep'),
    ]) {
      await service.startWithUserMessage(scope: scope, content: 'Same title');
    }
    await tester.pumpWidget(MaterialApp(
      home: AssistantWorkspaceShell(
        facade: _facade(),
        conversationService: service,
        agentSettingsService: _agentSettingsService(),
        startAgentTurn: turn.start,
      ),
    ));
    await tester.pumpAndSettle();
    final composer = find.byKey(const ValueKey('u1-ux0-composer'));
    final controller = tester
        .widget<AssistantScreen>(find.byType(AssistantScreen))
        .conversationController;
    Future<void> open(String id, String expectedText) async {
      await tester.tap(find.byKey(ValueKey('c0-recent-$id')));
      await tester.pumpAndSettle();
      expect(controller.activeThread!.conversation.conversationId, id);
      expect(tester.widget<TextField>(composer).controller!.text, expectedText);
    }

    const textA = '  first line\nsecond line  ';
    await open('A', '');
    await tester.enterText(composer, textA);
    await open('B', '');
    await tester.enterText(composer, 'question for B');
    await open('A', textA);
    await tester.tap(find.byKey(const ValueKey('u1-ux01-new-conversation')));
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(composer).controller!.text, isEmpty);
    await tester.enterText(composer, 'temporary question');
    await open('A', textA);
    await open('B', 'question for B');
    expect(repo.messages, hasLength(2));
    await tester.tap(find.byKey(const ValueKey('u1-ux0-send')));
    await tester.pump();
    expect(repo.messages, hasLength(3));
    expect((repo.messages.last.conversationId, repo.messages.last.content),
        ('B', 'question for B'));
    final reply = await service.appendAssistantMessage(
        conversationId: 'B', content: 'synthetic reply');
    turn.complete(AgentTurnSuccess(assistantMessage: reply.message));
    await _pumpProjectedSuccess(tester, controller,
        count: 3, lastMessageId: reply.message.messageId);
    await open('A', textA);
    await open('B', '');
  });

  for (final (scopeChanged, visit) in [
    (true, 'B'),
    (true, 'A via B'),
    (true, 'A via draft'),
    (true, 'stay'),
    (false, 'B'),
    (false, 'stay'),
  ]) {
    testWidgets('delayed send scroll: scopeChanged=$scopeChanged, visit=$visit',
        (tester) async {
      await tester.binding.setSurfaceSize(const Size(1300, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final repo = _MemoryConversations();
      var nextMessage = 0;
      final ids = ['A', 'B'].iterator;
      final service = ConversationService(
        repository: repo,
        conversationIdFactory: () => ids.current,
        messageIdFactory: () => 'msg-${++nextMessage}',
        clock: () =>
            DateTime.utc(2026).add(Duration(milliseconds: nextMessage)),
      );
      while (ids.moveNext()) {
        await service.startWithUserMessage(
            scope: ConversationScope.global(),
            content: 'History ${ids.current}');
        for (var i = 1; i < 40; i++) {
          await service.appendAssistantMessage(
              conversationId: ids.current, content: 'History $i\nmore text');
        }
      }
      final settings = _AgentConfigStore();
      final turn = _UiTurnHarness();
      var turnStarts = 0;
      await tester.pumpWidget(MaterialApp(
          home: AssistantWorkspaceShell(
        facade: _facade(),
        conversationService: service,
        agentSettingsService: AgentSettingsService(
            configStore: settings, profileCatalog: _AgentProfiles()),
        startAgentTurn: ({required conversationId, required userMessageId}) {
          turnStarts++;
          return turn.session;
        },
      )));
      await tester.pumpAndSettle();
      final controller = tester
          .widget<AssistantScreen>(find.byType(AssistantScreen))
          .conversationController;
      Future<void> open(String id) async {
        await tester.tap(find.byKey(ValueKey('c0-recent-$id')));
        await tester.pumpAndSettle();
        expect(controller.activeThread!.conversation.conversationId, id);
      }

      await open('A');
      await tester.enterText(
          find.byKey(const ValueKey('u1-ux0-composer')), 'saved question');
      final preflight = settings.readGate = Completer<void>();
      await tester.tap(find.byKey(const ValueKey('u1-ux0-send')));
      await tester.pump();
      if (scopeChanged) {
        repo.conversations[0] = repo.conversations[0].withScope(
          scope: ConversationScope.learningSpace('project-deep'),
          updatedAt: repo.conversations[0].updatedAt,
        );
      }
      final recent = repo.nextRecentRead = _PendingRead<void>();
      preflight.complete();
      await tester.pump();
      expect(recent.started.isCompleted, isTrue);
      expect(repo.messages.last.content, 'saved question');
      expect(turnStarts, scopeChanged ? 0 : 1);
      if (scopeChanged) {
        expect(controller.errorMessage, contains('对话范围已变更'));
      } else {
        final reply = await service.appendAssistantMessage(
            conversationId: 'A', content: 'reply');
        turn.complete(AgentTurnSuccess(assistantMessage: reply.message));
        await _pumpProjectedSuccess(tester, controller,
            count: 42, lastMessageId: reply.message.messageId);
      }
      if (visit == 'B' || visit == 'A via B') await open('B');
      if (visit == 'A via draft') {
        await tester.tap(find.byKey(const ValueKey('u1-ux0-new-conversation')));
        await tester.pumpAndSettle();
        expect(controller.isDraft, isTrue);
      }
      if (visit.startsWith('A via')) await open('A');
      await tester.drag(_timeline, const Offset(0, 440));
      await tester.pumpAndSettle();
      final before = _timelinePosition(tester).pixels;
      expect(before, greaterThan(120));
      recent.result.complete();
      await tester.pump();
      await tester.pumpAndSettle();
      expect(_timelinePosition(tester).pixels,
          closeTo(visit == 'stay' ? 0 : before, 1));
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('delayed send scroll follows a draft through its first save',
      (tester) async {
    final repo = _MemoryConversations();
    await tester.pumpWidget(MaterialApp(
        home: AssistantWorkspaceShell(
      facade: _facade(),
      conversationService: _conversationService(repo: repo),
      agentSettingsService: _agentSettingsService(),
      startAgentTurn: _failedAgentTurn,
    )));
    await tester.pumpAndSettle();
    final recent = repo.nextRecentRead = _PendingRead<void>();
    final content = List.generate(50, (i) => 'Paragraph $i').join('\n\n');
    await tester.enterText(
        find.byKey(const ValueKey('u1-ux0-composer')), content);
    await tester.tap(find.byKey(const ValueKey('u1-ux0-send')));
    await tester.pumpAndSettle();
    expect(recent.started.isCompleted, isTrue);
    expect(repo.messages.single.content, content);
    await tester.drag(_timeline, const Offset(0, 440));
    await tester.pumpAndSettle();
    expect(_timelinePosition(tester).pixels, greaterThan(120));
    recent.result.complete();
    await tester.pump();
    await tester.pumpAndSettle();
    expect(_timelinePosition(tester).pixels, closeTo(0, 1));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final historyCount in [1, 30]) {
    for (final followLatest in [false, true]) {
      testWidgets(
          'long transient terminal: history=$historyCount follow=$followLatest',
          (tester) async {
        await tester.binding.setSurfaceSize(const Size(1300, 800));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final facade = _facade();
        final turn = _UiTurnHarness();
        final controller = ConversationController(
            _conversationService(repo: _MemoryConversations()),
            agentSettingsService: _agentSettingsService(),
            startAgentTurn: turn.start);
        final spaces = LearningSpacesController(facade);
        final files = FileLibraryController(facade);
        addTearDown(controller.dispose);
        addTearDown(spaces.dispose);
        addTearDown(files.dispose);
        await controller.send('synthetic');
        controller.activeThread = _syntheticHistory(historyCount);
        await tester.pumpWidget(MaterialApp(
            home: AssistantScreen(
                spacesController: spaces,
                fileController: files,
                conversationController: controller,
                showGlobalMenu: false)));
        final text = List.generate(100, (i) => 'Synthetic line $i').join('\n');
        turn.events.add(AgentTurnTextDelta(text));
        await tester.pumpAndSettle();
        if (!followLatest) {
          await tester.drag(_timeline, const Offset(0, 440));
          await tester.pumpAndSettle();
        }
        final transient =
            find.byKey(const ValueKey<String>('a0-transient-assistant'));
        final before = tester
            .getTopLeft(find.descendant(
                of: transient, matching: find.byType(AssistantContentRenderer)))
            .dy;
        final pixels = _timelinePosition(tester).pixels;
        expect(pixels, followLatest ? 0 : greaterThan(120));
        turn.complete(AgentTurnSuccess(
            assistantMessage: ConversationMessage(
                messageId: 'history-${historyCount + 1}',
                conversationId: 'conversation-test',
                sequence: historyCount + 1,
                role: ConversationMessageRole.assistant,
                content: text,
                createdAt: DateTime.utc(2026))));
        await _pumpProjectedSuccess(tester, controller,
            count: historyCount + 1,
            lastMessageId: 'history-${historyCount + 1}');
        debugPrint(
            'TERMINAL_ANCHOR beforeY=$before beforePixels=$pixels afterPixels=${_timelinePosition(tester).pixels} phase=${controller.turnPhase} count=${controller.activeThread!.messages.length}');
        final persisted = find
            .byKey(ValueKey<String>('c0-message-history-${historyCount + 1}'));
        final after = tester
            .getTopLeft(find.descendant(
                of: persisted, matching: find.byType(AssistantContentRenderer)))
            .dy;
        debugPrint(
            'TERMINAL_ANCHOR beforeY=$before afterY=$after beforePixels=$pixels afterPixels=${_timelinePosition(tester).pixels}');
        expect(controller.activeThread!.messages.last.content, text);
        if (followLatest) {
          expect(_timelinePosition(tester).extentBefore, 0);
        } else {
          expect(after, closeTo(before, 1));
          expect(_timelinePosition(tester).extentBefore, greaterThan(120));
        }
        await tester.pumpWidget(const SizedBox.shrink());
      });
    }
  }
  testWidgets('1000 histories build lazily and pure deltas rebuild no history',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(1300, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final facade = _facade();
    final turn = _UiTurnHarness();
    final controller = ConversationController(
      _conversationService(repo: _MemoryConversations()),
      agentSettingsService: _agentSettingsService(),
      startAgentTurn: turn.start,
    );
    final prepared = _PreparedAssistantPresentation(
      spacesController: LearningSpacesController(facade),
      fileController: FileLibraryController(facade),
      conversationController: controller,
    );
    addTearDown(prepared.dispose);
    await controller.send('synthetic');
    controller.activeThread = _syntheticHistory(1000);
    var created = 0;
    var historyBuilds = 0;
    AssistantScreen.debugOnMessageItemCreated = () => created++;
    final oldRebuildHook = debugOnRebuildDirtyWidget;
    debugOnRebuildDirtyWidget = (element, builtOnce) {
      if (element.widget.runtimeType.toString() == '_MessageBubble') {
        historyBuilds++;
      }
      oldRebuildHook?.call(element, builtOnce);
    };
    addTearDown(() {
      AssistantScreen.debugOnMessageItemCreated = null;
      debugOnRebuildDirtyWidget = oldRebuildHook;
    });
    await tester.pumpWidget(MaterialApp(
        home: AssistantScreen(
      spacesController: prepared.spacesController,
      fileController: prepared.fileController,
      conversationController: controller,
      showGlobalMenu: false,
    )));
    await tester.pumpAndSettle();
    final initialCreated = created;
    final initialRendered =
        find.byType(AssistantContentRenderer).evaluate().length;
    final viewport = tester.getRect(_timeline);
    final initialVisible = find
        .byType(AssistantContentRenderer)
        .evaluate()
        .where(
          (element) =>
              tester.getRect(find.byWidget(element.widget)).overlaps(viewport),
        )
        .length;
    expect(initialCreated, inInclusiveRange(1, 40));
    expect(initialRendered, inInclusiveRange(1, 40));
    expect(find.byKey(const ValueKey<String>('c0-message-history-1000')),
        findsOneWidget);
    expect(find.byKey(const ValueKey<String>('c0-message-history-1')),
        findsNothing);
    turn.events.add(const AgentTurnTextDelta('start;'));
    await tester.pumpAndSettle();
    final beforeCreated = created;
    final beforeBuilds = historyBuilds;
    final chunks = List.generate(1000, (i) => '$i;');
    for (var batch = 0; batch < 10; batch++) {
      for (final chunk in chunks.skip(batch * 100).take(100)) {
        turn.events.add(AgentTurnTextDelta(chunk));
      }
      await tester.pump();
    }
    expect(controller.transientAssistantText, 'start;${chunks.join()}');
    expect(find.text('start;${chunks.join()}'), findsOneWidget);
    expect(created - beforeCreated, 0);
    expect(historyBuilds - beforeBuilds, 0);
    debugPrint('ASSISTANT_METRICS history=1000 initialCreated=$initialCreated '
        'initialRendered=$initialRendered initialVisible=$initialVisible deltas=1000 frames=10 '
        'deltaHistoryCreated=${created - beforeCreated} deltaHistoryBuilds=${historyBuilds - beforeBuilds}');
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('short history stays top aligned in chronological order',
      (tester) async {
    final facade = _facade();
    final controller = ConversationController(_conversationService(),
        agentSettingsService: _agentSettingsService(),
        startAgentTurn: _failedAgentTurn)
      ..activeThread = _syntheticHistory(2, hasMoreBefore: true);
    final spaces = LearningSpacesController(facade);
    final files = FileLibraryController(facade);
    addTearDown(controller.dispose);
    addTearDown(spaces.dispose);
    addTearDown(files.dispose);
    await tester.pumpWidget(MaterialApp(
        home: AssistantScreen(
      spacesController: spaces,
      fileController: files,
      conversationController: controller,
      showGlobalMenu: false,
    )));
    await tester.pumpAndSettle();
    final title = tester.getTopLeft(find.text('Synthetic history')).dy;
    expect(title, closeTo(76 + 28, 1));
    final older = tester
        .getTopLeft(
            find.byKey(const ValueKey<String>('c0-load-older-messages')))
        .dy;
    final first = tester
        .getTopLeft(find.byKey(const ValueKey<String>('c0-message-history-1')))
        .dy;
    final second = tester
        .getTopLeft(find.byKey(const ValueKey<String>('c0-message-history-2')))
        .dy;
    expect(title, lessThan(older));
    expect(older, lessThan(first));
    expect(first, lessThan(second));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
      'older-message button preserves the first visible message after prepend',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(1300, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final facade = _facade();
    final repository = _MemoryConversations()
      ..olderPage = _syntheticHistory(50);
    final controller = ConversationController(
        _conversationService(repo: repository),
        agentSettingsService: _agentSettingsService(),
        startAgentTurn: _failedAgentTurn)
      ..activeThread =
          _syntheticHistory(30, firstSequence: 51, hasMoreBefore: true);
    final spaces = LearningSpacesController(facade);
    final files = FileLibraryController(facade);
    addTearDown(controller.dispose);
    addTearDown(spaces.dispose);
    addTearDown(files.dispose);
    await tester.pumpWidget(MaterialApp(
        home: AssistantScreen(
      spacesController: spaces,
      fileController: files,
      conversationController: controller,
      showGlobalMenu: false,
    )));
    await tester.pumpAndSettle();
    final older = find.byKey(const ValueKey<String>('c0-load-older-messages'));
    await tester.scrollUntilVisible(older, 500,
        scrollable:
            find.descendant(of: _timeline, matching: find.byType(Scrollable)));
    await tester.pumpAndSettle();
    final anchor = find.byKey(const ValueKey<String>('c0-message-history-51'));
    final before = tester.getTopLeft(anchor).dy;
    await tester.tap(older);
    await tester.pumpAndSettle();
    expect(controller.activeThread!.messages, hasLength(80));
    expect(tester.getTopLeft(anchor).dy, closeTo(before, 1));
    expect(find.byKey(const ValueKey<String>('c0-message-history-80')),
        findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('an older page continues when only AssistantScreen is removed',
      (tester) async {
    final page = Completer<ConversationThreadSlice>();
    final repository = _MemoryConversations()..olderPage = page.future;
    final controller = ConversationController(
        _conversationService(repo: repository),
        agentSettingsService: _agentSettingsService(),
        startAgentTurn: _failedAgentTurn)
      ..activeThread =
          _syntheticHistory(2, firstSequence: 3, hasMoreBefore: true);
    final facade = _facade();
    final spaces = LearningSpacesController(facade);
    final files = FileLibraryController(facade);
    addTearDown(controller.dispose);
    addTearDown(spaces.dispose);
    addTearDown(files.dispose);
    final screen = MaterialApp(
        home: AssistantScreen(
      spacesController: spaces,
      fileController: files,
      conversationController: controller,
      showGlobalMenu: false,
    ));
    await tester.pumpWidget(screen);
    await tester.pumpAndSettle();
    final older = find.byKey(const ValueKey('c0-load-older-messages'));
    await tester.ensureVisible(older);
    await tester.tap(older);
    await tester.pump();
    expect(tester.widget<TextButton>(older).onPressed, isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    page.complete(_syntheticHistory(2));
    await tester.pump();
    expect(
        controller.activeThread!.messages.map((m) => m.sequence), [1, 2, 3, 4]);
    expect(controller.isLoadingOlder, isFalse);
    await tester.pumpWidget(screen);
    await tester.pumpAndSettle();
    expect(older, findsNothing);
    expect(find.byKey(const ValueKey('c0-message-history-1')), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
      'queued old-controller text and scroll callbacks cannot alter replacement screen',
      (tester) async {
    final facade = _facade();
    final turn = _UiTurnHarness();
    final oldController = ConversationController(
        _conversationService(repo: _MemoryConversations()),
        agentSettingsService: _agentSettingsService(),
        startAgentTurn: turn.start);
    final replacement = ConversationController(_conversationService(),
        agentSettingsService: _agentSettingsService(),
        startAgentTurn: _failedAgentTurn)
      ..activeThread = _syntheticHistory(2);
    final spaces = LearningSpacesController(facade);
    final files = FileLibraryController(facade);
    addTearDown(oldController.dispose);
    addTearDown(replacement.dispose);
    addTearDown(spaces.dispose);
    addTearDown(files.dispose);
    Widget screen(ConversationController controller) => MaterialApp(
            home: AssistantScreen(
          spacesController: spaces,
          fileController: files,
          conversationController: controller,
          showGlobalMenu: false,
        ));
    await oldController.send('old question');
    oldController.activeThread = _syntheticHistory(1000);
    await tester.pumpWidget(screen(oldController));
    turn.events.add(const AgentTurnTextDelta('old queued text'));
    await tester.pumpWidget(screen(replacement));
    await tester.pumpAndSettle();
    expect(find.text('old queued text'), findsNothing);
    expect(find.text('Synthetic history'), findsOneWidget);
    expect(_timelinePosition(tester).pixels, 0);
    turn.events.add(const AgentTurnTextDelta('more old text'));
    await tester.pumpAndSettle();
    expect(find.textContaining('old text'), findsNothing);
    expect(
        tester.getTopLeft(find.text('Synthetic history')).dy, closeTo(104, 1));
    await tester.pumpWidget(const SizedBox.shrink());
    turn.events.add(const AgentTurnTextDelta('after screen disposal'));
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets('reading anchor survives streaming growth and older-page prepend',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(1300, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final facade = _facade();
    final repository = _MemoryConversations();
    final turn = _UiTurnHarness();
    final controller = ConversationController(
        _conversationService(repo: repository),
        agentSettingsService: _agentSettingsService(),
        startAgentTurn: turn.start);
    final spaces = LearningSpacesController(facade);
    final files = FileLibraryController(facade);
    addTearDown(controller.dispose);
    addTearDown(spaces.dispose);
    addTearDown(files.dispose);
    await controller.send('synthetic');
    controller.activeThread =
        _syntheticHistory(30, firstSequence: 51, hasMoreBefore: true);
    await tester.pumpWidget(MaterialApp(
        home: AssistantScreen(
      spacesController: spaces,
      fileController: files,
      conversationController: controller,
      showGlobalMenu: false,
    )));
    turn.events.add(const AgentTurnTextDelta('first'));
    await tester.pumpAndSettle();
    await tester.drag(_timeline, const Offset(0, 440));
    await tester.pumpAndSettle();
    final anchorKey = tester.widget(_visibleHistory(tester)).key!;
    final anchor = find.byKey(anchorKey);
    final originalY = tester.getTopLeft(anchor).dy;
    expect(_timelinePosition(tester).extentBefore, greaterThan(120));
    turn.events
        .add(AgentTurnTextDelta(List.filled(8, '\ngrowing reply').join()));
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(anchor).dy, closeTo(originalY, 1));
    repository.olderPage = _syntheticHistory(50);
    await controller.loadOlderMessages();
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(anchor).dy, closeTo(originalY, 1));
    expect(controller.activeThread!.messages, hasLength(80));
    expect(_timelinePosition(tester).extentBefore, greaterThan(120));
    final finalText = controller.transientAssistantText;
    turn.complete(AgentTurnSuccess(
        assistantMessage: ConversationMessage(
      messageId: 'history-81',
      conversationId: 'conversation-test',
      sequence: 81,
      role: ConversationMessageRole.assistant,
      content: finalText,
      createdAt: DateTime.utc(2026),
    )));
    await _pumpProjectedSuccess(tester, controller,
        count: 81, lastMessageId: 'history-81');
    debugPrint(
        'TERMINAL_HISTORY_ANCHOR beforeY=$originalY afterY=${tester.getTopLeft(anchor).dy}');
    expect(tester.getTopLeft(anchor).dy, closeTo(originalY, 1));
    await tester.scrollUntilVisible(find.text('Synthetic history'), 600,
        scrollable:
            find.descendant(of: _timeline, matching: find.byType(Scrollable)));
    await tester.pumpAndSettle();
    expect(find.text('Synthetic history'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('RWD Assistant keeps its draft across the sidebar breakpoint',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(1024, 768));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.lightTheme,
      home: AssistantWorkspaceShell(
        facade: _facade(),
        conversationService: _conversationService(),
        agentSettingsService: _agentSettingsService(),
        startAgentTurn: _failedAgentTurn,
      ),
    ));
    await tester.pumpAndSettle();
    final composer = find.byKey(const ValueKey('u1-ux0-composer'));
    await tester.enterText(composer, 'unsent resize draft');
    final state = tester.state(find.byType(AssistantScreen));
    for (final width in [360.0, 540.0, 768.0, 1024.0, 1260.0, 1700.0]) {
      await tester.binding.setSurfaceSize(Size(width, 768));
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(composer).controller!.text,
          'unsent resize draft',
          reason: 'draft at $width');
      expect(tester.state(find.byType(AssistantScreen)), same(state));
      expect(composer.hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('RWD desktop Library stays open when the global sidebar folds',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(1260, 768));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.lightTheme,
      home: AssistantWorkspaceShell(
        facade: _facade(),
        conversationService: _conversationService(),
        agentSettingsService: _agentSettingsService(),
        startAgentTurn: _failedAgentTurn,
      ),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('u1-ux01-open-file-library')));
    await tester.pumpAndSettle();
    final search = find.byKey(const ValueKey('u1-ux01-file-search'));
    await tester.enterText(search, 'notes');
    for (final width in [768.0, 360.0, 1024.0, 1700.0, 540.0]) {
      await tester.binding.setSurfaceSize(Size(width, 768));
      await tester.pumpAndSettle();
      expect(find.byType(FileLibraryWorkspace), findsOneWidget);
      final editable =
          find.descendant(of: search, matching: find.byType(EditableText));
      expect(tester.widget<EditableText>(editable).controller.text, 'notes');
      expect(find.text('notes.md').hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
    }
    await tester
        .tap(find.byKey(const ValueKey('u1-workspace-return-assistant')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('u1-ux0-open-drawer')));
    await tester.pumpAndSettle();
    expect(find.byType(GlobalSidebar), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  group('File Library write ownership', () {
    const file = 'file-notes';
    const papers = 'folder-papers';
    const archive = 'folder-archive';
    const space = 'project-deep';
    const otherSpace = 'project-other';
    late _Files files;
    late _Folders folders;
    late _Projects projects;
    late _FileWrites writes;
    late _Ingestion ingestion;
    late U1WorkspaceFacade facade;

    setUp(() {
      writes = _FileWrites();
      files = _Files();
      ingestion = _Ingestion(files, writes);
      folders = _Folders(files, writes: writes);
      projects = _Projects(fileWrites: writes);
      facade = _facade(
        files: files,
        folders: folders,
        projects: projects,
        ingestion: ingestion,
        deletion: _Deletion(files, writes: writes),
      );
      folders.values[archive] = LibraryFolder(
        folderId: archive,
        displayName: '归档',
        createdAt: DateTime.utc(2026),
      );
      projects.projects[otherSpace] = Project(
        projectId: otherSpace,
        displayName: '第二空间',
        createdAt: DateTime.utc(2026),
      );
    });

    // Every list refresh starts at listFolders; every file detail starts at findById.
    Object reads() => (folders.listReads, files.detailReads);

    group('controller', () {
      late _CountingFileLibraryController library;
      late bool disposed;
      setUp(() async {
        disposed = false;
        library = _CountingFileLibraryController(facade);
        await library.selectFolder(papers);
        await library.select(file);
      });
      void disposeOwner() {
        library.dispose();
        disposed = true;
      }

      tearDown(() {
        if (!disposed) disposeOwner();
      });

      Object projection() => (
            library.view,
            library.selectedFolderId,
            library.currentSelection,
            library.selectedDetail,
            library.artifactState,
            library.lastDeletionResult,
            library.errorMessage,
            library.detailErrorMessage,
            library.listErrorMessage,
            library.folders,
            library.files,
            library.spaces,
            library.notifications,
          );

      Future<Object?> relate(String target, {required bool attach}) async {
        await library.setProjectRelation(
            fileId: file, projectId: target, attached: attach);
        return null;
      }

      final cases =
          <(String, Future<Object?> Function(), Object?, bool Function())>[
        (
          'create folder',
          () async => (await library.createFolder('新增'))?.displayName,
          '新增',
          () => folders.values['folder-created']?.displayName == '新增'
        ),
        (
          'rename folder',
          () => library.renameFolder(papers, '改名'),
          true,
          () => folders.values[papers]?.displayName == '改名'
        ),
        (
          'delete selected folder',
          () => library.deleteFolder(papers),
          true,
          () => !folders.values.containsKey(papers)
        ),
        (
          'move into folder',
          () => library.moveFile(fileId: file, folderId: archive),
          true,
          () => folders.memberships[file] == archive
        ),
        (
          'remove from folder',
          () => library.moveFile(fileId: file),
          true,
          () => !folders.memberships.containsKey(file)
        ),
        (
          'ingest',
          () => library.ingest(
              externalPath: 'picked.txt', displayName: 'picked.txt'),
          true,
          () => files.values['file-picked-1']?.displayName == 'picked.txt'
        ),
        (
          'permanently delete',
          () => library.deleteFile(file),
          true,
          () => !files.values.containsKey(file)
        ),
        (
          'attach to space',
          () => relate(otherSpace, attach: true),
          null,
          () => projects.files[otherSpace]?.contains(file) == true
        ),
        (
          'detach from space',
          () => relate(space, attach: false),
          null,
          () => !projects.files[space]!.contains(file)
        ),
      ];
      for (final (name, start, success, committed) in cases) {
        final failure = success == true ? false : null;
        for (final fails in [false, true]) {
          test('$name settles after disposal (failure=$fails)', () async {
            final gate = writes.next = _PendingRead<void>();
            final result = start();
            await gate.started.future;
            expect(committed(), isFalse);
            final previous = projection();
            final previousReads = reads();
            disposeOwner();
            if (fails) {
              gate.result.completeError(StateError('synthetic write failure'));
            } else {
              gate.result.complete();
            }
            expect(await result, fails ? failure : success);
            // Also let any uncaught error on a secondary Future reach the test zone.
            await Future<void>.delayed(Duration.zero);
            expect(committed(), !fails);
            expect(await start(), failure);
            expect(writes.calls, 1);
            expect(library.isFileDeletionPending(file), isFalse);
            expect(projection(), previous);
            expect(reads(), previousReads);
          });
        }

        test('$name reports a live failure and retries', () async {
          final gate = writes.next = _PendingRead<void>();
          final result = start();
          await gate.started.future;
          gate.result.completeError(StateError('synthetic write failure'));
          expect(await result, failure);
          expect(library.errorMessage, isNotEmpty);
          expect(library.errorMessage, isNot(contains('synthetic')));
          expect(committed(), isFalse);
          expect(await start(), success);
          expect(committed(), isTrue);
          expect(writes.calls, 2);
          expect(library.errorMessage, isNull);
        });
      }

      for (final move in [false, true]) {
        for (final fails in [false, true]) {
          test(
              'in-flight detail refresh settles after disposal (move=$move, failure=$fails)',
              () async {
            final detail = files.pendingFile = _PendingRead<LibraryFile?>();
            final result = move
                ? library.moveFile(fileId: file)
                : relate(space, attach: false);
            await detail.started.future;
            expect(writes.calls, 1);
            expect(
                move
                    ? folders.memberships.containsKey(file)
                    : projects.files[space]!.contains(file),
                isFalse);
            final previous = projection();
            final previousReads = reads();
            disposeOwner();
            if (fails) {
              detail.result
                  .completeError(StateError('synthetic detail failure'));
            } else {
              detail.result.complete(files.values[file]);
            }
            expect(await result, move ? !fails : null);
            expect(projection(), previous);
            expect(reads(), previousReads);
          });
        }
      }
    });

    Finder key(String id) => find.byKey(ValueKey(id));

    Future<void> openUploadPicker(
      WidgetTester tester,
      FileLibraryController library, [
      LibraryFilePicker? picker,
    ]) async {
      await tester.pumpWidget(MaterialApp(
        home: FileLibraryWorkspace(controller: library, pickFile: picker),
      ));
      await tester.tap(key('u1-library-add-menu'));
      await tester.pumpAndSettle();
      await tester.tap(key('u1-add-library-file'));
      await tester.pumpAndSettle();
    }

    group('upload selection', () {
      late FileLibraryController library;
      // Widget tests start without a registered platform picker.
      setUpAll(FilePickerIO.registerWith);
      setUp(() => library = FileLibraryController(facade));
      tearDown(() {
        if (!library.isDisposed) library.dispose();
      });

      Future<void> pick(
          WidgetTester tester, FilePickerResult? selection) async {
        final previous = FilePicker.platform;
        final picker = _UploadPicker(selection);
        FilePicker.platform = picker;
        addTearDown(() => FilePicker.platform = previous);
        await openUploadPicker(tester, library);
        expect(picker.multipleRequests, [true]);
      }

      PlatformFile cachedFile(String? identifier) => PlatformFile(
            path: 'cache/notes.txt',
            name: 'notes.txt',
            size: 3,
            identifier: identifier,
          );

      for (final (reason, firstSource, lastSource) in [
        ('conflicting identifiers', 'source-a', 'source-b'),
        ('missing first identifier', null, 'source-b'),
        ('missing last identifier', 'source-a', null),
        ('blank identifiers', ' ', ' '),
      ]) {
        testWidgets('skips the whole shared cache path with $reason',
            (tester) async {
          await pick(
              tester,
              FilePickerResult([
                cachedFile(firstSource),
                PlatformFile(path: 'kept.txt', name: 'kept.txt', size: 3),
                cachedFile(firstSource),
                cachedFile(lastSource),
              ]));
          expect(ingestion.paths, ['kept.txt']);
          expect(library.files.any((file) => file.displayName == 'kept.txt'),
              isTrue);
          expect(folders.listReads, 1);
          expect(find.text('已添加 1 个文件，已知失败 3 个'), findsOneWidget);
        }, variant: TargetPlatformVariant.only(TargetPlatform.android));
      }

      testWidgets('accepts a shared cache path for the same identified source',
          (tester) async {
        await pick(
            tester,
            FilePickerResult([
              cachedFile('source-a'),
              cachedFile('source-a'),
            ]));
        expect(ingestion.paths, ['cache/notes.txt', 'cache/notes.txt']);
        expect(folders.listReads, 1);
        expect(find.text('已添加 2 个文件'), findsOneWidget);
      }, variant: TargetPlatformVariant.only(TargetPlatform.android));

      testWidgets('handles repeated desktop paths without a mobile identifier',
          (tester) async {
        await pick(
            tester,
            FilePickerResult([
              PlatformFile(path: 'same/notes.txt', name: 'notes.txt', size: 3),
              PlatformFile(path: 'other/notes.txt', name: 'notes.txt', size: 3),
              PlatformFile(path: 'same/notes.txt', name: 'notes.txt', size: 3),
            ]));
        expect(ingestion.paths, ['other/notes.txt']);
        expect(find.text('已添加 1 个文件，已知失败 2 个'), findsOneWidget);
      }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

      testWidgets('reports just the two delivered successes at distinct paths',
          (tester) async {
        await pick(
            tester,
            FilePickerResult([
              PlatformFile(path: 'first/notes.txt', name: 'notes.txt', size: 3),
              PlatformFile(path: 'last/notes.txt', name: 'notes.txt', size: 3),
            ]));
        expect(ingestion.paths, ['first/notes.txt', 'last/notes.txt']);
        final added =
            library.files.where((file) => file.displayName == 'notes.txt');
        expect(added.map((file) => file.fileId).toSet(), hasLength(2));
        expect(folders.listReads, 1);
        final snack = find.byType(SnackBar);
        expect(find.descendant(of: snack, matching: find.text('已添加 2 个文件')),
            findsOneWidget);
        expect(find.descendant(of: snack, matching: find.textContaining('失败')),
            findsNothing);
      },
          variant: const TargetPlatformVariant(
              {TargetPlatform.android, TargetPlatform.windows}));

      for (final missingPath in [false, true]) {
        testWidgets(
            'keeps two same-name files when the middle item fails (missing path=$missingPath)',
            (tester) async {
          ingestion.unreadablePath = 'unreadable.txt';
          final first = writes.next = _PendingRead<void>();
          await pick(
              tester,
              FilePickerResult([
                PlatformFile(
                    path: 'first/notes.txt', name: 'notes.txt', size: 3),
                PlatformFile(
                    path: missingPath ? null : 'unreadable.txt',
                    name: 'unreadable.txt',
                    size: 3),
                PlatformFile(
                    path: 'last/notes.txt', name: 'notes.txt', size: 3),
              ]));
          expect(first.started.isCompleted, isTrue);
          expect(ingestion.paths, ['first/notes.txt']);
          expect(folders.listReads, 0);
          first.result.complete();
          await tester.pumpAndSettle();
          expect(ingestion.paths, [
            'first/notes.txt',
            if (!missingPath) 'unreadable.txt',
            'last/notes.txt'
          ]);
          expect(folders.listReads, 1);
          final added =
              library.files.where((file) => file.displayName == 'notes.txt');
          expect(added.map((file) => file.fileId).toSet(), hasLength(2));
          expect(find.text('已添加 2 个文件，已知失败 1 个'), findsOneWidget);
          expect(tester.takeException(), isNull);
        });
      }

      for (final selection in [null, FilePickerResult([])]) {
        testWidgets(
            'cancels without writes or refresh (null=${selection == null})',
            (tester) async {
          await pick(tester, selection);
          expect(writes.calls, 0);
          expect(folders.listReads, 0);
          expect(find.byType(SnackBar), findsNothing);
        });
      }

      for (final (path, expectedWrites, feedback) in [
        ('picked.txt', 1, '文件已添加到“未分类”'),
        ('unreadable.txt', 1, '无法添加文件，请确认文件可读取后重试'),
        (null, 0, '无法读取所选文件'),
        ('', 0, '无法读取所选文件'),
        ('  ', 0, '无法读取所选文件'),
      ]) {
        testWidgets('preserves single-file feedback (path=$path)',
            (tester) async {
          ingestion.unreadablePath = 'unreadable.txt';
          await pick(
              tester,
              FilePickerResult([
                PlatformFile(path: path, name: 'picked.txt', size: 3),
              ]));
          expect(writes.calls, expectedWrites);
          expect(folders.listReads, path == 'picked.txt' ? 1 : 0);
          expect(
              find.descendant(
                  of: find.byType(SnackBar), matching: find.text(feedback)),
              findsOneWidget);
        });
      }

      for (final fails in [false, true]) {
        testWidgets('disposal settles only the submitted file (failure=$fails)',
            (tester) async {
          final first = writes.next = _PendingRead<void>();
          await pick(
              tester,
              FilePickerResult([
                PlatformFile(path: 'first.txt', name: 'first.txt', size: 3),
                PlatformFile(path: 'second.txt', name: 'second.txt', size: 3),
              ]));
          expect(first.started.isCompleted, isTrue);
          library.dispose();
          if (fails) {
            first.result.completeError(StateError('synthetic write failure'));
          } else {
            first.result.complete();
          }
          await tester.pumpAndSettle();
          expect(ingestion.paths, ['first.txt']);
          expect(files.values.containsKey('file-picked-1'), !fails);
          expect(folders.listReads, 0);
          expect(find.byType(SnackBar), findsNothing);
          expect(tester.takeException(), isNull);
        });
      }
    });

    FileLibraryController currentLibrary(WidgetTester tester) => tester
        .widget<FileLibraryWorkspace>(find.byType(FileLibraryWorkspace))
        .controller;

    Future<ValueNotifier<bool>> openShellLibrary(WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1300, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final showShell = ValueNotifier(true);
      addTearDown(showShell.dispose);
      await tester.pumpWidget(MaterialApp(
        theme: AppTheme.lightTheme,
        home: ValueListenableBuilder<bool>(
          valueListenable: showShell,
          builder: (_, visible, child) =>
              visible ? child! : const SizedBox.shrink(),
          child: AssistantWorkspaceShell(
            facade: facade,
            conversationService: _conversationService(),
            agentSettingsService: _agentSettingsService(),
            startAgentTurn: _failedAgentTurn,
          ),
        ),
      ));
      await tester.pumpAndSettle();
      await tester.tap(key('u1-ux01-open-file-library'));
      await tester.pumpAndSettle();
      return showShell;
    }

    for (final dispose in [false, true]) {
      testWidgets(
          'picker returns after workspace unmount (owner disposed=$dispose)',
          (tester) async {
        final library = FileLibraryController(facade);
        final picker = _PendingRead<FilePickerResult?>();
        await openUploadPicker(tester, library, picker.read);
        expect(picker.started.isCompleted, isTrue);
        await tester.pumpWidget(const SizedBox.shrink());
        final before = reads();
        if (dispose) library.dispose();
        picker.result.complete(FilePickerResult([
          PlatformFile(path: 'picked.txt', name: 'picked.txt', size: 3),
        ]));
        await tester.pumpAndSettle();
        expect(writes.calls, dispose ? 0 : 1);
        expect(files.values.containsKey('file-picked-1'), !dispose);
        if (dispose) {
          expect(reads(), before);
        } else {
          expect(library.files.any((item) => item.fileId == 'file-picked-1'),
              isTrue);
          library.dispose();
        }
        expect(tester.takeException(), isNull);
      });

      testWidgets(
          'submitted folder creation outlives its workspace (shell disposed=$dispose)',
          (tester) async {
        final showShell = await openShellLibrary(tester);
        final library = currentLibrary(tester);
        final gate = writes.next = _PendingRead<void>();
        await tester.tap(key('u1-library-add-menu'));
        await tester.pumpAndSettle();
        await tester.tap(key('f0-1-create-folder'));
        await tester.pumpAndSettle();
        await tester.enterText(key('f0-1-folder-name-input'), '新增');
        await tester.tap(key('f0-1-folder-name-save'));
        await tester.pumpAndSettle();
        expect(gate.started.isCompleted, isTrue);
        if (dispose) {
          showShell.value = false;
          await tester.pumpAndSettle();
          expect(library.isDisposed, isTrue);
        } else {
          await tester.tap(key('u1-workspace-return-assistant'));
          await tester.pumpAndSettle();
          expect(find.byType(AssistantScreen), findsOneWidget);
        }
        final before = folders.listReads;
        gate.result.complete();
        await tester.pumpAndSettle();
        expect(writes.calls, 1);
        expect(folders.values['folder-created']?.displayName, '新增');
        expect(folders.listReads, before + (dispose ? 0 : 1));
        expect(library.folders.any((item) => item.folderId == 'folder-created'),
            !dispose);
        if (!dispose) {
          await tester.tap(key('u1-ux01-open-file-library'));
          await tester.pumpAndSettle();
          expect(find.text('新增'), findsOneWidget);
        }
        expect(tester.takeException(), isNull);
      });
    }

    for (final fails in [false, true]) {
      testWidgets(
          'mounted detail drops the disposed owner\'s delete result (failure=$fails)',
          (tester) async {
        final showShell = await openShellLibrary(tester);
        final library = currentLibrary(tester);
        await tester.tap(key('u1-ux01-file-file-notes'));
        await tester.pumpAndSettle();
        final gate = writes.next = _PendingRead<void>();
        final delete = key('dm-d5-delete-library-file');
        await tester.ensureVisible(delete);
        await tester.tap(delete);
        await tester.pumpAndSettle();
        await tester.tap(key('dm-d5-confirm-delete-library-file'));
        await tester.pumpAndSettle();
        expect(gate.started.isCompleted, isTrue);

        showShell.value = false;
        await tester.pumpAndSettle();
        expect(library.isDisposed, isTrue);
        expect(find.text('文件详情'), findsOneWidget);
        final before = reads();
        if (fails) {
          gate.result.completeError(StateError('late delete'));
        } else {
          gate.result.complete();
        }
        await tester.pumpAndSettle();
        expect(writes.calls, 1);
        expect(files.values.containsKey(file), fails);
        expect(reads(), before);
        expect(find.text('文件详情'), findsOneWidget);
        expect(find.byType(SnackBar), findsNothing);
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets(
        'Profile library owns writes across a detail pop until the library route pops',
        (tester) async {
      final ports = _UnusedMainPorts();
      await tester.binding.setSurfaceSize(const Size(1000, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(MaterialApp(
        theme: AppTheme.lightTheme,
        home: activityWidgetDependencies(
            exam: ports,
            child: MainScreen(
              u1WorkspaceFacade: facade,
              conversationService: _conversationService(),
              agentSettingsService: _agentSettingsService(),
              startAgentTurn: _failedAgentTurn,
              appearanceSettings: AppearanceSettingsService(ports),
              profileStudyStatsQuery: ProfileStudyStatsQuery(() async => {}),
            )),
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.descendant(
          of: find.byType(BottomNavigationBar), matching: find.text('我的')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(key('profile-file-library-row'));
      await tester.tap(key('profile-file-library-row'));
      await tester.pumpAndSettle();
      final library = currentLibrary(tester);
      await tester.tap(key('u1-ux01-file-file-notes'));
      await tester.pumpAndSettle();
      final unlink = writes.next = _PendingRead<void>();
      final toggle = key('u1-file-space-$space');
      await tester.ensureVisible(toggle);
      await tester.tap(toggle);
      await tester.pump();
      expect(unlink.started.isCompleted, isTrue);
      await tester.pageBack();
      await tester.pumpAndSettle();
      unlink.result.complete();
      await tester.pumpAndSettle();
      expect(library.selectedDetail!.relatedSpaces, isEmpty);
      expect(projects.files[space], isEmpty);

      final rename = writes.next = _PendingRead<void>();
      final result = library.renameFolder(papers, '改名');
      expect(rename.started.isCompleted, isTrue);
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.byType(FileLibraryWorkspace), findsNothing);
      final before = reads();
      rename.result.completeError(StateError('late rename'));
      await tester.pump();
      expect(await result, isFalse);
      expect(library.errorMessage, isNull);
      expect(reads(), before);
      expect(writes.calls, 2);
      expect(tester.takeException(), isNull);
    });
  });

  group('File Library loads', () {
    late _Files files;
    late _Folders folders;
    late _Projects projects;
    late FileLibraryController library;
    late bool disposed;

    Object results() => (library.folders, library.files, library.spaces);

    setUp(() {
      files = _Files();
      folders = _Folders(files);
      projects = _Projects();
      library = FileLibraryController(
        _facade(files: files, folders: folders, projects: projects),
      );
      disposed = false;
    });
    tearDown(() {
      if (!disposed) library.dispose();
    });

    test('switching folders during initial load skips stale file reads',
        () async {
      final firstFolders =
          folders.pendingFolders = _PendingListRead<LibraryFolder>();
      final initial = library.load();
      await firstFolders.started.future;
      folders.pendingFolders = null;
      await library.selectFolder('folder-papers');
      final selected = results();

      firstFolders.result.complete([]);
      await initial;
      expect(results(), selected);
      expect(library.selectedFolderId, 'folder-papers');
      expect(library.files.single.fileId, 'file-notes');
      expect(folders.fileReadTargets, ['folder-papers']);
      expect(files.allReads, 0);
      expect(projects.listReads, 1);
    });

    for (final fails in [false, true]) {
      test('stale file read leaves the newer request loading (failure=$fails)',
          () async {
        await library.load();
        final original = results();
        final oldFiles = folders.pendingFiles = _PendingListRead<LibraryFile>();
        final older = library.selectFolder('folder-papers');
        await oldFiles.started.future;
        final newSpaces =
            projects.pendingProjects = _PendingListRead<Project>();
        final newer = library.load(nextView: FileLibraryView.unclassified);
        await newSpaces.started.future;
        projects.pendingProjects = null;
        final detail = await library.select('file-notes');
        final spaceReads = projects.listReads;

        var notifications = 0;
        library.addListener(() => ++notifications);
        if (fails) {
          oldFiles.result.completeError(StateError('stale file read'));
        } else {
          oldFiles.result.complete([]);
        }
        await older;
        expect(results(), original);
        expect(notifications, 0);
        expect(projects.listReads, spaceReads);
        expect(library.isLoading, isTrue);
        expect(library.listErrorMessage, isNull);

        newSpaces.result.complete([]);
        await newer;
        expect(notifications, 1);
        expect(library.isCurrentSelection(detail), isTrue);
        expect(library.selectedFolderId, isNull);
        expect(library.view, FileLibraryView.unclassified);
        expect(library.folders.single.folderId, 'folder-papers');
        expect(library.files, isEmpty);
        expect(library.spaces, isEmpty);
        expect(library.isLoading, isFalse);
      });

      test('late space response preserves newer results (failure=$fails)',
          () async {
        final detail = await library.select('file-notes');
        folders.values['folder-archive'] = LibraryFolder(
          folderId: 'folder-archive',
          displayName: 'Archive',
          createdAt: DateTime.utc(2026),
        );
        final oldSpaces =
            projects.pendingProjects = _PendingListRead<Project>();
        final older = library.selectFolder('folder-archive');
        await oldSpaces.started.future;
        projects.pendingProjects = null;
        await library.selectFolder('folder-papers');
        final selected = results();
        var notifications = 0;
        library.addListener(() => ++notifications);

        if (fails) {
          oldSpaces.result.completeError(StateError('stale space read'));
        } else {
          oldSpaces.result.complete([]);
        }
        await older;
        expect(results(), selected);
        expect(folders.fileReadTargets, ['folder-archive', 'folder-papers']);
        expect(library.selectedFolderId, 'folder-papers');
        expect(library.files.single.fileId, 'file-notes');
        expect(library.spaces.single.projectId, 'project-deep');
        expect(library.listErrorMessage, isNull);
        expect(library.isLoading, isFalse);
        expect(notifications, 0);
        expect(library.isCurrentSelection(detail), isTrue);
      });

      test('disposal suppresses pending publication (failure=$fails)',
          () async {
        final initial = results();
        final spaces = projects.pendingProjects = _PendingListRead<Project>();
        final pending = library.load();
        await spaces.started.future;
        library.dispose();
        disposed = true;

        if (fails) {
          spaces.result.completeError(StateError('disposed space read'));
        } else {
          spaces.result.complete([]);
        }
        await pending;
        await library.load(nextView: FileLibraryView.recent);
        await library.selectFolder('folder-papers');
        expect(results(), initial);
        expect(library.selectedFolderId, isNull);
        expect(library.view, FileLibraryView.all);
        expect(library.listErrorMessage, isNull);
      });
    }

    test('current read failure keeps the last complete results', () async {
      await library.load();
      final original = results();
      projects.failReads = true;
      await library.load(nextView: FileLibraryView.unclassified);
      expect(results(), original);
      expect(library.listErrorMessage, '暂时无法读取文件库，请稍后重试');
      expect(library.isLoading, isFalse);
    });

    for (final switchFolders in [false, true]) {
      final layout = switchFolders ? 'grid' : 'list';
      testWidgets('hides old $layout actions during a filter change and retry',
          (tester) async {
        if (switchFolders) {
          folders.values['empty'] = LibraryFolder(
            folderId: 'empty',
            displayName: 'Notes archive',
            createdAt: DateTime.utc(2026),
          );
          await library.selectFolder('folder-papers');
        } else {
          await library.load();
        }
        await tester.pumpWidget(MaterialApp(
          home: FileLibraryWorkspace(controller: library),
        ));
        if (switchFolders) {
          await tester.tap(find.byKey(const ValueKey('u1-file-layout-grid')));
        }
        final search = find.byKey(const ValueKey('u1-ux01-file-search'));
        await tester.enterText(search, 'notes');
        await tester.pumpAndSettle();
        final row = find.byKey(const ValueKey('u1-ux01-file-file-notes'));
        final move = find.byKey(const ValueKey('f0-1-move-file-file-notes'));
        expect(find.byKey(ValueKey('u1-ux01-file-$layout')), findsOneWidget);
        expect(row, findsOneWidget);
        expect(move.hitTestable(), findsOneWidget);

        final target = find.byKey(ValueKey(
          switchFolders ? 'f0-1-folder-empty' : 'f0-1-view-unclassified',
        ));
        final spaces = projects.pendingProjects = _PendingListRead<Project>();
        await tester.tap(target);
        await tester.pump();
        expect(spaces.started.isCompleted, isTrue);
        expect(tester.widget<ListTile>(target).selected, isTrue);
        expect(find.byType(CircularProgressIndicator), findsOneWidget);
        expect(row, findsNothing);
        expect(move, findsNothing);

        projects.pendingProjects = null;
        spaces.result.completeError(StateError('space read failed'));
        await tester.pumpAndSettle();
        final error = find.text('暂时无法读取文件库，请稍后重试');
        expect(error, findsOneWidget);
        expect(row, findsNothing);
        expect(move, findsNothing);
        expect(find.text('没有匹配的文件'), findsNothing);

        final retry = projects.pendingProjects = _PendingListRead<Project>();
        await tester.tap(find.byIcon(Icons.refresh));
        await tester.pump();
        expect(retry.started.isCompleted, isTrue);
        expect(find.byType(CircularProgressIndicator), findsOneWidget);
        expect(error, findsNothing);
        expect(row, findsNothing);
        expect(move, findsNothing);
        projects.pendingProjects = null;
        retry.result.complete([]);
        await tester.pumpAndSettle();
        expect(error, findsNothing);
        expect(move, findsNothing);
        expect(find.text('notes'), findsOneWidget);
        expect(find.text('没有匹配的文件'), findsOneWidget);
        await tester.enterText(search, '');
        await tester.pump();
        expect(find.text(switchFolders ? '这个文件夹还没有文件' : '没有未分类文件'),
            findsOneWidget);
      });
    }

    for (final detailFails in [false, true]) {
      testWidgets(
          'late file detail preserves the list retry (failure=$detailFails)',
          (tester) async {
        await library.load();
        await tester.pumpWidget(MaterialApp(
          home: FileLibraryWorkspace(controller: library),
        ));
        if (detailFails) {
          await tester.tap(find.byKey(const ValueKey('u1-file-layout-grid')));
          await tester.pumpAndSettle();
        }
        final row = find.byKey(const ValueKey('u1-ux01-file-file-notes'));
        final move = find.byKey(const ValueKey('f0-1-move-file-file-notes'));
        final detail = files.pendingFile = _PendingRead<LibraryFile?>();
        await tester.tap(row);
        await tester.pump();
        expect(detail.started.isCompleted, isTrue);

        final target = find.byKey(const ValueKey('f0-1-view-unclassified'));
        projects.failReads = true;
        await tester.tap(target);
        await tester.pumpAndSettle();
        final error = find.text('暂时无法读取文件库，请稍后重试');
        final retry = find.byIcon(Icons.refresh);
        expect(error, findsOneWidget);
        expect(retry.hitTestable(), findsOneWidget);
        expect(row, findsNothing);
        expect(move, findsNothing);

        projects.failReads = false;
        files.pendingFile = null;
        if (detailFails) {
          detail.result.completeError(StateError('file detail read failed'));
        } else {
          detail.result.complete(files.values['file-notes']);
        }
        await tester.pumpAndSettle();
        expect(library.selectedDetail?.file.fileId,
            detailFails ? null : 'file-notes');
        expect(library.detailErrorMessage,
            detailFails ? '暂时无法读取文件详情，请稍后重试' : null);
        expect(find.text('文件详情'), findsNothing);
        expect(error, findsOneWidget);
        expect(retry.hitTestable(), findsOneWidget);
        expect(row, findsNothing);
        expect(move, findsNothing);
        expect(find.text('没有未分类文件'), findsNothing);

        await tester.tap(retry);
        await tester.pumpAndSettle();
        expect(tester.widget<ListTile>(target).selected, isTrue);
        expect(find.text('没有未分类文件'), findsOneWidget);
        expect(error, findsNothing);
        expect(retry, findsNothing);
        expect(row, findsNothing);
        expect(move, findsNothing);
      });
    }

    testWidgets('list refresh failure preserves the open detail retry',
        (tester) async {
      await library.load();
      await tester.pumpWidget(MaterialApp(
        home: FileLibraryWorkspace(controller: library),
      ));
      final refresh = projects.pendingProjects = _PendingListRead<Project>();
      await tester.tap(find.byKey(const ValueKey('f0-1-view-all')));
      await tester.pump();
      expect(refresh.started.isCompleted, isTrue);
      projects.pendingProjects = null;
      files.failReads = true;
      await tester.tap(find.byKey(const ValueKey('u1-ux01-file-file-notes')));
      await tester.pumpAndSettle();
      final detailError = find.text('暂时无法读取文件详情，请稍后重试');
      final listError = find.text('暂时无法读取文件库，请稍后重试');
      expect(detailError, findsOneWidget);

      refresh.result.completeError(StateError('list refresh failed'));
      await tester.pumpAndSettle();
      expect(detailError, findsOneWidget);
      expect(listError, findsNothing);
      files.failReads = false;
      await tester.tap(find.byKey(const ValueKey('u1-ux0-error-retry')));
      await tester.pumpAndSettle();
      expect(find.text('notes.md'), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(listError, findsOneWidget);
      expect(find.byIcon(Icons.refresh).hitTestable(), findsOneWidget);
    });

    testWidgets('same-target refresh keeps matching files available',
        (tester) async {
      await library.load();
      await tester.pumpWidget(MaterialApp(
        home: FileLibraryWorkspace(controller: library),
      ));
      final invalidName = find.text('文件夹名称无效');
      final retry = find.byIcon(Icons.refresh);
      expect(await library.createFolder(''), isNull);
      await tester.pump();
      expect(invalidName, findsOneWidget);
      expect(retry, findsNothing);

      final spaces = projects.pendingProjects = _PendingListRead<Project>();
      await tester.tap(find.byKey(const ValueKey('f0-1-view-all')));
      await tester.pump();
      final move = find.byKey(const ValueKey('f0-1-move-file-file-notes'));
      expect(spaces.started.isCompleted, isTrue);
      expect(move.hitTestable(), findsOneWidget);

      projects.pendingProjects = null;
      spaces.result.completeError(StateError('refresh failed'));
      await tester.pumpAndSettle();
      expect(await library.createFolder(''), isNull);
      await tester.pump();
      expect(invalidName, findsNothing);
      expect(find.text('暂时无法读取文件库，请稍后重试'), findsOneWidget);
      expect(retry.hitTestable(), findsOneWidget);
      expect(move.hitTestable(), findsOneWidget);
    });
  });

  testWidgets('File Library search filters once per list or grid build',
      (tester) async {
    final files = _Files();
    final library = _CountingFileLibraryController(_facade(files: files));
    for (final (id, name) in [
      ('class', 'Class NOTES.pdf'),
      ('draft', 'draft.md')
    ]) {
      files.values[id] = LibraryFile(
        fileId: id,
        displayName: name,
        mimeType: 'text/plain',
        sizeBytes: 12,
        sha256: _sha,
        storageKey: 'library/$id',
        createdAt: DateTime.utc(2026),
      );
    }
    await library.load();
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox());
      library.dispose();
    });
    await tester.pumpWidget(MaterialApp(
      home: FileLibraryWorkspace(controller: library),
    ));
    final search = find.byKey(const ValueKey('u1-ux01-file-search'));
    await tester.enterText(search, ' NOTES ');
    library.visibleReads = 0;
    await tester.pump();
    expect(library.visibleReads, 1);
    expect(find.byKey(const ValueKey('u1-ux01-file-list')), findsOneWidget);
    expect(find.text('notes.md'), findsOneWidget);
    expect(find.text('Class NOTES.pdf'), findsOneWidget);
    expect(find.text('draft.md'), findsNothing);

    await tester.tap(find.byKey(const ValueKey('u1-file-layout-grid')));
    library.visibleReads = 0;
    await tester.pump();
    expect(library.visibleReads, 1);
    expect(find.byKey(const ValueKey('u1-ux01-file-grid')), findsOneWidget);
    expect(find.text('notes.md'), findsOneWidget);
    expect(find.text('Class NOTES.pdf'), findsOneWidget);
    expect(find.text('draft.md'), findsNothing);
    await tester.enterText(search, 'missing');
    await tester.pump();
    expect(find.text('没有匹配的文件'), findsOneWidget);
    expect(find.text('notes.md'), findsNothing);
  });

  testWidgets('RWD Library keeps search and grid through local-nav resizing',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(1700, 768));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final controller = FileLibraryController(_facade());
    await controller.load();
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox());
      controller.dispose();
    });
    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.lightTheme,
      home: FileLibraryWorkspace(controller: controller),
    ));
    await tester.pumpAndSettle();
    final search = find.byKey(const ValueKey('u1-ux01-file-search'));
    await tester.enterText(search, 'notes');
    await tester.tap(find.byKey(const ValueKey('u1-file-layout-grid')));
    await tester.pumpAndSettle();
    for (final width in [1260.0, 1024.0, 768.0, 540.0, 360.0, 1700.0]) {
      await tester.binding.setSurfaceSize(Size(width, 768));
      await tester.pumpAndSettle();
      final editable =
          find.descendant(of: search, matching: find.byType(EditableText));
      expect(tester.widget<EditableText>(editable).controller.text, 'notes',
          reason: 'search at $width');
      expect(controller.query, 'notes');
      expect(find.byKey(const ValueKey('u1-ux01-file-grid')), findsOneWidget);
      expect(find.text('notes.md').hitTestable(), findsOneWidget);
      expect(tester.getRect(search).right, lessThanOrEqualTo(width));
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets(
      'RWD Library dialog input and tooltips stay reachable after resizing',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(1700, 768));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final controller = FileLibraryController(_facade());
    await controller.load();
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox());
      controller.dispose();
    });
    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.lightTheme,
      home: FileLibraryWorkspace(controller: controller),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('u1-library-add-menu')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('f0-1-create-folder')));
    await tester.pumpAndSettle();
    final input = find.byKey(const ValueKey('f0-1-folder-name-input'));
    await tester.enterText(input, 'Unsubmitted folder');
    for (final size in [const Size(360, 400), const Size(1700, 768)]) {
      await tester.binding.setSurfaceSize(size);
      await tester.pumpAndSettle();
      final editable =
          find.descendant(of: input, matching: find.byType(EditableText));
      expect(tester.widget<EditableText>(editable).controller.text,
          'Unsubmitted folder');
      for (final control in [
        input,
        find.byKey(const ValueKey('f0-1-folder-name-save')),
        find.text('取消'),
      ]) {
        expect(control.hitTestable(), findsOneWidget);
        final rect = tester.getRect(control);
        expect(rect.left, greaterThanOrEqualTo(0));
        expect(rect.top, greaterThanOrEqualTo(0));
        expect(rect.right, lessThanOrEqualTo(size.width));
        expect(rect.bottom, lessThanOrEqualTo(size.height));
      }
      expect(tester.takeException(), isNull);
    }
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.text('Unsubmitted folder'), findsNothing);
    for (final size in [const Size(360, 400), const Size(1700, 768)]) {
      await tester.binding.setSurfaceSize(size);
      await tester.pumpAndSettle();
      await tester.longPress(find.byKey(const ValueKey('u1-file-layout-grid')));
      await tester.pump(const Duration(milliseconds: 200));
      final tooltip = find.text('网格视图', findRichText: true);
      expect(tooltip, findsOneWidget);
      final rect = tester.getRect(tooltip);
      expect(rect.left, greaterThanOrEqualTo(0));
      expect(rect.top, greaterThanOrEqualTo(0));
      expect(rect.right, lessThanOrEqualTo(size.width));
      expect(rect.bottom, lessThanOrEqualTo(size.height));
      Tooltip.dismissAllToolTips();
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets(
      'RWD compact Library keeps folders and files reachable in short windows',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(360, 400));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final files = _Files();
    final folders = _Folders(files);
    final facade = _facade(files: files, folders: folders);
    for (var i = 0; i < 18; i++) {
      folders.values['extra-$i'] = LibraryFolder(
          folderId: 'extra-$i',
          displayName: 'Folder $i',
          createdAt: DateTime.utc(2026, 8, 9));
    }
    final controller = FileLibraryController(facade);
    await controller.load();
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox());
      controller.dispose();
    });
    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.lightTheme,
      home: FileLibraryWorkspace(controller: controller),
    ));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.byKey(const ValueKey('u1-ux01-file-search')).hitTestable(),
        findsOneWidget);
    expect(find.text('notes.md').hitTestable(), findsOneWidget);
    final lastFolder = find.byKey(const ValueKey('f0-1-folder-extra-17'));
    await tester.ensureVisible(lastFolder);
    await tester.pumpAndSettle();
    expect(lastFolder.hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  for (final size in [const Size(360, 720), const Size(1024, 768)]) {
    testWidgets(
        'generated contribution enters actual Assistant AppBar at $size',
        (tester) async {
      initializeGeneratedTests();
      final generated = GeneratedUiHarness();
      await tester.runAsync(generated.open);
      addTearDown(generated.close);
      await tester.binding.setSurfaceSize(size);
      addTearDown(() => tester.binding.setSurfaceSize(null));
      Widget shell(bool enabled) => generated.dependencies(
          enabled: enabled,
          child: MaterialApp(
              theme: AppTheme.lightTheme,
              home: AssistantWorkspaceShell(
                  facade: _facade(),
                  conversationService: _conversationService(),
                  agentSettingsService: _agentSettingsService(),
                  startAgentTurn: _failedAgentTurn)));
      await tester.pumpWidget(shell(false));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('generated_proposal_review')),
          findsNothing);
      await tester.pumpWidget(shell(true));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('generated_proposal_review')),
          findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    });
  }
  testWidgets('Recent stays available while Add Context reads or retries files',
      (tester) async {
    final conversations = _MemoryConversations()..candidates.clear();
    final service = _conversationService(repo: conversations);
    await service.startWithUserMessage(
        scope: ConversationScope.global(), content: 'Saved question');
    final fileRead =
        conversations.nextFileRead = _PendingRead<List<ConversationFileRef>>();
    await tester.binding.setSurfaceSize(const Size(1300, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        home: AssistantWorkspaceShell(
          facade: _facade(),
          conversationService: service,
          agentSettingsService: _agentSettingsService(),
          startAgentTurn: _failedAgentTurn,
        ),
      ),
    );
    await tester.pump();
    final controller = tester
        .widget<AssistantScreen>(find.byType(AssistantScreen))
        .conversationController;
    final recent = find.byKey(const ValueKey('c0-recent-conversation-test'));
    final add = find.byKey(const ValueKey('u1-ux0-add-context'));
    final picker = find.byKey(const ValueKey('c0-context-picker'));
    expect(conversations.recentReads, 1);
    expect(conversations.fileReads, 0);
    expect(recent.hitTestable(), findsOneWidget);

    await tester.tap(add);
    await tester.pump();
    expect(fileRead.started.isCompleted, isTrue);
    await tester.tap(add);
    await tester.pump();
    expect(conversations.fileReads, 1);
    expect(controller.isRefreshingAttachableFiles, isTrue);
    expect(controller.isLoading, isFalse);
    expect(recent.hitTestable(), findsOneWidget);
    expect(picker, findsNothing);

    fileRead.result.completeError(StateError('file read failed'));
    await tester.pumpAndSettle();
    expect(controller.isRefreshingAttachableFiles, isFalse);
    expect(controller.errorMessage, isNull);
    expect(
        find.descendant(
            of: find.byType(SnackBar),
            matching: find.text(conversationReadSafeError)),
        findsOneWidget);
    expect(recent.hitTestable(), findsOneWidget);
    expect(picker, findsNothing);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();

    conversations.candidates.add(
      const ConversationFileRef(
        fileId: 'file-live',
        displayName: 'live.txt',
        mimeType: 'text/plain',
        sizeBytes: 8,
      ),
    );
    await tester.tap(add);
    await tester.pumpAndSettle();
    expect(conversations.fileReads, 2);
    expect(conversations.recentReads, 1);
    expect(
      find.byKey(const ValueKey<String>('c0-context-file-file-live')),
      findsOneWidget,
    );
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await tester.tap(recent);
    await tester.pumpAndSettle();
    expect(controller.activeThread!.messages.single.content, 'Saved question');
    expect(conversations.fileReads, 2);

    conversations.failListReads = true;
    await controller.load();
    await tester.pumpAndSettle();
    final historyRetry = find.descendant(
        of: find.widgetWithText(ListTile, conversationReadSafeError),
        matching: find.byIcon(Icons.refresh));
    expect(historyRetry, findsOneWidget);
    expect(recent.hitTestable(), findsOneWidget);
    await tester.tap(add);
    await tester.pumpAndSettle();
    expect(controller.errorMessage, conversationReadSafeError);
    expect(picker, findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    conversations.failListReads = false;
    await tester.ensureVisible(historyRetry);
    await tester.tap(historyRetry);
    await tester.pumpAndSettle();
    expect(controller.errorMessage, isNull);
    expect(conversations.recentReads, 3);
    expect(conversations.fileReads, 3);
  });

  testWidgets(
      'C0 first send persists one User Message with selected File context',
      (tester) async {
    final conversations = _MemoryConversations();
    await tester.binding.setSurfaceSize(const Size(1300, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.darkTheme,
        home: AssistantWorkspaceShell(
          facade: _facade(),
          conversationService: _conversationService(repo: conversations),
          agentSettingsService: _agentSettingsService(),
          startAgentTurn: _failedAgentTurn,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(conversations.conversations, isEmpty);
    await tester.tap(
      find.byKey(const ValueKey<String>('u1-ux0-add-context')),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('c0-context-file-file-notes')),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('c0-context-file-notes')),
      findsOneWidget,
    );

    await tester.enterText(
      find.byKey(const ValueKey<String>('u1-ux0-composer')),
      '  first question  ',
    );
    await tester.tap(find.byKey(const ValueKey<String>('u1-ux0-send')));
    await tester.pumpAndSettle();

    expect(conversations.conversations, hasLength(1));
    expect(conversations.messages, hasLength(1));
    expect(conversations.messages.single.role, ConversationMessageRole.user);
    expect(conversations.messages.single.content, 'first question');
    expect(
      find.byKey(const ValueKey<String>('c0-message-message-test')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('c0-recent-conversation-test')),
      findsOneWidget,
    );
  });

  testWidgets('an attachment picker stays with the draft that opened it',
      (tester) async {
    final repo = _MemoryConversations();
    await tester.pumpWidget(MaterialApp(
      home: AssistantWorkspaceShell(
        facade: _facade(),
        conversationService: _conversationService(repo: repo),
        agentSettingsService: _agentSettingsService(),
        startAgentTurn: _failedAgentTurn,
      ),
    ));
    await tester.pumpAndSettle();
    final add = find.byKey(const ValueKey('u1-ux0-add-context'));
    final picker = find.byKey(const ValueKey('c0-context-picker'));
    final controller = tester
        .widget<AssistantScreen>(find.byType(AssistantScreen))
        .conversationController;
    Future<_PendingRead<List<ConversationFileRef>>> startPickerRead() async {
      final read =
          repo.nextFileRead = _PendingRead<List<ConversationFileRef>>();
      await tester.tap(add);
      await tester.pump();
      expect(read.started.isCompleted, isTrue);
      return read;
    }

    for (final fails in [false, true]) {
      final old = await startPickerRead();
      await tester.tap(find.byKey(const ValueKey('u1-ux0-new-conversation')));
      final newer = await startPickerRead();
      final before = controller.attachableFiles;
      if (fails) {
        old.result.completeError(StateError('superseded file read'));
      } else {
        old.result.complete([]);
      }
      await tester.pump();
      expect(picker, findsNothing);
      expect(find.byType(SnackBar), findsNothing);
      expect(controller.errorMessage, isNull);
      expect(controller.attachableFiles, same(before));
      expect(controller.isRefreshingAttachableFiles, isTrue);
      newer.result.complete(repo.candidates);
      await tester.pumpAndSettle();
      expect(picker, findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
    }

    final oldLoad = repo.nextRecentRead = _PendingRead<void>();
    final loading = controller.load();
    await tester.pump();
    expect(oldLoad.started.isCompleted, isTrue);
    await tester.tap(add);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(picker, findsOneWidget);
    await controller.load();
    oldLoad.result.completeError(StateError('superseded load'));
    await loading;
    expect(controller.errorMessage, isNull);
    expect(controller.startNew(), isTrue);
    await tester.tap(find.byKey(const ValueKey('c0-context-file-file-notes')));
    await tester.pumpAndSettle();
    expect(controller.selectedFiles, isEmpty);
    expect(find.byKey(const ValueKey('c0-context-file-notes')), findsNothing);

    final pending = await startPickerRead();
    final recent = repo.nextRecentRead = _PendingRead<void>();
    final lastLoad = controller.load();
    await tester.pump();
    expect(recent.started.isCompleted, isTrue);
    expect(controller.isRefreshingAttachableFiles, isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
    pending.result.completeError(StateError('disposed picker'));
    recent.result.completeError(StateError('disposed Recent'));
    await lastLoad;
    await tester.pump();
    expect(controller.errorMessage, isNull);
    expect(controller.isLoading, isFalse);
    expect(controller.isRefreshingAttachableFiles, isFalse);
    expect(tester.takeException(), isNull);
  });

  group('first-message draft attachments on SQLite', () {
    final turns = <List<String>?>[];
    final files = LibraryFileRepository();
    final service = _conversationService(repo: SqliteConversationRepository());
    late Database db;

    setUp(() async {
      sqfliteFfiInit();
      await DatabaseHelper.resetRuntimeProfileForTesting();
      final previous = databaseFactoryOrNull;
      databaseFactoryOrNull = databaseFactoryFfiNoIsolate;
      addTearDown(() async {
        await DatabaseHelper.resetRuntimeProfileForTesting();
        databaseFactoryOrNull = previous;
      });
      db = await DatabaseHelper.instance.database;
      turns.clear();
    });

    Future<void> addFile(String id, int createdAt) => files.save(LibraryFile(
          fileId: id,
          displayName: '$id.pdf',
          mimeType: 'application/pdf',
          sizeBytes: 1,
          sha256: _sha,
          storageKey: 'library/$id',
          createdAt:
              DateTime.fromMillisecondsSinceEpoch(createdAt, isUtc: true),
        ));

    Finder key(String name) => find.byKey(ValueKey(name));

    Future<void> pumpDraft(WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1300, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(MaterialApp(
        home: AssistantWorkspaceShell(
          facade: _facade(),
          conversationService: service,
          agentSettingsService: _agentSettingsService(),
          startAgentTurn: ({required conversationId, required userMessageId}) {
            turns.add(null);
            return _failedAgentTurn(
                conversationId: conversationId, userMessageId: userMessageId);
          },
          startRetrievalTurn: (
              {required conversationId,
              required userMessageId,
              required approval}) {
            turns.add(approval.approvedFileIds);
            return _failedAgentTurn(
                conversationId: conversationId, userMessageId: userMessageId);
          },
        ),
      ));
      await tester.pumpAndSettle();
    }

    Future<void> tap(WidgetTester tester, Finder finder) async {
      await tester.tap(finder);
      await tester.pumpAndSettle();
    }

    Future<void> select(WidgetTester tester, String id) async {
      await tap(tester, key('u1-ux0-add-context'));
      await tap(tester, key('c0-context-file-$id'));
      expect(key('c0-context-$id'), findsOneWidget);
    }

    Future<void> remove(WidgetTester tester, String id) async {
      final chip = key('c0-context-$id');
      final tooltip =
          MaterialLocalizations.of(tester.element(chip)).deleteButtonTooltip;
      await tap(
          tester, find.descendant(of: chip, matching: find.byTooltip(tooltip)));
      expect(chip, findsNothing);
    }

    Future<void> closePicker(WidgetTester tester) async {
      expect(key('c0-context-picker'), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
    }

    testWidgets('keeps, removes and sends files outside the newest 100',
        (tester) async {
      await addFile('remove', 1);
      await addFile('retain', 2);
      await pumpDraft(tester);
      await select(tester, 'retain');
      await select(tester, 'remove');
      final controller = tester
          .widget<AssistantScreen>(find.byType(AssistantScreen))
          .conversationController;
      for (var i = 0; i < 99; i++) {
        await addFile('new-$i', 3 + i);
      }
      await db.update('library_files', {'display_name': 'renamed.pdf'},
          where: 'file_id = ?', whereArgs: ['retain']);
      await tap(tester, key('u1-ux0-add-context'));
      expect(controller.attachableFiles, hasLength(100));
      expect(controller.attachableFiles.last.fileId, 'retain');
      expect(controller.attachableFiles.map((f) => f.fileId),
          isNot(contains('remove')));
      await closePicker(tester);
      expect(find.text('renamed.pdf'), findsOneWidget);
      expect(
          tester
              .widgetList<InputChip>(find.byType(InputChip))
              .map((chip) => chip.key),
          [
            const ValueKey('c0-context-retain'),
            const ValueKey('c0-context-remove')
          ]);

      final consent = key('rag1-turn-content-approval');
      await tap(tester, consent);
      await remove(tester, 'remove');
      expect(tester.widget<CheckboxListTile>(consent).value, isFalse);

      await addFile('newest', 102);
      await tap(tester, key('u1-ux0-add-context'));
      expect(controller.attachableFiles, hasLength(100));
      expect(controller.attachableFiles.first.fileId, 'newest');
      expect(controller.attachableFiles.map((f) => f.fileId),
          isNot(contains('retain')));
      await closePicker(tester);
      expect(find.text('renamed.pdf'), findsOneWidget);
      await tap(tester, consent);
      await tester.enterText(key('u1-ux0-composer'), 'first question');
      await tap(tester, key('u1-ux0-send'));
      final thread =
          await service.loadConversation(conversationId: 'conversation-test');
      expect(thread.files.map((f) => f.fileId), ['retain']);
      expect(thread.messages.single.content, 'first question');
      expect(turns, [
        ['retain']
      ]);
      expect(key('c0-context-retain'), findsOneWidget);
    });

    testWidgets('a deleted selection can be removed after a failed first send',
        (tester) async {
      await addFile('deleted', 1);
      await addFile('keep', 2);
      await pumpDraft(tester);
      await select(tester, 'keep');
      await select(tester, 'deleted');
      final composer = key('u1-ux0-composer');
      const content = 'keep this draft';
      await tester.enterText(composer, content);
      await files.deleteLibraryFile(
          fileId: 'deleted', expectedStorageKey: 'library/deleted');
      await tap(tester, key('u1-ux0-add-context'));
      expect(key('c0-context-file-keep'), findsOneWidget);
      expect(key('c0-context-file-deleted'), findsNothing);
      await closePicker(tester);
      await tap(tester, key('u1-ux0-send'));
      expect(turns, isEmpty);
      for (final table in [
        'conversations',
        'conversation_messages',
        'conversation_files'
      ]) {
        expect(await db.query(table), isEmpty, reason: table);
      }
      expect(tester.widget<TextField>(composer).controller!.text, content);
      expect(
          find.descendant(
              of: _timeline, matching: find.textContaining('移除已删除的附件后重试')),
          findsOneWidget);
      expect(key('c0-context-deleted'), findsOneWidget);
      await remove(tester, 'deleted');
      final consent = key('rag1-turn-content-approval');
      await tap(tester, consent);
      await tap(tester, consent);
      await tap(tester, key('u1-ux0-send'));
      final thread =
          await service.loadConversation(conversationId: 'conversation-test');
      expect(thread.messages.single.content, content);
      expect(thread.files.map((f) => f.fileId), ['keep']);
      expect(turns, [null]);
      expect(tester.widget<TextField>(composer).controller!.text, isEmpty);
    });
  });

  test('send stays successful when the post-save recency refresh fails',
      () async {
    final repo = _MemoryConversations()..failListReads = true;
    final controller = ConversationController(
      _conversationService(repo: repo),
      agentSettingsService: _agentSettingsService(),
      startAgentTurn: _failedAgentTurn,
    );

    final saved = await controller.send('first message');

    expect(saved, isTrue);
    expect(controller.activeThread!.messages, hasLength(1));
    expect(controller.errorMessage, conversationReadSafeError);
    expect(controller.errorMessage, isNot(conversationWriteSafeError));
  });

  testWidgets('Assistant projects thinking, Web, tool, and streaming state',
      (tester) async {
    final conversations = _MemoryConversations();
    final turn = _UiTurnHarness();
    await tester.binding.setSurfaceSize(const Size(1300, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        home: AssistantWorkspaceShell(
          facade: _facade(),
          conversationService: _conversationService(repo: conversations),
          agentSettingsService: _agentSettingsService(),
          startAgentTurn: turn.start,
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 1));

    await tester.enterText(
      find.byKey(const ValueKey<String>('u1-ux0-composer')),
      'stream this',
    );
    await tester.tap(find.byKey(const ValueKey<String>('u1-ux0-send')));
    await tester.pump();
    await tester.pump();
    expect(find.text('Shiroha 正在思考…'), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('a0-agent-cancel')),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const ValueKey('u1-ux0-add-context')));
    await tester.pump();
    expect(conversations.fileReads, 0);

    turn.events.add(
      const AgentTurnWebSearchEvent(AgentProviderWebSearchPhase.searching),
    );
    await tester.pump();
    expect(find.text('正在搜索网页…'), findsOneWidget);

    turn.events.add(
      const AgentTurnToolCall(callId: 'hidden', name: 'search_questions'),
    );
    await tester.pump();
    expect(find.text('正在搜索题目…'), findsOneWidget);
    expect(find.text('hidden'), findsNothing);

    turn.events
      ..add(const AgentTurnTextDelta('A'))
      ..add(const AgentTurnTextDelta('B'));
    await tester.pump();
    expect(
      find.byKey(const ValueKey<String>('a0-transient-assistant')),
      findsOneWidget,
    );
    expect(find.byType(AssistantContentRenderer), findsOneWidget);
    expect(find.text('AB'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    expect(turn.cancelled, isTrue);
    expect(turn.result.isCompleted, isTrue);
    expect(turn.events.isClosed, isTrue);
  });

  group('Assistant terminal success presentation', () {
    late _PreparedAssistantPresentation prepared;

    setUp(() async {
      prepared = await _prepareSuccessPresentation();
    });

    tearDown(() => prepared.dispose());

    testWidgets('Assistant renders persisted terminal success snapshot',
        (tester) async {
      await tester.binding.setSurfaceSize(const Size(1300, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        MaterialApp(
          home: AssistantScreen(
            spacesController: prepared.spacesController,
            fileController: prepared.fileController,
            conversationController: prepared.conversationController,
            showGlobalMenu: false,
          ),
        ),
      );
      await tester.pump();

      expect(
        find.byKey(const ValueKey<String>('c0-message-assistant-ui')),
        findsOneWidget,
      );
      expect(find.byType(AssistantContentRenderer), findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('a0-transient-assistant')),
        findsNothing,
      );
    });
  });

  group('Assistant terminal failure presentation', () {
    late _PreparedAssistantPresentation prepared;

    setUp(() async {
      prepared = await _prepareFailurePresentation();
    });

    tearDown(() => prepared.dispose());

    testWidgets('Assistant renders terminal failure and retry snapshot',
        (tester) async {
      await tester.binding.setSurfaceSize(const Size(1300, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        MaterialApp(
          home: AssistantScreen(
            spacesController: prepared.spacesController,
            fileController: prepared.fileController,
            conversationController: prepared.conversationController,
            showGlobalMenu: false,
          ),
        ),
      );
      await tester.pump();

      expect(find.text('partial'), findsOneWidget);
      expect(find.byType(AssistantContentRenderer), findsOneWidget);
      expect(find.text('未保存'), findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('a0-agent-retry')),
        findsOneWidget,
      );
    });
  });

  testWidgets('streaming preserves position after the User scrolls away',
      (tester) async {
    final conversations = _MemoryConversations();
    final turn = _UiTurnHarness();
    await tester.binding.setSurfaceSize(const Size(1300, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        home: AssistantWorkspaceShell(
          facade: _facade(),
          conversationService: _conversationService(repo: conversations),
          agentSettingsService: _agentSettingsService(),
          startAgentTurn: turn.start,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.enterText(
      find.byKey(const ValueKey<String>('u1-ux0-composer')),
      List<String>.filled(120, 'long question').join(' '),
    );
    await tester.tap(find.byKey(const ValueKey<String>('u1-ux0-send')));
    await tester.pump();
    await tester.pump();
    turn.events.add(
      AgentTurnTextDelta(List<String>.filled(100, 'stream').join(' ')),
    );
    await tester.pump();
    await tester.pump();

    final content = find.byKey(
      const ValueKey<String>('u1-ux0-assistant-content'),
    );
    final scrollable = find.descendant(
      of: content,
      matching: find.byType(Scrollable),
    );
    final position = tester.state<ScrollableState>(scrollable).position;
    expect(position.extentBefore, lessThanOrEqualTo(1));

    await tester.drag(content, const Offset(0, 360));
    await tester.pump();
    final userPosition = position.pixels;
    expect(position.extentBefore, greaterThan(120));

    turn.events.add(const AgentTurnTextDelta(' tail'));
    await tester.pump();
    await tester.pump();
    expect(position.pixels, closeTo(userPosition, 1));

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    expect(turn.cancelled, isTrue);
    expect(turn.result.isCompleted, isTrue);
    expect(turn.events.isClosed, isTrue);
  });

  testWidgets('desktop shell renders real files, relations, and MCP capability',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(1300, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.darkTheme,
        home: AssistantWorkspaceShell(
          facade: _facade(),
          conversationService: _conversationService(),
          agentSettingsService: _agentSettingsService(),
          startAgentTurn: _failedAgentTurn,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('深度学习'), findsOneWidget);
    await tester.tap(
      find.byKey(const ValueKey<String>('u1-ux01-open-file-library')),
    );
    await tester.pumpAndSettle();
    expect(find.byType(FileLibraryWorkspace), findsOneWidget);
    expect(find.text('资料库'), findsWidgets);
    expect(find.text('文件库'), findsNothing);
    expect(find.text('notes.md'), findsOneWidget);
    expect(find.textContaining('Markdown · 1.0 KB'), findsOneWidget);
    expect(find.textContaining('text/markdown'), findsNothing);
    expect(find.text('论文'), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('u1-ux01-file-list')),
      findsOneWidget,
    );

    await tester.tap(
      find.byKey(const ValueKey<String>('u1-file-layout-grid')),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('u1-ux01-file-grid')),
      findsOneWidget,
    );
    expect(find.textContaining('Markdown · 1.0 KB'), findsOneWidget);
    expect(find.textContaining('text/markdown'), findsNothing);

    await tester.tap(
      find.byKey(const ValueKey<String>('u1-ux01-file-file-notes')),
    );
    await tester.pumpAndSettle();
    expect(find.text('文件详情'), findsOneWidget);
    expect(find.text('关联学习空间'), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(
        const ValueKey<String>('u1-space-menu-project-deep'),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(
        const ValueKey<String>('u1-ux01-space-home-project-deep'),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('资料'), findsOneWidget);
    expect(find.text('设置'), findsOneWidget);
    expect(find.text('题库已不存在'), findsOneWidget);

    await tester.tap(
      find.byKey(const ValueKey<String>('u1-ux01-open-mcp')),
    );
    await tester.pumpAndSettle();
    expect(find.byType(McpWorkspace), findsOneWidget);
    expect(find.text('扩展能力'), findsWidgets);
    expect(find.text('Shiroha 本地数据服务'), findsOneWidget);
    expect(find.text('已配置'), findsOneWidget);
    expect(find.text('本地连接'), findsOneWidget);
    expect(find.text('只读权限'), findsOneWidget);
    expect(find.text('运行状态未检测'), findsOneWidget);
    expect(find.text('题库检索与定位'), findsOneWidget);
    expect(find.text('学情与进度概览'), findsOneWidget);
    expect(find.text('到期复习统计'), findsOneWidget);
    expect(find.text('错题与薄弱项分析'), findsOneWidget);
    expect(find.text('search_questions'), findsOneWidget);
    expect(find.text('运行正常'), findsNothing);
    expect(find.textContaining('不代表'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'conversation focus epoch reuses shell owner and returns to conversation',
      (tester) async {
    final facade = _facade();
    final conversationService = _conversationService();
    final agentSettingsService = _agentSettingsService();
    var focusEpoch = 0;
    late StateSetter setHostState;
    await tester.binding.setSurfaceSize(const Size(1300, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        home: StatefulBuilder(
          builder: (context, setState) {
            setHostState = setState;
            return AssistantWorkspaceShell(
              facade: facade,
              conversationService: conversationService,
              agentSettingsService: agentSettingsService,
              startAgentTurn: _failedAgentTurn,
              conversationFocusEpoch: focusEpoch,
            );
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    final originalController = tester
        .widget<AssistantScreen>(find.byType(AssistantScreen))
        .conversationController;
    await tester.tap(
      find.byKey(const ValueKey<String>('u1-ux01-open-file-library')),
    );
    await tester.pumpAndSettle();
    expect(find.byType(FileLibraryWorkspace), findsOneWidget);

    setHostState(() => focusEpoch++);
    await tester.pump();

    expect(find.byType(AssistantScreen), findsOneWidget);
    expect(
      tester
          .widget<AssistantScreen>(find.byType(AssistantScreen))
          .conversationController,
      same(originalController),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'DM-D5 LibraryFile confirmation calls Controller to Facade authority',
      (tester) async {
    final files = _Files();
    final deletion = _Deletion(files);
    final facade = _facade(files: files, deletion: deletion);
    final controller = FileLibraryController(facade);
    addTearDown(controller.dispose);
    await controller.load();

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.lightTheme,
        home: FileLibraryWorkspace(controller: controller),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('u1-ux01-file-file-notes')),
    );
    await tester.pumpAndSettle();
    await tester.drag(find.byType(ListView), const Offset(0, -600));
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('dm-d5-delete-library-file')),
    );
    await tester.pumpAndSettle();

    expect(find.text('永久删除文件？'), findsOneWidget);
    expect(find.textContaining('建议先在数据中心导出备份'), findsOneWidget);
    expect(find.textContaining('外部位置'), findsOneWidget);
    expect(find.textContaining('Questions'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(deletion.calls, 0);
    expect(files.values, contains('file-notes'));

    deletion.fail = true;
    await tester.tap(
      find.byKey(const ValueKey<String>('dm-d5-delete-library-file')),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(
        const ValueKey<String>('dm-d5-confirm-delete-library-file'),
      ),
    );
    await tester.pumpAndSettle();

    expect(deletion.calls, 1);
    expect(files.values, contains('file-notes'));
    expect(controller.isFileDeletionPending('file-notes'), isFalse);
    expect(find.textContaining('删除失败，请稍后重试'), findsOneWidget);
    expect(find.textContaining('synthetic delete failure'), findsNothing);

    deletion.fail = false;
    await tester.tap(
      find.byKey(const ValueKey<String>('dm-d5-delete-library-file')),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(
        const ValueKey<String>('dm-d5-confirm-delete-library-file'),
      ),
    );
    await tester.pumpAndSettle();

    expect(deletion.calls, 2);
    expect(files.values, isNot(contains('file-notes')));
    expect(find.text('文件已永久删除'), findsOneWidget);
    expect(controller.errorMessage, isNull);
  });

  test('DM-D5 LibraryFile deletion is single-flight per file id', () async {
    final files = _Files();
    final deletion = _Deletion(files)..release = Completer<void>();
    final controller = FileLibraryController(
      _facade(files: files, deletion: deletion),
    );
    addTearDown(controller.dispose);
    await controller.load();

    final first = controller.deleteFile('file-notes');
    await Future<void>.delayed(Duration.zero);
    expect(deletion.calls, 1);
    expect(controller.isFileDeletionPending('file-notes'), isTrue);

    final second = controller.deleteFile('file-notes');
    expect(second, same(first));
    expect(deletion.calls, 1);

    deletion.release!.complete();
    expect(await first, isTrue);
    expect(await second, isTrue);
    expect(controller.isFileDeletionPending('file-notes'), isFalse);
  });

  testWidgets('DM-D5 LibraryFile pending deletion disables the widget entry',
      (tester) async {
    final files = _Files();
    final deletion = _Deletion(files)..release = Completer<void>();
    final controller = FileLibraryController(
      _facade(files: files, deletion: deletion),
    );
    addTearDown(controller.dispose);
    await controller.load();

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.lightTheme,
        home: FileLibraryWorkspace(controller: controller),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('u1-ux01-file-file-notes')),
    );
    await tester.pumpAndSettle();
    await tester.drag(find.byType(ListView), const Offset(0, -600));
    await tester.pumpAndSettle();

    final deleteEntry = find.byKey(
      const ValueKey<String>('dm-d5-delete-library-file'),
    );
    await tester.tap(deleteEntry);
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(
        const ValueKey<String>('dm-d5-confirm-delete-library-file'),
      ),
    );
    await tester.pumpAndSettle();

    expect(deletion.calls, 1);
    expect(controller.isFileDeletionPending('file-notes'), isTrue);
    expect(
      find.byKey(
        const ValueKey<String>('dm-d5-confirm-delete-library-file'),
      ),
      findsNothing,
    );
    expect(
      tester.widget<ListTile>(deleteEntry).onTap,
      isNull,
    );

    await tester.tap(deleteEntry);
    await tester.pump();
    expect(deletion.calls, 1);
    expect(
      find.byKey(
        const ValueKey<String>('dm-d5-confirm-delete-library-file'),
      ),
      findsNothing,
    );

    deletion.release!.complete();
    await tester.pumpAndSettle();

    expect(controller.isFileDeletionPending('file-notes'), isFalse);
    expect(deletion.calls, 1);
    expect(find.text('文件已永久删除'), findsOneWidget);
  });

  testWidgets('Folder local navigation supports CRUD, move, and safe delete',
      (tester) async {
    final files = _Files();
    final folders = _Folders(files);
    final facade = _facade(files: files, folders: folders);
    await tester.binding.setSurfaceSize(const Size(1300, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.lightTheme,
        home: AssistantWorkspaceShell(
          facade: facade,
          conversationService: _conversationService(),
          agentSettingsService: _agentSettingsService(),
          startAgentTurn: _failedAgentTurn,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(
      find.byKey(const ValueKey<String>('u1-ux01-open-file-library')),
    );
    await tester.pumpAndSettle();
    expect(
      find.descendant(
        of: find.byType(GlobalSidebar),
        matching: find.text('论文'),
      ),
      findsNothing,
    );

    await tester.tap(
      find.byKey(const ValueKey<String>('f0-1-folder-folder-papers')),
    );
    await tester.pumpAndSettle();
    expect(find.text('notes.md'), findsOneWidget);

    await tester.tap(
      find.byKey(const ValueKey<String>('f0-1-move-file-file-notes')),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('f0-1-move-unclassified')),
    );
    await tester.pumpAndSettle();
    expect(find.text('notes.md'), findsNothing);

    await tester.tap(
      find.byKey(const ValueKey<String>('f0-1-view-unclassified')),
    );
    await tester.pumpAndSettle();
    expect(find.text('notes.md'), findsOneWidget);

    await tester.enterText(
      find.byKey(const ValueKey<String>('u1-ux01-file-search')),
      '不存在',
    );
    await tester.pump();
    expect(
      find.byKey(const ValueKey<String>('f0-1-folder-folder-papers')),
      findsNothing,
    );
    expect(find.text('没有匹配的文件'), findsOneWidget);
    await tester.enterText(
      find.byKey(const ValueKey<String>('u1-ux01-file-search')),
      '',
    );
    await tester.pump();

    await tester.tap(
      find.byKey(const ValueKey<String>('u1-library-add-menu')),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('f0-1-create-folder')),
    );
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey<String>('f0-1-folder-name-input')),
      '新资料',
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('f0-1-folder-name-save')),
    );
    await tester.pumpAndSettle();
    expect(find.text('新资料'), findsOneWidget);

    await tester.tap(
      find.byKey(const ValueKey<String>('f0-1-folder-menu-folder-created')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('重命名').last);
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey<String>('f0-1-folder-name-input')),
      '重命名资料',
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('f0-1-folder-name-save')),
    );
    await tester.pumpAndSettle();
    expect(find.text('重命名资料'), findsOneWidget);

    await tester.tap(
      find.byKey(const ValueKey<String>('f0-1-folder-menu-folder-papers')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除').last);
    await tester.pumpAndSettle();
    expect(
      find.text('删除文件夹不会删除其中的文件，文件将移动到“未分类”。'),
      findsOneWidget,
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('f0-1-confirm-delete-folder')),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('f0-1-folder-folder-papers')),
      findsNothing,
    );
    expect(find.text('notes.md'), findsOneWidget);
  });

  testWidgets('mobile File Library keeps Folder in local navigation',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.lightTheme,
        home: AssistantWorkspaceShell(
          facade: _facade(),
          conversationService: _conversationService(),
          agentSettingsService: _agentSettingsService(),
          startAgentTurn: _failedAgentTurn,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(
      find.byKey(const ValueKey<String>('u1-ux0-open-drawer')),
    );
    await tester.pumpAndSettle();
    expect(find.text('Shiroha Agent'), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('u1-ux01-close-sidebar')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('u1-ux01-new-conversation')),
      findsOneWidget,
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('u1-ux01-close-sidebar')),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('u1-ux01-global-sidebar')),
      findsNothing,
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('u1-ux0-open-drawer')),
    );
    await tester.pumpAndSettle();
    expect(find.text('资料库'), findsOneWidget);
    expect(find.text('文件库'), findsNothing);
    expect(find.text('管理全部学习空间'), findsOneWidget);
    expect(find.text('扩展能力'), findsOneWidget);
    await tester.tap(
      find.byKey(const ValueKey<String>('u1-ux01-open-file-library')),
    );
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey<String>('f0-1-mobile-folder-section')),
      findsOneWidget,
    );
    expect(find.text('论文'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('mobile drawer opens the real learning-space list',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.lightTheme,
        home: AssistantWorkspaceShell(
          facade: _facade(),
          conversationService: _conversationService(),
          agentSettingsService: _agentSettingsService(),
          startAgentTurn: _failedAgentTurn,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(
      find.byKey(const ValueKey<String>('u1-ux0-open-drawer')),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('u1-ux01-open-learning-spaces')),
    );
    await tester.pumpAndSettle();

    expect(find.byType(LearningSpacesScreen), findsOneWidget);
    expect(find.text('未归类内容'), findsOneWidget);
    expect(find.text('按旧分类浏览'), findsOneWidget);
    expect(find.text('2 个题库 · 1 个文件'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('mobile legacy-bank navigation reads through the supplied port',
      (tester) async {
    late Directory temp;
    await tester.runAsync(() async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      temp = await Directory.systemTemp.createTemp('legacy_bank_read_');
      final dbDir = Directory(p.join(temp.path, 'db'))..createSync();
      await databaseFactory.setDatabasesPath(dbDir.path);
      await DatabaseHelper.resetRuntimeProfileForTesting();
      DatabaseHelper.configureRuntimeProfile(
        DatabaseRuntimeProfile.explicitFile,
        databasePath: dbDir.path,
      );
      await QuestionRepository.instance.saveQuestionsToBank(
        bankName: 'Read route bank',
        folderName: 'Read route folder',
        questions: [
          {
            'type': 0,
            'content': 'Read route marker: What is 2 plus 3?',
            'options': ['A. 4', 'B. 5', 'C. 6', 'D. 7'],
            'answer': 'B',
          },
        ],
      );
    });
    addTearDown(() async {
      await DatabaseHelper.instance.close();
      await DatabaseHelper.resetRuntimeProfileForTesting();
      await temp.delete(recursive: true);
    });
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.lightTheme,
      home: AssistantWorkspaceShell(
        facade: _facade(),
        conversationService: _conversationService(),
        agentSettingsService: _agentSettingsService(),
        startAgentTurn: _failedAgentTurn,
        questionListQuery: QuestionRepository.instance,
      ),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('u1-ux0-open-drawer')));
    await tester.pumpAndSettle();
    await tester
        .tap(find.byKey(const ValueKey('u1-ux01-open-learning-spaces')));
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      await tester.tap(find.byKey(const ValueKey('u1-open-legacy-library')));
      await tester.pump();
      await Future<void>.delayed(const Duration(milliseconds: 400));
      await tester.pump();
    });
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Read route bank'));
    await tester.tap(find.text('Read route bank'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const ValueKey('bank-browse')));
    await tester.runAsync(() async {
      await tester.tap(find.byKey(const ValueKey('bank-browse')));
      await tester.pump();
      await Future<void>.delayed(const Duration(milliseconds: 400));
      await tester.pump();
    });
    await tester.pumpAndSettle();
    expect(find.textContaining('Read route marker'), findsOneWidget);
    final list =
        tester.widget<QuestionListScreen>(find.byType(QuestionListScreen));
    expect(list.questionListQuery, same(QuestionRepository.instance));
    expect(list.questionMutationPersistence, isNull);
    expect(list.typedAnswerPersistence, isNull);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
  });

  for (final filter in ['recent', 'unclassified', 'folder']) {
    testWidgets('space file picker uses all unattached files from $filter',
        (tester) async {
      final files = _Files();
      final projects = _Projects();
      final folders = _Folders(files);
      final facade =
          _facade(files: files, projects: projects, folders: folders);
      for (var i = 0; i <= U1WorkspaceFacade.recentFileLimit; i++) {
        final id = 'candidate-$i';
        files.values[id] = LibraryFile(
          fileId: id,
          displayName: '$id.pdf',
          mimeType: 'application/pdf',
          sizeBytes: 1,
          sha256: _sha,
          storageKey: 'library/$id',
          createdAt: DateTime.utc(2025, 1, i + 1),
        );
        if (i != 0) projects.files['project-deep']!.add(id);
      }
      folders.values['folder-other'] = LibraryFolder(
          folderId: 'folder-other',
          displayName: 'Other',
          createdAt: DateTime.utc(2025));
      folders.memberships['candidate-0'] = 'folder-other';
      final library = FileLibraryController(facade);
      if (filter == 'folder') {
        await library.selectFolder('folder-papers');
      } else {
        await library.load(
            nextView: filter == 'recent'
                ? FileLibraryView.recent
                : FileLibraryView.unclassified);
      }
      library.setQuery('no match');
      final originalView = library.view;
      final originalFolder = library.selectedFolderId;
      final originalFiles = library.files;
      expect(
          originalFiles.map((f) => f.fileId), isNot(contains('candidate-0')));
      var libraryUpdates = 0;
      library.addListener(() => libraryUpdates++);
      final spaces = LearningSpacesController(facade);
      await spaces.select('project-deep');
      await tester.pumpWidget(MaterialApp(
          home: LearningSpaceHomeWorkspace(
        projectId: 'project-deep',
        controller: spaces,
        fileController: library,
        onDeleted: () {},
      )));
      await tester.pumpAndSettle();
      await tester.tap(find.text('添加').first);
      await tester.pumpAndSettle();
      final sheet = find.byType(BottomSheet);
      expect(find.descendant(of: sheet, matching: find.text('notes.md')),
          findsNothing);
      expect(find.descendant(of: sheet, matching: find.byType(ListTile)),
          findsNWidgets(2));
      await tester.tap(
          find.descendant(of: sheet, matching: find.text('candidate-0.pdf')));
      await tester.pumpAndSettle();
      expect(projects.files['project-deep'], contains('candidate-0'));
      await tester.tap(find.text('添加').first);
      await tester.pumpAndSettle();
      expect(find.text('没有可添加的文件'), findsOneWidget);
      expect(libraryUpdates, 0);
      expect(library.view, originalView);
      expect(library.selectedFolderId, originalFolder);
      expect(library.files, same(originalFiles));
      expect(library.query, 'no match');
    });
  }

  for (final change in [
    'space removed during query',
    'file removed before attach',
    'space removed before attach',
    'already attached before tap'
  ]) {
    testWidgets('space file picker handles $change', (tester) async {
      final files = _Files();
      final projects = _Projects();
      final facade = _facade(files: files, projects: projects);
      projects.files['project-deep']!.clear();
      final spaces = LearningSpacesController(facade);
      await spaces.select('project-deep');
      await tester.pumpWidget(MaterialApp(
          home: LearningSpaceHomeWorkspace(
        projectId: 'project-deep',
        controller: spaces,
        fileController: FileLibraryController(facade),
        onDeleted: () {},
      )));
      final duringQuery = change == 'space removed during query';
      if (duringQuery) files.listGate = Completer<void>();
      await tester.tap(find.text('添加').first);
      await tester.pump();
      if (duringQuery) {
        await projects.deleteProject('project-deep');
        files.listGate!.complete();
      }
      await tester.pumpAndSettle();
      if (duringQuery) {
        expect(find.text('学习空间已不存在'), findsOneWidget);
        expect(find.text('notes.md'), findsNothing);
        expect(find.text('没有可添加的文件'), findsNothing);
        return;
      }

      final candidate = find.descendant(
          of: find.byType(BottomSheet), matching: find.text('notes.md'));
      expect(candidate, findsOneWidget);
      final duplicate = change == 'already attached before tap';
      if (duplicate) {
        await projects.attachFile(
            projectId: 'project-deep', fileId: 'file-notes');
      } else if (change == 'file removed before attach') {
        files.values.remove('file-notes');
      } else {
        await projects.deleteProject('project-deep');
      }
      await tester.tap(candidate);
      await tester.pumpAndSettle();
      if (duplicate) {
        expect(projects.files['project-deep'], {'file-notes'});
        expect(find.text('notes.md'), findsOneWidget);
        expect(find.byType(SnackBar), findsNothing);
      } else {
        expect(find.text('未能添加文件，请确认文件和学习空间仍然存在后重试'), findsOneWidget);
        expect(projects.files['project-deep'] ?? <String>{}, isEmpty);
      }
    });
  }

  testWidgets('space file picker distinguishes read failure from no candidates',
      (tester) async {
    final files = _Files();
    final facade = _facade(files: files);
    final spaces = LearningSpacesController(facade);
    await spaces.select('project-deep');
    await tester.pumpWidget(MaterialApp(
        home: LearningSpaceHomeWorkspace(
      projectId: 'project-deep',
      controller: spaces,
      fileController: FileLibraryController(facade),
      onDeleted: () {},
    )));
    files.failReads = true;
    await tester.tap(find.text('添加').first);
    await tester.pumpAndSettle();
    expect(find.text('无法读取可添加的文件，请稍后重试'), findsOneWidget);
    expect(find.text('没有可添加的文件'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('learning-space home shows the failure state and retries',
      (tester) async {
    final projects = _Projects();
    final facade = _facade(projects: projects);
    await tester.binding.setSurfaceSize(const Size(1300, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.darkTheme,
        home: AssistantWorkspaceShell(
          facade: facade,
          conversationService: _conversationService(),
          agentSettingsService: _agentSettingsService(),
          startAgentTurn: _failedAgentTurn,
        ),
      ),
    );
    await tester.pumpAndSettle();

    projects.failReads = true;
    await tester.tap(
      find.byKey(const ValueKey<String>('u1-space-menu-project-deep')),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('u1-ux01-space-home-project-deep')),
    );
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey<String>('u1-ux0-error-state')),
      findsOneWidget,
    );
    expect(find.text(workspaceSafeError), findsWidgets);

    projects.failReads = false;
    await tester.tap(
      find.byKey(const ValueKey<String>('u1-ux0-error-retry')),
    );
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey<String>('u1-ux01-space-home-workspace')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('u1-ux0-error-state')),
      findsNothing,
    );
  });

  testWidgets('unclassified view shows the failure state and retries',
      (tester) async {
    final projects = _Projects();
    final facade = _facade(projects: projects);
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.lightTheme,
        home: AssistantWorkspaceShell(
          facade: facade,
          conversationService: _conversationService(),
          agentSettingsService: _agentSettingsService(),
          startAgentTurn: _failedAgentTurn,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(
      find.byKey(const ValueKey<String>('u1-ux0-open-drawer')),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('u1-ux01-open-learning-spaces')),
    );
    await tester.pumpAndSettle();

    projects.failReads = true;
    await tester.tap(
      find.byKey(const ValueKey<String>('u1-ux0-unclassified-view')),
    );
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey<String>('u1-ux0-error-state')),
      findsOneWidget,
    );
    expect(find.text(workspaceSafeError), findsOneWidget);

    projects.failReads = false;
    await tester.tap(
      find.byKey(const ValueKey<String>('u1-ux0-error-retry')),
    );
    await tester.pumpAndSettle();

    expect(find.text('没有未归类文件'), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('u1-ux0-error-state')),
      findsNothing,
    );
  });

  testWidgets('file detail shows the failure state and retries',
      (tester) async {
    final files = _Files();
    final projects = _Projects();
    final facade = _facade(files: files, projects: projects);
    files.values['file-other'] = LibraryFile(
      fileId: 'file-other',
      displayName: 'other.md',
      mimeType: 'text/markdown',
      sizeBytes: 512,
      sha256: _sha,
      storageKey: 'library/file-other',
      createdAt: DateTime.utc(2026, 8, 9, 2),
    );
    await tester.binding.setSurfaceSize(const Size(1300, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.darkTheme,
        home: AssistantWorkspaceShell(
          facade: facade,
          conversationService: _conversationService(),
          agentSettingsService: _agentSettingsService(),
          startAgentTurn: _failedAgentTurn,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(
      find.byKey(const ValueKey<String>('u1-ux01-open-file-library')),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('u1-ux01-file-file-notes')),
    );
    await tester.pumpAndSettle();
    expect(find.text('文件详情'), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();

    files.failReads = true;
    await tester.tap(
      find.byKey(const ValueKey<String>('u1-ux01-file-file-other')),
    );
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey<String>('u1-ux0-error-state')),
      findsOneWidget,
    );

    files.failReads = false;
    await tester.tap(
      find.byKey(const ValueKey<String>('u1-ux0-error-retry')),
    );
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey<String>('u1-file-space-project-deep')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('u1-ux0-error-state')),
      findsNothing,
    );
    expect(tester.takeException(), isNull);
  });

  group('W0 proposal approval presentation', () {
    testWidgets(
      'renders the exact preview card and approves through the proposal '
      'identity',
      (tester) async {
        final facade = _facade();
        final turn = _UiTurnHarness();
        final persistence = _FakeProposalPersistence();
        final service = AgentWriteProposalService(persistence);
        final controller = ConversationController(
          _conversationService(repo: _MemoryConversations()),
          agentSettingsService: _agentSettingsService(),
          startAgentTurn: turn.start,
          proposalService: service,
        );
        addTearDown(controller.dispose);
        await controller.load();
        await controller.send('question');
        final proposal = await _primeProposal(persistence, service);
        final staged = _waitForControllerState(
          controller,
          () => controller.hasProposalCard,
        );
        turn.events.add(
          AgentTurnProposalStaged(
            proposalId: proposal.id,
            outcome: 'pending',
            preview: _proposalPreviewMap(),
          ),
        );
        await staged;

        await tester.binding.setSurfaceSize(const Size(1300, 800));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        await tester.pumpWidget(
          MaterialApp(
            home: AssistantScreen(
              spacesController: LearningSpacesController(facade),
              fileController: FileLibraryController(facade),
              conversationController: controller,
              showGlobalMenu: false,
            ),
          ),
        );
        await tester.pump();

        expect(
          find.byKey(const ValueKey<String>('w0-proposal-card')),
          findsOneWidget,
        );
        expect(find.textContaining('w0_u1_synthetic_bank'), findsOneWidget);
        expect(find.textContaining('Stem.'), findsOneWidget);
        expect(find.textContaining('A. first'), findsOneWidget);
        expect(
          find.text('\u5f53\u524d\u7b54\u6848\uff1a\u672a\u586b\u5199'),
          findsOneWidget,
        );
        expect(
          find.text('\u62df\u5199\u5165\u7b54\u6848\uff1aanswer'),
          findsOneWidget,
        );
        expect(
          tester
              .widget<FilledButton>(
                find.byKey(const ValueKey<String>('w0-proposal-approve')),
              )
              .onPressed,
          isNull,
        );

        final assistant = ConversationMessage(
          messageId: 'assistant-ui',
          conversationId: 'conversation-test',
          sequence: 2,
          role: ConversationMessageRole.assistant,
          content: 'done',
          createdAt: DateTime.fromMillisecondsSinceEpoch(2, isUtc: true),
        );
        await tester.runAsync<void>(() async {
          final terminal = _waitForControllerState(
            controller,
            () => !controller.hasActiveTurn,
          );
          turn.complete(AgentTurnSuccess(assistantMessage: assistant));
          await terminal;
        });
        await tester.pump();
        expect(
          tester
              .widget<FilledButton>(
                find.byKey(const ValueKey<String>('w0-proposal-approve')),
              )
              .onPressed,
          isNotNull,
        );

        await tester.tap(
          find.byKey(const ValueKey<String>('w0-proposal-approve')),
        );
        await tester.pump();
        await _waitForControllerState(
          controller,
          () =>
              controller.proposalOutcome == AgentWriteProposalOutcome.committed,
        );
        await tester.pump();

        expect(
          find.textContaining('\u5df2\u5199\u5165\u7b54\u6848'),
          findsOneWidget,
        );
        expect(persistence.commitCalls, hasLength(1));
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets('failed admission leaves no preview card', (tester) async {
      final prepared = (await tester.runAsync(_prepareSuccessPresentation))!;
      addTearDown(prepared.dispose);
      await tester.binding.setSurfaceSize(const Size(1300, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        MaterialApp(
          home: AssistantScreen(
            spacesController: prepared.spacesController,
            fileController: prepared.fileController,
            conversationController: prepared.conversationController,
            showGlobalMenu: false,
          ),
        ),
      );
      await tester.pump();

      expect(
        find.byKey(const ValueKey<String>('w0-proposal-card')),
        findsNothing,
      );
      expect(tester.takeException(), isNull);
    });
  });
}

final class _FakeProposalPersistence implements AgentWritePersistencePort {
  _FakeProposalPersistence({AgentWriteAdmissionResult? admissionResult})
      : admissionResult = admissionResult ??
            AgentWriteAdmissionGranted(
              AgentWriteAdmittedTarget(
                storageId: 'a3f9c2e4-5b6d-4e7f-8a9b-0c1d2e3f4a5b',
                bankName: 'w0_u1_synthetic_bank',
                draft: _w0Draft(),
              ),
            );

  AgentWriteAdmissionResult admissionResult;
  final commitCalls = <AgentWriteCommitRequest>[];

  @override
  Future<AgentWriteAdmissionResult> admitStagingTarget(
    AgentWriteAdmissionRequest request,
  ) async {
    return admissionResult;
  }

  @override
  Future<void> commitApproved(AgentWriteCommitRequest request) async {
    commitCalls.add(request);
  }
}

RichContent _w0Text(String text) {
  return RichContent(nodes: <ContentNode>[TextNode(text)]);
}

QuestionDraftV2 _w0Draft() {
  return QuestionDraftV2(
    questionId: 'w0_u1_content_q',
    kind: QuestionKind.shortAnswer,
    questionNumber: 1,
    stem: _w0Text('Stem.'),
    explanation: _w0Text('Explanation.'),
  );
}

/// Structured preview mirroring the Application-owned tool contract.
Map<String, Object?> _proposalPreviewMap() {
  return <String, Object?>{
    'bank_name': 'w0_u1_synthetic_bank',
    'stem': <Map<String, Object?>>[
      <String, Object?>{'type': 'text', 'text': 'Stem.'},
    ],
    'options': <Map<String, Object?>>[
      <String, Object?>{
        'label': 'A',
        'content': <Map<String, Object?>>[
          <String, Object?>{'type': 'text', 'text': 'first'},
        ],
      },
    ],
    'proposed_answer': <String, Object?>{
      'kind': 'content',
      'nodes': <Map<String, Object?>>[
        <String, Object?>{'type': 'text', 'text': 'answer'},
      ],
    },
  };
}

Future<AgentWriteProposal> _primeProposal(
  _FakeProposalPersistence persistence,
  AgentWriteProposalService service,
) async {
  final staged = await service.stageProposal(
    admissionRequest: AgentWriteAdmissionRequest(
      sourceConversationId: 'conversation-test',
      sourceMessageId: 'message-test',
      scope: ConversationScope.global(),
      targetStorageId: 'a3f9c2e4-5b6d-4e7f-8a9b-0c1d2e3f4a5b',
    ),
    proposedAnswer: ContentAnswer(content: _w0Text('answer')),
  );
  return (staged as AgentWriteStageResultStaged).proposal;
}
