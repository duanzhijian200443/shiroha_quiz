import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../application/study_query/study_query_dtos.dart';
import '../../application/file_library/library_file_deletion.dart';
import '../../application/file_library/library_folder_repository.dart';
import '../../application/u1_workspace/u1_workspace_dtos.dart';
import '../../application/u1_workspace/u1_workspace_facade.dart';

const String workspaceSafeError = '暂时无法读取学习空间数据，请稍后重试';

typedef LearningSpaceDeleteGuard = String? Function(String projectId);

typedef _SpaceSnapshot = ({LearningSpaceDetail? detail, String? error});

class _OpeningHome {
  _OpeningHome(this.projectId);

  final String projectId;
  int revision = 0;
}

class LearningSpacesController extends ChangeNotifier {
  LearningSpacesController(
    this.facade, {
    this.deleteGuard,
  });

  final U1WorkspaceFacade facade;
  final LearningSpaceDeleteGuard? deleteGuard;

  List<LearningSpaceSummary> spaces = const <LearningSpaceSummary>[];
  List<QuestionBankSummary> availableBanks = const <QuestionBankSummary>[];
  UnclassifiedAssets? unclassifiedAssets;
  bool isLoadingList = false;
  String? listErrorMessage;
  bool isLoadingUnclassified = false;
  String? unclassifiedErrorMessage;

  int _listRequest = 0;
  int _unclassifiedRequest = 0;
  int _selection = 0;
  int _detailRequest = 0;
  int _navigation = 0;
  Completer<void>? _spaceAction;
  _OpeningHome? _openingHome;
  String? _selectedProjectId;
  _SpaceSnapshot? _snapshot;
  bool isLoadingDetail = false;
  bool _disposed = false;

  String? get selectedProjectId => _selectedProjectId;
  LearningSpaceDetail? get selectedDetail => _snapshot?.detail;
  String? get detailErrorMessage => _snapshot?.error;
  bool get hasOpeningHome => _openingHome != null;

  McpWorkspaceProjection get mcpProjection => facade.mcpProjection;

  bool get hasSpaceAction => _spaceAction != null;

  /// Holds the current entry while its space menu or confirmation owns input.
  /// The callback releases only that menu, even if another opened meanwhile.
  VoidCallback holdSpaceAction() {
    _finishSpaceAction();
    final action = _spaceAction = Completer<void>();
    return () {
      if (identical(_spaceAction, action)) _finishSpaceAction();
    };
  }

  void _finishSpaceAction() {
    final action = _spaceAction;
    _spaceAction = null;
    action?.complete();
  }

  int beginNavigation() {
    final intent = ++_navigation;
    _openingHome = null;
    _finishSpaceAction();
    return intent;
  }

  bool ownsNavigation(int intent) => !_disposed && intent == _navigation;

  Future<void> load() async {
    if (_disposed) return;
    final request = ++_listRequest;
    isLoadingList = true;
    listErrorMessage = null;
    notifyListeners();
    if (_disposed || request != _listRequest) return;
    try {
      final loadedSpaces = await facade.listLearningSpaces();
      if (_disposed || request != _listRequest) return;
      spaces = loadedSpaces;
      final banks = await facade.listQuestionBanks();
      if (_disposed || request != _listRequest) return;
      availableBanks = banks;
    } catch (_) {
      if (_disposed || request != _listRequest) return;
      listErrorMessage = workspaceSafeError;
    }
    isLoadingList = false;
    notifyListeners();
  }

  Future<void> loadUnclassified() async {
    if (_disposed) return;
    final request = ++_unclassifiedRequest;
    isLoadingUnclassified = true;
    unclassifiedErrorMessage = null;
    notifyListeners();
    if (_disposed || request != _unclassifiedRequest) return;
    try {
      final assets = await facade.getUnclassifiedAssets();
      if (_disposed || request != _unclassifiedRequest) return;
      unclassifiedAssets = assets;
    } catch (_) {
      if (_disposed || request != _unclassifiedRequest) return;
      unclassifiedErrorMessage = workspaceSafeError;
    }
    isLoadingUnclassified = false;
    notifyListeners();
  }

  /// Selects or retries the detail in the already displayed workspace.
  Future<bool> select(String projectId) async {
    if (_disposed) return false;
    if (hasOpeningHome) beginNavigation();
    final selection = ++_selection;
    _selectedProjectId = projectId;
    await _refreshSelected(projectId);
    return !_disposed && selection == _selection;
  }

  Future<_SpaceSnapshot> _readSnapshot(String projectId) async {
    try {
      final detail = await facade.getLearningSpace(projectId);
      return (detail: detail, error: detail == null ? '学习空间已不存在' : null);
    } catch (_) {
      return (detail: null, error: workspaceSafeError);
    }
  }

  Future<void> _refreshSelected(String projectId) async {
    final request = ++_detailRequest;
    isLoadingDetail = true;
    _snapshot = null;
    notifyListeners();
    if (_disposed || request != _detailRequest) return;
    final snapshot = await _readSnapshot(projectId);
    if (_disposed || request != _detailRequest) return;
    _snapshot = snapshot;
    isLoadingDetail = false;
    notifyListeners();
  }

  /// Stages a candidate independently of the home the user is still viewing.
  /// Publishes its success or retryable error and opens it in the same turn.
  Future<void> openHome(
    String projectId, {
    required int navigation,
    required bool Function() canOpen,
    required VoidCallback open,
  }) async {
    if (!ownsNavigation(navigation)) return;
    final opening = _openingHome = _OpeningHome(projectId);
    late _SpaceSnapshot candidate;
    late int revision;
    do {
      revision = opening.revision;
      candidate = await _readSnapshot(projectId);
      while (identical(_openingHome, opening) && _spaceAction != null) {
        await _spaceAction!.future;
      }
      if (!identical(_openingHome, opening)) return;
      // A write to this target can finish while its menu holds navigation.
    } while (revision != opening.revision);

    _openingHome = null;
    if (!canOpen()) return;
    ++_selection;
    ++_detailRequest;
    _selectedProjectId = projectId;
    _snapshot = candidate;
    isLoadingDetail = false;
    open();
    if (!_disposed) notifyListeners();
  }

  Future<LearningSpaceSummary?> create(String displayName) async {
    if (_disposed) return null;
    final navigation = _navigation;
    try {
      final created = await facade.createLearningSpace(displayName);
      await load();
      return created;
    } catch (_) {
      if (ownsNavigation(navigation)) {
        listErrorMessage = '无法创建学习空间，请检查名称后重试';
        notifyListeners();
      }
      return null;
    }
  }

  Future<bool> rename(String projectId, String displayName) => _mutateDetail(
        projectId,
        () => facade.renameLearningSpace(
          projectId: projectId,
          displayName: displayName,
        ),
        failureMessage: '无法重命名学习空间，请检查名称后重试',
      );

  Future<bool> confirmDelete(
      String projectId, Future<bool?> Function() ask) async {
    if (_disposed) return false;
    final release = holdSpaceAction();
    try {
      if (await ask() != true) return false;
      // An unrelated deletion can refresh its lists after the dialog closes.
      if (_openingHome?.projectId != projectId) release();
      return await delete(projectId);
    } finally {
      release();
    }
  }

  Future<bool> delete(String projectId) async {
    if (_disposed) return false;
    final navigation = _navigation;
    final blockedMessage = deleteGuard?.call(projectId);
    if (blockedMessage != null) {
      listErrorMessage = blockedMessage;
      notifyListeners();
      return false;
    }
    try {
      await facade.deleteLearningSpace(projectId);
      if (_disposed) return true;
      if (_openingHome?.projectId == projectId) _openingHome = null;
      if (_selectedProjectId == projectId) {
        ++_selection;
        ++_detailRequest;
        _selectedProjectId = null;
        _snapshot = null;
        isLoadingDetail = false;
      }
      spaces = spaces.where((space) => space.projectId != projectId).toList();
      await load();
      return true;
    } catch (_) {
      if (ownsNavigation(navigation)) {
        listErrorMessage = '无法删除学习空间，请稍后重试';
        notifyListeners();
      }
      return false;
    }
  }

  Future<bool> attachFile(String projectId, String fileId) =>
      _mutateDetail(projectId, () {
        return facade.attachFile(projectId: projectId, fileId: fileId);
      });

  Future<void> detachFile(String projectId, String fileId) =>
      _mutateDetail(projectId, () {
        return facade.detachFile(projectId: projectId, fileId: fileId);
      });

  Future<void> attachBank(String projectId, String bankName) =>
      _mutateDetail(projectId, () {
        return facade.attachBank(projectId: projectId, bankName: bankName);
      });

  Future<void> detachBank(String projectId, String bankName) =>
      _mutateDetail(projectId, () {
        return facade.detachBank(projectId: projectId, bankName: bankName);
      });

  Future<bool> _mutateDetail(
    String projectId,
    Future<void> Function() action, {
    String failureMessage = '无法更新关联，请稍后重试',
  }) async {
    if (_disposed) return false;
    final selection = _selection;
    try {
      await action();
      if (_disposed) return true;
      final opening = _openingHome;
      if (opening != null && opening.projectId == projectId) ++opening.revision;
      final visibleSelection = _selection;
      await load();
      if (!_disposed &&
          visibleSelection == _selection &&
          selectedProjectId == projectId) {
        await _refreshSelected(projectId);
      }
      return true;
    } catch (_) {
      if (!_disposed &&
          selection == _selection &&
          selectedProjectId == projectId) {
        listErrorMessage = failureMessage;
        notifyListeners();
      }
      return false;
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _openingHome = null;
    _finishSpaceAction();
    super.dispose();
  }
}

class FileLibraryController extends ChangeNotifier {
  FileLibraryController(this.facade);

  final U1WorkspaceFacade facade;

  FileLibraryView view = FileLibraryView.all;
  List<LibraryFileSummary> files = const <LibraryFileSummary>[];
  List<LibraryFolderSummary> folders = const <LibraryFolderSummary>[];
  List<LearningSpaceSummary> spaces = const <LearningSpaceSummary>[];
  String? selectedFolderId;
  LibraryFileDetail? selectedDetail;
  LibraryFileDeletionResult? lastDeletionResult;
  LibraryFileArtifactState? artifactState;
  LibraryFileArtifactState? artifactActionFailure;
  FileLibraryView? _snapshotView;
  String? _snapshotFolderId;
  int _listRequest = 0;
  int _detailRequest = 0;
  int _metadataRefresh = 0;
  int _artifactRead = 0;
  bool isArtifactBusy = false;
  bool isLoading = false;
  String query = '';
  String? listErrorMessage;
  String? detailErrorMessage;

  /// Feedback for file and folder actions.
  String? errorMessage;
  bool _disposed = false;
  final Map<String, Future<bool>> _pendingFileDeletions =
      <String, Future<bool>>{};

  /// A pushed file route can stay mounted after its controller's owner leaves.
  bool get isDisposed => _disposed;

  bool isFileDeletionPending(String fileId) =>
      _pendingFileDeletions.containsKey(fileId);

  bool get hasSnapshotForSelection => selectedFolderId != null
      ? selectedFolderId == _snapshotFolderId
      : _snapshotFolderId == null && view == _snapshotView;

  List<LibraryFileSummary> get visibleFiles {
    final normalized = query.trim().toLowerCase();
    if (normalized.isEmpty) return files;
    return files
        .where((file) => file.displayName.toLowerCase().contains(normalized))
        .toList(growable: false);
  }

  Future<void> load({FileLibraryView? nextView}) async {
    if (_disposed) return;
    final request = ++_listRequest;
    if (nextView != null) {
      view = nextView;
      selectedFolderId = null;
    }
    final requestedView = view;
    final folderId = selectedFolderId;
    isLoading = true;
    listErrorMessage = null;
    errorMessage = null;
    notifyListeners();
    if (!_isCurrentLoad(request)) return;
    try {
      final loadedFolders = await facade.listLibraryFolders();
      if (!_isCurrentLoad(request)) return;
      final loadedFiles = folderId == null
          ? await facade.listLibraryFiles(view: requestedView)
          : await facade.listFilesInLibraryFolder(folderId);
      if (!_isCurrentLoad(request)) return;
      final loadedSpaces = await facade.listLearningSpaces();
      if (!_isCurrentLoad(request)) return;
      folders = loadedFolders;
      files = loadedFiles;
      spaces = loadedSpaces;
      _snapshotFolderId = folderId;
      _snapshotView = requestedView;
    } catch (_) {
      if (!_isCurrentLoad(request)) return;
      listErrorMessage = '暂时无法读取文件库，请稍后重试';
    }
    isLoading = false;
    notifyListeners();
  }

  bool _isCurrentLoad(int request) => !_disposed && request == _listRequest;

  Future<void> selectFolder(String folderId) async {
    if (_disposed) return;
    selectedFolderId = folderId;
    await load();
  }

  Future<LibraryFolderSummary?> createFolder(String displayName) async {
    if (_disposed) return null;
    try {
      final created = await facade.createLibraryFolder(displayName);
      await load();
      return created;
    } catch (error) {
      _reportActionError(_folderError(error, action: '创建'));
      return null;
    }
  }

  Future<bool> renameFolder(String folderId, String displayName) async {
    if (_disposed) return false;
    try {
      await facade.renameLibraryFolder(
        folderId: folderId,
        displayName: displayName,
      );
      await load();
      return true;
    } catch (error) {
      _reportActionError(_folderError(error, action: '重命名'));
      return false;
    }
  }

  Future<bool> deleteFolder(String folderId) async {
    if (_disposed) return false;
    try {
      await facade.deleteLibraryFolder(folderId);
      if (_disposed) return true;
      if (selectedFolderId == folderId) {
        selectedFolderId = null;
        view = FileLibraryView.unclassified;
      }
      await load();
      return true;
    } catch (error) {
      _reportActionError(_folderError(error, action: '删除'));
      return false;
    }
  }

  Future<bool> moveFile({
    required String fileId,
    String? folderId,
  }) async {
    if (_disposed) return false;
    try {
      if (folderId == null) {
        await facade.removeLibraryFileFromFolder(fileId);
      } else {
        await facade.moveLibraryFileToFolder(
          fileId: fileId,
          folderId: folderId,
        );
      }
      await load();
      await _refreshSelectedMetadata(fileId);
      return true;
    } catch (error) {
      _reportActionError(_folderError(error, action: '移动'));
      return false;
    }
  }

  /// Presentation-facing destructive entry. The facade remains the only
  /// authority exposed to this controller.
  Future<bool> deleteFile(String fileId) {
    final pending = _pendingFileDeletions[fileId];
    if (pending != null) return pending;
    if (_disposed) return Future.value(false);

    late final Future<bool> operation;
    operation = _deleteFileOnce(fileId).whenComplete(() {
      if (identical(_pendingFileDeletions[fileId], operation)) {
        _pendingFileDeletions.remove(fileId);
        if (!_disposed) notifyListeners();
      }
    });
    _pendingFileDeletions[fileId] = operation;
    if (!_disposed) notifyListeners();
    return operation;
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }

  Future<bool> _deleteFileOnce(String fileId) async {
    errorMessage = null;
    lastDeletionResult = null;
    try {
      final result = await facade.deleteLibraryFile(fileId);
      if (_disposed) return true;
      lastDeletionResult = result;
      if (selectedDetail?.file.fileId == fileId) {
        ++_detailRequest;
        selectedDetail = null;
        artifactState = null;
        artifactActionFailure = null;
      }
      await load();
      return true;
    } catch (_) {
      _reportActionError('删除失败，请稍后重试；文件状态未改变');
      return false;
    }
  }

  void setQuery(String value) {
    query = value;
    notifyListeners();
  }

  int get currentSelection => _detailRequest;

  bool isCurrentSelection(int request) =>
      !_disposed && request == _detailRequest;

  Future<int> select(String fileId) async {
    final request = ++_detailRequest;
    selectedDetail = null;
    artifactState = null;
    artifactActionFailure = null;
    try {
      final detail = await facade.getLibraryFileDetail(fileId);
      if (!isCurrentSelection(request)) return request;
      selectedDetail = detail;
      detailErrorMessage = detail == null ? '文件已不存在' : null;
      if (detail != null) {
        await loadArtifactStatus(fileId);
        return request;
      }
    } catch (_) {
      if (!isCurrentSelection(request)) return request;
      detailErrorMessage = '暂时无法读取文件详情，请稍后重试';
    }
    notifyListeners();
    return request;
  }

  Future<void> _refreshSelectedMetadata(String fileId) async {
    if (_disposed || selectedDetail?.file.fileId != fileId) return;
    final selection = _detailRequest;
    final refresh = ++_metadataRefresh;
    final detail = await facade.getLibraryFileDetail(fileId);
    if (!isCurrentSelection(selection) || refresh != _metadataRefresh) return;
    selectedDetail = detail;
    if (detail == null) {
      ++_detailRequest;
      artifactState = null;
      artifactActionFailure = null;
      detailErrorMessage = '文件已不存在';
    }
    notifyListeners();
  }

  Future<void> loadArtifactStatus(String fileId) async {
    final selection = _detailRequest;
    final read = ++_artifactRead;
    artifactActionFailure = null;
    artifactState = null;
    notifyListeners();
    LibraryFileArtifactState state;
    try {
      state = await facade.getLibraryFileArtifactStatus(fileId);
    } catch (_) {
      state = const LibraryFileArtifactState(
        status: LibraryFileArtifactStatus.failed,
        errorMessage: '暂时无法读取解析状态，请稍后重试',
      );
    }
    if (!isCurrentSelection(selection) || read != _artifactRead) return;
    artifactState = state;
    notifyListeners();
  }

  Future<LibraryFileArtifactState> parseFile(
    String fileId, {
    required int? expectedRevision,
    bool useOcr = false,
  }) async {
    final request = _detailRequest;
    final current = artifactState;
    if (isArtifactBusy ||
        selectedDetail?.file.fileId != fileId ||
        current == null ||
        current.revision != expectedRevision ||
        (expectedRevision == null &&
            current.status != LibraryFileArtifactStatus.none)) {
      return const LibraryFileArtifactState(
          status: LibraryFileArtifactStatus.unavailable);
    }
    isArtifactBusy = true;
    artifactActionFailure = null;
    notifyListeners();
    try {
      final result = expectedRevision != null
          ? await facade.reparseLibraryFile(fileId,
              expectedRevision: expectedRevision, useOcr: useOcr)
          : useOcr
              ? await facade.ensureLibraryFileOcrPdf(fileId)
              : await facade.ensureLibraryFileParsed(fileId);
      if (!isCurrentSelection(request)) {
        if (!_disposed &&
            result.status == LibraryFileArtifactStatus.available &&
            selectedDetail?.file.fileId == fileId) {
          // A reopened detail observes the committed generation through F1.
          await loadArtifactStatus(fileId);
        }
        return const LibraryFileArtifactState(
            status: LibraryFileArtifactStatus.unavailable);
      }
      if (result.status == LibraryFileArtifactStatus.available) {
        ++_artifactRead;
        artifactState = result;
      } else {
        artifactActionFailure = result;
      }
      return result;
    } catch (_) {
      final result = LibraryFileArtifactState(
        status: LibraryFileArtifactStatus.failed,
        errorMessage: useOcr ? '文件 OCR 解析失败，请稍后重试。' : '文件解析遇到错误，请稍后重试',
      );
      if (isCurrentSelection(request)) {
        artifactActionFailure = result;
      }
      return result;
    } finally {
      isArtifactBusy = false;
      if (!_disposed) notifyListeners();
    }
  }

  Future<bool> ingest({
    required String externalPath,
    required String displayName,
  }) async {
    final outcome =
        await ingestFiles([(path: externalPath, name: displayName)]);
    return outcome.added == 1;
  }

  Future<({int added, String message})> ingestFiles(
    Iterable<({String? path, String name})> selection,
  ) async {
    var added = 0;
    var failed = 0;
    String? ingestionError;
    for (final file in selection) {
      if (_disposed) break;
      final path = file.path;
      if (path == null || path.trim().isEmpty) {
        failed++;
        continue;
      }
      try {
        await facade.ingestSelectedFile(
            externalPath: path, displayName: file.name);
        added++;
      } catch (_) {
        ingestionError = '无法添加文件，请确认文件可读取后重试';
        failed++;
      }
    }
    final message = switch ((added, failed)) {
      (1, 0) => '文件已添加到“未分类”',
      (0, 1) => ingestionError ?? '无法读取所选文件',
      (_, 0) => '已添加 $added 个文件',
      _ => '已添加 $added 个文件，已知失败 $failed 个',
    };
    if (added > 0 && !_disposed) {
      await load();
    } else if (ingestionError != null) {
      _reportActionError(message);
    }
    return (added: added, message: message);
  }

  Future<void> setProjectRelation({
    required String fileId,
    required String projectId,
    required bool attached,
  }) async {
    if (_disposed) return;
    try {
      if (attached) {
        await facade.attachFile(projectId: projectId, fileId: fileId);
      } else {
        await facade.detachFile(projectId: projectId, fileId: fileId);
      }
      await load();
      await _refreshSelectedMetadata(fileId);
    } catch (_) {
      _reportActionError('无法更新文件关联，请稍后重试');
    }
  }

  void _reportActionError(String message) {
    if (_disposed) return;
    errorMessage = message;
    notifyListeners();
  }

  String _folderError(Object error, {required String action}) {
    if (error is LibraryFolderException) {
      return switch (error.failure) {
        LibraryFolderFailure.invalidName => '文件夹名称无效',
        LibraryFolderFailure.duplicateName => '已存在同名文件夹',
        LibraryFolderFailure.folderNotFound => '文件夹已不存在',
        LibraryFolderFailure.fileNotFound => '文件已不存在',
        LibraryFolderFailure.folderIdConflict ||
        LibraryFolderFailure.dataCorrupt ||
        LibraryFolderFailure.temporarilyUnavailable =>
          '暂时无法$action文件夹，请稍后重试',
      };
    }
    return '暂时无法$action文件夹，请稍后重试';
  }
}
