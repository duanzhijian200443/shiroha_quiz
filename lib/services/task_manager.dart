import 'dart:async';
import 'dart:convert';
import 'dart:math';
import '../application/task_center/retry_file_selection.dart';
import '../application/home_training_result.dart';
import '../data/models/task_center_task_identity.dart';
import '../application/answer_completion/document_question_set_seed.dart';
import 'package:flutter/material.dart';
import '../application/backup/backup_restore_gate.dart';
import '../application/import/import_target_selection.dart';
import 'package:shiroha_quiz/application/content/content_asset_authority.dart';
import 'package:shiroha_quiz/core/observability/app_logger.dart';
import 'package:shiroha_quiz/domain/backup/backup_manifest.dart';
import 'package:shiroha_quiz/data/models/import_task_cleanup.dart';
import 'package:shiroha_quiz/data/models/review_draft_cas.dart';
import 'package:shiroha_quiz/data/models/typed_import_commit_guard.dart';
import 'package:shiroha_quiz/data/models/question_identity.dart';
import 'package:shiroha_quiz/data/repositories/import_task_repository.dart';
import 'package:shiroha_quiz/services/import_pipeline/import_attempt_context.dart';
import 'package:shiroha_quiz/services/import_pipeline/candidate_asset_lease.dart';
import 'package:shiroha_quiz/services/import_pipeline/import_question_field_policy.dart';
import 'package:shiroha_quiz/services/import_pipeline/subjective_answer_distillation_snapshot_policy.dart';
import 'package:shiroha_quiz/services/import_review/import_review_metadata.dart';
import 'package:shiroha_quiz/services/import_review/explanation_edit_provenance.dart';
import 'package:shiroha_quiz/services/import_review/review_repair_edit.dart';

enum TaskStatus { processing, pendingReview, completed, error }

extension TaskStatusX on TaskStatus {
  bool get isFinalState =>
      this == TaskStatus.completed || this == TaskStatus.error;
}

ExplanationRetentionMode _readRetentionMode(
  Map<String, dynamic>? diagnostics,
  List<String> keys,
) {
  for (final key in keys) {
    if (diagnostics?.containsKey(key) == true) {
      return parseExplanationRetentionMode(diagnostics![key]);
    }
  }
  return ExplanationRetentionMode.subjectiveOnly;
}

/// Durable outcome of an ImportTask-only cleanup operation.
///
/// Cleanup never implies deletion of a Question or any confirmed learning
/// data. [failed] keeps the in-memory projection visible so the operation can
/// be retried against the durable row.
enum ImportTaskCleanupStatus {
  deleted,
  alreadyAbsent,
  busy,
  failed,
}

class ImportTask {
  final String id;
  final String title;
  TaskStatus status;
  String progressText;
  double percent;
  String? errorMsg;

  // 核心新增：暂存大模型解析出的脏数据和目标题库信息
  List<Map<String, dynamic>>? parsedData;
  String? bankName;
  String? folderName;

  // 断点续传新增字段
  String? sourceType; // 'text' 或 'vision'
  List<String>? pendingChunks;
  List<String>? failedChunks;

  // 4-H 新增：导入过程中的警告和诊断详情
  List<String>? warnings;
  Map<String, dynamic>? diagnostics;

  // 诊断元数据快捷获取
  String? get traceId => diagnostics?[TaskManager.keyTraceId]?.toString();
  String? get correlationId =>
      diagnostics?[TaskManager.keyCorrelationId]?.toString();
  String? get parentTraceId =>
      diagnostics?[TaskManager.keyParentTraceId]?.toString();
  String? get parseMode => diagnostics?[TaskManager.keyParseMode]?.toString();
  int get attemptNumber {
    final value = diagnostics?[TaskManager.keyAttemptNumber];
    return switch (value) {
      final int number when number > 0 => number,
      final num number when number > 0 => number.toInt(),
      final String number => int.tryParse(number) ?? 1,
      _ => 1,
    };
  }

  String? get attemptToken {
    final value = diagnostics?[TaskManager.keyAttemptToken];
    return value is String && value.trim().isNotEmpty ? value : null;
  }

  ImportAttemptState get attemptState {
    final value = diagnostics?[TaskManager.keyAttemptState];
    if (value is String) {
      for (final state in ImportAttemptState.values) {
        if (state.name == value) return state;
      }
    }
    return switch (status) {
      TaskStatus.processing => ImportAttemptState.running,
      TaskStatus.pendingReview ||
      TaskStatus.completed =>
        ImportAttemptState.readyForReview,
      TaskStatus.error => ImportAttemptState.failed,
    };
  }

  ImportAttemptRef? get attemptRef {
    final token = attemptToken;
    final currentTraceId = traceId;
    if (token == null ||
        currentTraceId == null ||
        currentTraceId.trim().isEmpty) {
      return null;
    }
    return ImportAttemptRef(
      taskId: id,
      attemptNumber: attemptNumber,
      attemptToken: token,
      traceId: currentTraceId,
    );
  }

  String? get batchId {
    final value = diagnostics?[TaskManager.keyBatchId];
    return value is String && value.isNotEmpty ? value : null;
  }

  int? get selectionIndex {
    final value = diagnostics?[TaskManager.keySelectionIndex];
    return value is num ? value.toInt() : null;
  }

  ExplanationRetentionMode get parseExplanationRetentionMode =>
      _readRetentionMode(
        diagnostics,
        const <String>[
          TaskManager.keyParseExplanationRetentionMode,
          TaskManager.keyExplanationRetentionMode,
        ],
      );

  ExplanationRetentionMode get reviewExplanationRetentionMode =>
      _readRetentionMode(
        diagnostics,
        const <String>[
          TaskManager.keyReviewExplanationRetentionMode,
          TaskManager.keyExplanationRetentionMode,
          TaskManager.keyParseExplanationRetentionMode,
        ],
      );

  /// Compatibility getter. Parse-time retention is the immutable task
  /// authority; review-time state is exposed separately above.
  ExplanationRetentionMode get explanationRetentionMode =>
      parseExplanationRetentionMode;
  Duration get elapsed {
    if (status == TaskStatus.processing) {
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      return Duration(seconds: (now - createdAt).clamp(0, 1 << 31));
    }
    final end = completedAt ?? createdAt;
    return Duration(seconds: (end - createdAt).clamp(0, 1 << 31));
  }

  final int createdAt;
  int? completedAt;
  int? attemptStartedAt;
  int? parsedAt;
  int? failedAt;

  ImportTask({
    required this.id,
    required this.title,
    this.status = TaskStatus.processing,
    this.progressText = '正在准备解析...',
    this.percent = 0.0,
    this.errorMsg,
    this.parsedData,
    this.bankName,
    this.folderName,
    this.sourceType,
    this.pendingChunks,
    this.failedChunks,
    this.warnings,
    this.diagnostics,
    int? createdAt,
    this.completedAt,
    this.attemptStartedAt,
    this.parsedAt,
    this.failedAt,
  }) : createdAt = createdAt ?? (DateTime.now().millisecondsSinceEpoch ~/ 1000);

  Map<String, dynamic> toMap() {
    return {
      'id': id,
      'title': title,
      'status': status.index,
      'progress_text': progressText,
      'percent': percent,
      'error_msg': errorMsg,
      'parsed_data': parsedData != null ? jsonEncode(parsedData) : null,
      'bank_name': bankName,
      'folder_name': folderName,
      'created_at': createdAt,
      'completed_at': completedAt,
      'attempt_started_at': attemptStartedAt,
      'parsed_at': parsedAt,
      'failed_at': failedAt,
      'source_type': sourceType,
      'pending_chunks':
          pendingChunks != null ? jsonEncode(pendingChunks) : null,
      'failed_chunks': failedChunks != null ? jsonEncode(failedChunks) : null,
      'warnings': warnings != null ? jsonEncode(warnings) : null,
      'diagnostics': diagnostics != null ? jsonEncode(diagnostics) : null,
    };
  }

  factory ImportTask.fromMap(Map<String, dynamic> map) {
    List<Map<String, dynamic>>? parsed;
    if (map['parsed_data'] != null) {
      try {
        final decoded = jsonDecode(map['parsed_data'] as String);
        if (decoded is List) {
          parsed =
              decoded.map((e) => Map<String, dynamic>.from(e as Map)).toList();
        }
      } catch (e) {
        debugPrint('Failed to decode parsed_data: $e');
      }
    }

    final statusIndex = map['status'] as int? ?? 0;
    final status =
        TaskStatus.values[statusIndex.clamp(0, TaskStatus.values.length - 1)];

    List<String>? pending;
    if (map['pending_chunks'] != null) {
      try {
        final decoded = jsonDecode(map['pending_chunks'] as String);
        if (decoded is List) {
          pending = decoded.map((e) => e.toString()).toList();
        }
      } catch (_) {}
    }

    List<String>? failed;
    if (map['failed_chunks'] != null) {
      try {
        final decoded = jsonDecode(map['failed_chunks'] as String);
        if (decoded is List) {
          failed = decoded.map((e) => e.toString()).toList();
        }
      } catch (_) {}
    }

    List<String>? warningsList;
    if (map['warnings'] != null) {
      try {
        final decoded = jsonDecode(map['warnings'] as String);
        if (decoded is List) {
          warningsList = decoded.map((e) => e.toString()).toList();
        }
      } catch (_) {}
    }

    Map<String, dynamic>? diagnosticsMap;
    if (map['diagnostics'] != null) {
      try {
        final decoded = jsonDecode(map['diagnostics'] as String);
        if (decoded is Map) {
          diagnosticsMap = Map<String, dynamic>.from(decoded);
        }
      } catch (_) {}
    }

    return ImportTask(
      id: map['id'] as String,
      title: map['title'] as String,
      status: status,
      progressText: map['progress_text'] as String? ?? '',
      percent: (map['percent'] as num? ?? 0.0).toDouble(),
      errorMsg: map['error_msg'] as String?,
      parsedData: parsed,
      bankName: map['bank_name'] as String?,
      folderName: map['folder_name'] as String?,
      createdAt: map['created_at'] as int?,
      completedAt: map['completed_at'] as int?,
      attemptStartedAt: map['attempt_started_at'] as int?,
      parsedAt: map['parsed_at'] as int?,
      failedAt: map['failed_at'] as int?,
      sourceType: map['source_type'] as String?,
      pendingChunks: pending,
      failedChunks: failed,
      warnings: warningsList,
      diagnostics: diagnosticsMap,
    );
  }
}

enum ReviewDraftSaveStatus {
  saved,
  stale,
  taskMissing,
  itemMissing,
  failed,
  commitInProgress,
}

/// RD0 only initializes the durable draft of a current typed document attempt.
/// Every non-materialized outcome leaves the parsed task available to Review.
enum InitialTypedDocumentReviewDraftStatus {
  materialized,
  alreadyMaterialized,
  ineligible,
  staleAttempt,
  failed,
}

class ReviewDraftSaveResult {
  const ReviewDraftSaveResult(this.status, {int? revision})
      : durableRevision = revision;

  final ReviewDraftSaveStatus status;
  final int? durableRevision;

  /// Compatibility projection for older callers. Only [durableRevision] is
  /// authoritative; invalid metadata and persistence failures expose null
  /// there instead of guessing a revision.
  int get revision => durableRevision ?? 0;

  bool get saved => status == ReviewDraftSaveStatus.saved;
}

/// Outcome of one typed commit lease acquisition.
enum TypedCommitLeaseStatus {
  acquired,
  taskMissing,
  taskNotPendingReview,
  staleAttempt,
  staleReviewDraft,
  commitInProgress,
}

final class TypedCommitLeaseResult {
  const TypedCommitLeaseResult(this.status, [this.lease]);

  const TypedCommitLeaseResult.acquired(TypedCommitAttemptLease lease)
      : this(TypedCommitLeaseStatus.acquired, lease);

  final TypedCommitLeaseStatus status;
  final TypedCommitAttemptLease? lease;
}

/// One exclusive typed commit lease for a task.
///
/// [leaseId] is an opaque random identifier and never contains question
/// content, paths or source ids.
final class TypedCommitAttemptLease {
  const TypedCommitAttemptLease({
    required this.leaseId,
    required this.taskId,
    required this.attemptToken,
    required this.attemptNumber,
    required this.reviewDraftRevision,
    required this.storageRoute,
    required this.storageReason,
  });

  final String leaseId;
  final String taskId;
  final String attemptToken;
  final int attemptNumber;
  final int reviewDraftRevision;
  final String storageRoute;
  final String storageReason;
}

enum LegacyCommitLeaseStatus {
  acquired,
  taskMissing,
  taskNotPendingReview,
  staleAttempt,
  staleReviewDraft,
  commitInProgress,
}

final class LegacyCommitLeaseResult {
  const LegacyCommitLeaseResult(this.status, [this.lease]);

  const LegacyCommitLeaseResult.acquired(LegacyCommitAttemptLease lease)
      : this(LegacyCommitLeaseStatus.acquired, lease);

  final LegacyCommitLeaseStatus status;
  final LegacyCommitAttemptLease? lease;
}

final class LegacyCommitAttemptLease {
  const LegacyCommitAttemptLease({
    required this.leaseId,
    required this.taskId,
    required this.attemptToken,
    required this.attemptNumber,
    required this.traceId,
    required this.reviewDraftRevision,
    required this.storageRoute,
    required this.storageReason,
  });

  final String leaseId;
  final String taskId;
  final String? attemptToken;
  final int? attemptNumber;
  final String? traceId;
  final int reviewDraftRevision;
  final String storageRoute;
  final String? storageReason;
}

/// Result of applying an already-durable typed completion to memory.
enum TypedDurableCompletionStatus {
  applied,
  taskRemovedDurable,
  staleLease,
  alreadyCompleted,
}

enum ImportAttemptWriteStatus {
  applied,
  stale,
  taskMissing,
  invalidState,
  persistenceFailed,
}

typedef _AttemptTransition = ImportAttemptWriteStatus? Function(
  ImportTask current,
  ImportTask next,
);

class TaskManager extends ChangeNotifier {
  static const String keyTraceId = '_traceId';
  static const String keyCorrelationId = '_correlationId';
  static const String keyParentTraceId = '_parentTraceId';
  static const String keyParseMode = '_parseMode';
  static const String keyBatchId = '_batchId';
  static const String keySelectionIndex = '_selectionIndex';
  static const String keyAttemptNumber =
      TypedImportCommitPersistence.keyAttemptNumber;
  static const String keyAttemptToken =
      TypedImportCommitPersistence.keyAttemptToken;
  static const String keyAttemptState =
      TypedImportCommitPersistence.keyAttemptState;
  static const String keyParseExplanationRetentionMode =
      ReviewDraftCasPersistence.keyParseExplanationRetentionMode;
  static const String keyReviewExplanationRetentionMode =
      ReviewDraftCasPersistence.keyReviewExplanationRetentionMode;
  static const String keyExplanationRetentionMode =
      ReviewDraftCasPersistence.keyExplanationRetentionMode;
  static const String keyReviewDraftRevision =
      TypedImportCommitPersistence.keyReviewDraftRevision;
  static const String keyReviewItemId = '_reviewItemId';
  static const String keyAnswerDistillationStatus =
      '_answer_distillation_status';
  static const String keyAnswerDistillationReason =
      '_answer_distillation_reason';
  static const String keyReviewRepairEdit = '_review_repair_v1';

  /// Review-draft marker for [ExplanationEditProvenance].
  ///
  /// Transient review state only: it lives in the persisted ReviewDraft question
  /// map and never enters the question schema or the typed snapshot payload.
  /// The provenance authority owns the stable value.
  static const String keyExplanationEditProvenance =
      explanationEditProvenanceKey;
  static const String keyImportStorageRoute =
      TypedImportCommitPersistence.keyImportStorageRoute;
  static const String keyImportStorageReason =
      TypedImportCommitPersistence.keyImportStorageReason;

  static final TaskManager _instance = TaskManager._internal();
  static TaskManager get instance => _instance;

  TaskManager._internal()
      : _repository = null,
        _nowUtcSeconds = _systemUtcSeconds,
        _persistTasks = true,
        _saveTaskOverride = null,
        _saveReviewDraftCasOverride = null,
        _loadTasksOverride = null,
        _deleteOldImportTasksOverride = null,
        _deleteTaskPersistenceOverride = null,
        _clearCompletedPersistenceOverride = null,
        _hasCleanupPersistence = true {
    ready = _loadTasksFromDb();
  }

  @visibleForTesting
  TaskManager.forTesting({
    int Function()? nowUtcSeconds,
    ImportTaskRepository? repository,
    Future<void> Function(Map<String, dynamic> taskMap)? saveTask,
    Future<ReviewDraftCasResult> Function({
      required String taskId,
      required ReviewDraftAttemptIdentity expectedAttempt,
      required int expectedRevision,
      required List<Map<String, dynamic>> questions,
      required String explanationRetentionMode,
    })? saveReviewDraftCas,
    Future<List<Map<String, dynamic>>> Function()? loadTasks,
    Future<void> Function(int olderThanUnix)? deleteOldImportTasks,
    Future<ImportTaskCleanupStatus> Function(String id)? deleteTaskPersistence,
    Future<List<String>> Function(
      Set<String> excludedIds,
      Set<String> candidateIds,
    )? clearCompletedPersistence,
  })  : _nowUtcSeconds = nowUtcSeconds ?? _systemUtcSeconds,
        _repository = repository,
        _persistTasks = repository != null ||
            saveTask != null ||
            saveReviewDraftCas != null,
        _saveTaskOverride = saveTask,
        _saveReviewDraftCasOverride = saveReviewDraftCas,
        _loadTasksOverride = loadTasks,
        _deleteOldImportTasksOverride = deleteOldImportTasks,
        _deleteTaskPersistenceOverride = deleteTaskPersistence,
        _clearCompletedPersistenceOverride = clearCompletedPersistence,
        _hasCleanupPersistence = repository != null ||
            saveTask != null ||
            deleteTaskPersistence != null ||
            clearCompletedPersistence != null {
    ready = loadTasks == null && deleteOldImportTasks == null
        ? Future<void>.value()
        : _loadTasksFromDb();
  }

  static int _systemUtcSeconds() =>
      DateTime.now().toUtc().millisecondsSinceEpoch ~/ 1000;
  final int Function() _nowUtcSeconds;
  final ImportTaskRepository? _repository;
  ImportTaskRepository get _taskRepository =>
      _repository ?? ImportTaskRepository.instance;

  bool _taskCenterAvailable = true;
  bool get taskCenterAvailable => _taskCenterAvailable;
  late Future<void> ready;
  final bool _persistTasks;
  final Future<void> Function(Map<String, dynamic> taskMap)? _saveTaskOverride;
  final Future<ReviewDraftCasResult> Function({
    required String taskId,
    required ReviewDraftAttemptIdentity expectedAttempt,
    required int expectedRevision,
    required List<Map<String, dynamic>> questions,
    required String explanationRetentionMode,
  })? _saveReviewDraftCasOverride;
  final Future<List<Map<String, dynamic>>> Function()? _loadTasksOverride;
  final Future<void> Function(int olderThanUnix)? _deleteOldImportTasksOverride;
  final Future<ImportTaskCleanupStatus> Function(String id)?
      _deleteTaskPersistenceOverride;
  final Future<List<String>> Function(
    Set<String> excludedIds,
    Set<String> candidateIds,
  )? _clearCompletedPersistenceOverride;
  final bool _hasCleanupPersistence;
  Future<void> _reviewDraftWriteTail = Future<void>.value();
  int _pendingReviewWrites = 0;
  final Map<String, Future<void>> _attemptWriteTails = <String, Future<void>>{};
  final Map<String, Future<void>> _taskWriteTails = <String, Future<void>>{};
  final Map<String, TypedCommitAttemptLease> _typedCommitLeases =
      <String, TypedCommitAttemptLease>{};
  final Map<String, LegacyCommitAttemptLease> _legacyCommitLeases =
      <String, LegacyCommitAttemptLease>{};
  final Set<String> _cleanupInProgress = <String>{};
  static final Random _leaseRandom = Random.secure();

  final List<ImportTask> tasks = [];

  /// B0-I0 in-memory invalidation. Waits for the serialized review-draft
  /// queue before clearing pre-restore transient Import task projections and
  /// typed commit state. The restored durable `import_tasks` table is already
  /// empty.
  Future<void> resetTransientStateForRestore() async {
    await _drainAllTaskWrites();
    tasks.clear();
    _taskCenterAvailable = true;
    _attemptWriteTails.clear();
    _taskWriteTails.clear();
    _typedCommitLeases.clear();
    _legacyCommitLeases.clear();
    _cleanupInProgress.clear();
    _reviewDraftWriteTail = Future<void>.value();
    ready = Future<void>.value();
    notifyListeners();
  }

  int get processingCount =>
      tasks.where((t) => t.status == TaskStatus.processing).length;
  int get pendingCount =>
      tasks.where((t) => t.status == TaskStatus.pendingReview).length;

  Future<void> _loadTasksFromDb() async {
    final threeDaysAgo = DateTime.now()
            .subtract(const Duration(days: 3))
            .millisecondsSinceEpoch ~/
        1000;
    try {
      final loader = _loadTasksOverride;
      if (loader != null) {
        if (_deleteOldImportTasksOverride != null) {
          await _deleteOldImportTasks(threeDaysAgo);
        }
      } else {
        await _deleteOldImportTasks(threeDaysAgo);
      }
    } catch (_) {
      _logTaskPersistenceFailure(stage: 'retention_cleanup');
    }

    try {
      final loader = _loadTasksOverride;
      final List<Map<String, dynamic>> maps;
      maps = loader != null
          ? await loader()
          : await _taskRepository.getAllImportTasks();
      tasks.clear();
      for (var map in maps) {
        final rawDiagnostics = map['diagnostics'];
        if (rawDiagnostics != null &&
            jsonDecode(rawDiagnostics as String) is! Map<String, dynamic>) {
          throw const FormatException();
        }
        final task = ImportTask.fromMap(map);
        if (task.status != TaskStatus.processing) {
          tasks.add(task);
          continue;
        }

        final interrupted = ImportTask.fromMap(task.toMap());
        _markLoadedTaskInterrupted(interrupted);
        try {
          await _persistTaskStrict(interrupted);
          tasks.add(interrupted);
        } catch (_) {
          _logTaskPersistenceFailure(stage: 'restart_normalization');
          // Keep the durable processing projection visible. It is not
          // retry-eligible and never claims that interruption was persisted.
          tasks.add(task);
        }
      }
      notifyListeners();
    } catch (_) {
      _taskCenterAvailable = false;
      debugPrint('Error loading tasks from SQLite');
    }
  }

  Future<void> _deleteOldImportTasks(int olderThanUnix) {
    return BackupRestoreMutationGate.instance.runMutation(() async {
      final override = _deleteOldImportTasksOverride;
      if (override != null) {
        await override(olderThanUnix);
        return;
      }
      await _taskRepository.deleteOldImportTasks(olderThanUnix);
    });
  }

  void _markLoadedTaskInterrupted(ImportTask task) {
    task.status = TaskStatus.error;
    task.progressText = '任务因应用重启而中断，请重新选择文件后重试';
    task.errorMsg = '任务因应用重启而中断';
    task.completedAt = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    task.failedAt = null;
    task.parsedData = null;
    task.pendingChunks = null;
    task.failedChunks = null;
    task.warnings = <String>[];
    task.diagnostics = <String, dynamic>{
      ..._taskMetadata(task),
      keyAttemptNumber: task.attemptNumber,
      keyAttemptState: ImportAttemptState.interrupted.name,
    }..remove(keyAttemptToken);
  }

  Future<void> _saveTask(ImportTask task) {
    if (!_persistTasks || _cleanupInProgress.contains(task.id)) {
      return Future<void>.value();
    }
    final lease = BackupRestoreMutationGate.instance.acquireMutationLease();
    final snapshot = ImportTask.fromMap(task.toMap());
    return _enqueueTaskWrite(task.id, () async {
      try {
        if (_cleanupInProgress.contains(task.id)) return;
        await _persistTask(snapshot);
      } catch (_) {
        _logTaskPersistenceFailure();
      } finally {
        lease.release();
      }
    });
  }

  Future<void> _persistTask(ImportTask task) async {
    if (!_persistTasks) return;
    final override = _saveTaskOverride;
    if (override != null) {
      await override(task.toMap());
      return;
    }
    await _taskRepository.saveImportTask(task.toMap());
  }

  Future<void> _persistTaskStrict(ImportTask task) {
    if (!_persistTasks) return Future<void>.value();
    final lease = BackupRestoreMutationGate.instance.acquireMutationLease();
    final snapshot = ImportTask.fromMap(task.toMap());
    return _enqueueTaskWrite(task.id, () async {
      try {
        if (_cleanupInProgress.contains(task.id)) {
          throw StateError('Import task cleanup is in progress');
        }
        await _persistTask(snapshot);
      } finally {
        lease.release();
      }
    });
  }

  void _logTaskPersistenceFailure({String stage = 'task_persistence'}) {
    AppLogger.warning(
      'Import task persistence failed',
      module: 'ImportTask',
      data: <String, Object?>{
        'stage': stage,
        'status': 'failed',
        'errorType': 'ImportTaskPersistenceFailure',
      },
    );
  }

  Future<void> _enqueueTaskWrite(
    String taskId,
    Future<void> Function() action,
  ) {
    late final Future<void> operation;
    final previous = _taskWriteTails[taskId];
    operation = previous == null
        ? action()
        : previous.then<void>(
            (_) => action(),
            onError: (_, __) => action(),
          );
    _taskWriteTails[taskId] = operation;
    unawaited(
      operation.then<void>(
        (_) {
          if (identical(_taskWriteTails[taskId], operation)) {
            _taskWriteTails.remove(taskId);
          }
        },
        onError: (Object _, StackTrace __) {
          if (identical(_taskWriteTails[taskId], operation)) {
            _taskWriteTails.remove(taskId);
          }
        },
      ),
    );
    return operation;
  }

  Future<void> _ignoreWriteFailure(Future<void> future) async {
    try {
      await future;
    } catch (_) {
      // Cleanup must wait for the write to settle, but its safe outcome is
      // reported by the write caller rather than leaked into the cleanup.
    }
  }

  Future<void> _drainTaskWrites(String taskId) async {
    while (true) {
      final reviewTail = _reviewDraftWriteTail;
      final attemptTail = _attemptWriteTails[taskId];
      final taskTail = _taskWriteTails[taskId];
      final tails = <Future<void>>[
        reviewTail,
        if (attemptTail != null) attemptTail,
        if (taskTail != null) taskTail,
      ];
      await Future.wait<void>(tails.map(_ignoreWriteFailure));
      if (identical(reviewTail, _reviewDraftWriteTail) &&
          identical(attemptTail, _attemptWriteTails[taskId]) &&
          identical(taskTail, _taskWriteTails[taskId])) {
        return;
      }
    }
  }

  Future<void> _drainAllTaskWrites() async {
    while (true) {
      final reviewTail = _reviewDraftWriteTail;
      final attemptTails = Map<String, Future<void>>.from(_attemptWriteTails);
      final taskTails = Map<String, Future<void>>.from(_taskWriteTails);
      final tails = <Future<void>>[
        reviewTail,
        ...attemptTails.values,
        ...taskTails.values,
      ];
      await Future.wait<void>(tails.map(_ignoreWriteFailure));
      final attemptsStable = attemptTails.entries.every(
        (entry) => identical(_attemptWriteTails[entry.key], entry.value),
      );
      final tasksStable = taskTails.entries.every(
        (entry) => identical(_taskWriteTails[entry.key], entry.value),
      );
      if (identical(reviewTail, _reviewDraftWriteTail) &&
          attemptsStable &&
          tasksStable) {
        return;
      }
    }
  }

  bool _isTaskDurableBusy(ImportTask task) {
    if (_hasCommitLease(task.id)) {
      return true;
    }
    if (task.status == TaskStatus.processing ||
        task.status == TaskStatus.pendingReview) {
      return true;
    }
    return switch (task.attemptState) {
      ImportAttemptState.queued ||
      ImportAttemptState.running ||
      ImportAttemptState.cancelRequested =>
        true,
      ImportAttemptState.readyForReview => task.status == TaskStatus.error,
      ImportAttemptState.cancelled ||
      ImportAttemptState.failed ||
      ImportAttemptState.interrupted =>
        false,
    };
  }

  bool _isTaskCleanupBusy(ImportTask task) {
    return _cleanupInProgress.contains(task.id) || _isTaskDurableBusy(task);
  }

  bool _beginTaskCleanup(String taskId) {
    return _cleanupInProgress.add(taskId);
  }

  void _finishTaskCleanup(String taskId) {
    _cleanupInProgress.remove(taskId);
  }

  Future<ImportTaskCleanupStatus> _deleteDurableTask(String id) async {
    final override = _deleteTaskPersistenceOverride;
    if (override != null) return override(id);
    if (!_persistTasks) return ImportTaskCleanupStatus.deleted;
    final result = await _taskRepository.deleteImportTask(id);
    return switch (result) {
      ImportTaskDeletePersistenceStatus.deleted =>
        ImportTaskCleanupStatus.deleted,
      ImportTaskDeletePersistenceStatus.alreadyAbsent =>
        ImportTaskCleanupStatus.alreadyAbsent,
      ImportTaskDeletePersistenceStatus.busy => ImportTaskCleanupStatus.busy,
    };
  }

  Future<List<String>> _clearDurableTasks({
    required Set<String> excludedIds,
    required Set<String> candidateIds,
  }) async {
    final override = _clearCompletedPersistenceOverride;
    if (override != null) return override(excludedIds, candidateIds);
    if (!_persistTasks) return candidateIds.toList(growable: false);
    return _taskRepository.clearCompletedImportTasks(
      excludedIds: excludedIds,
      candidateIds: candidateIds,
    );
  }

  void _removeTaskProjection(String id) {
    final before = tasks.length;
    tasks.removeWhere((task) => task.id == id);
    if (tasks.length != before) notifyListeners();
  }

  Future<ImportTaskCleanupStatus> _cleanupOneTask(String id) async {
    BackupRestoreMutationLease? lease;
    if (_hasCleanupPersistence) {
      lease = BackupRestoreMutationGate.instance.acquireMutationLease();
    }

    final index = tasks.indexWhere((task) => task.id == id);
    final task = index < 0 ? null : tasks[index];
    if (task != null && _isTaskCleanupBusy(task)) {
      lease?.release();
      return ImportTaskCleanupStatus.busy;
    }
    if (!_beginTaskCleanup(id)) {
      lease?.release();
      return ImportTaskCleanupStatus.busy;
    }

    try {
      final currentIndex = tasks.indexWhere((candidate) => candidate.id == id);
      final currentTask = currentIndex < 0 ? null : tasks[currentIndex];
      if (currentTask != null && _isTaskDurableBusy(currentTask)) {
        return ImportTaskCleanupStatus.busy;
      }

      await _drainTaskWrites(id);

      final drainedIndex = tasks.indexWhere((candidate) => candidate.id == id);
      final drainedTask = drainedIndex < 0 ? null : tasks[drainedIndex];
      if (drainedTask != null && _isTaskDurableBusy(drainedTask)) {
        return ImportTaskCleanupStatus.busy;
      }
      if (_hasCommitLease(id)) {
        return ImportTaskCleanupStatus.busy;
      }

      final status = await _deleteDurableTask(id);
      if (status == ImportTaskCleanupStatus.deleted ||
          status == ImportTaskCleanupStatus.alreadyAbsent) {
        _removeTaskProjection(id);
      }
      return status;
    } on BackupException {
      rethrow;
    } catch (_) {
      _logTaskPersistenceFailure(stage: 'cleanup');
      return ImportTaskCleanupStatus.failed;
    } finally {
      lease?.release();
      _finishTaskCleanup(id);
    }
  }

  Future<ImportTaskCleanupStatus> _cleanupCompletedTasks() async {
    final candidateIds = <String>{};
    final cleanupIds = <String>{};
    final excludedIds = <String>{};
    for (final task in tasks) {
      if (!task.status.isFinalState) continue;
      if (_isTaskCleanupBusy(task)) {
        excludedIds.add(task.id);
        continue;
      }
      if (_beginTaskCleanup(task.id)) cleanupIds.add(task.id);
    }
    candidateIds.addAll(cleanupIds);

    if (!_hasCleanupPersistence && candidateIds.isEmpty) {
      return ImportTaskCleanupStatus.alreadyAbsent;
    }

    BackupRestoreMutationLease? lease;
    try {
      if (_hasCleanupPersistence) {
        lease = BackupRestoreMutationGate.instance.acquireMutationLease();
      }
      for (final id in cleanupIds) {
        await _drainTaskWrites(id);
      }

      for (final task in tasks) {
        if (task.status.isFinalState &&
            (_isTaskDurableBusy(task) && !cleanupIds.contains(task.id))) {
          excludedIds.add(task.id);
        }
      }
      final resolvedIds = await _clearDurableTasks(
        excludedIds: excludedIds,
        candidateIds: candidateIds,
      );
      for (final id in resolvedIds) {
        _removeTaskProjection(id);
      }
      return resolvedIds.isEmpty
          ? ImportTaskCleanupStatus.alreadyAbsent
          : ImportTaskCleanupStatus.deleted;
    } on BackupException {
      rethrow;
    } catch (_) {
      _logTaskPersistenceFailure(stage: 'clear_completed');
      return ImportTaskCleanupStatus.failed;
    } finally {
      lease?.release();
      for (final id in cleanupIds) {
        _finishTaskCleanup(id);
      }
    }
  }

  void addTask(ImportTask task) {
    if (_cleanupInProgress.contains(task.id)) return;
    addTasksInOrder(<ImportTask>[task]);
  }

  void addTasksInOrder(List<ImportTask> orderedTasks) {
    final acceptedTasks = orderedTasks
        .where((task) => !_cleanupInProgress.contains(task.id))
        .toList(growable: false);
    if (acceptedTasks.isEmpty) return;
    tasks.insertAll(0, acceptedTasks);
    for (final task in acceptedTasks) {
      _saveTask(task);
    }
    notifyListeners();
  }

  Future<ImportAttemptWriteStatus> addAttemptTask(ImportTask task) async {
    final results = await addAttemptTasksInOrder(<ImportTask>[task]);
    return results.single;
  }

  Future<List<ImportAttemptWriteStatus>> addAttemptTasksInOrder(
    List<ImportTask> orderedTasks,
  ) {
    if (orderedTasks.isEmpty) {
      return Future<List<ImportAttemptWriteStatus>>.value(
        <ImportAttemptWriteStatus>[],
      );
    }
    final acceptedTasks = orderedTasks
        .where((task) => !_cleanupInProgress.contains(task.id))
        .toList(growable: false);
    tasks.insertAll(0, acceptedTasks);
    notifyListeners();
    return Future.wait<ImportAttemptWriteStatus>(
      orderedTasks.map((task) {
        if (_cleanupInProgress.contains(task.id)) {
          return Future<ImportAttemptWriteStatus>.value(
            ImportAttemptWriteStatus.taskMissing,
          );
        }
        final attempt = task.attemptRef;
        if (attempt == null) {
          return Future<ImportAttemptWriteStatus>.value(
            ImportAttemptWriteStatus.invalidState,
          );
        }
        return _persistAttemptSnapshot(attempt, task);
      }),
    );
  }

  bool isCurrentAttempt(ImportAttemptRef attempt) {
    return _taskForAttempt(attempt) != null;
  }

  bool isAttemptRunnable(ImportAttemptRef attempt) {
    final task = _taskForAttempt(attempt);
    if (task == null || task.status != TaskStatus.processing) return false;
    return task.attemptState == ImportAttemptState.queued ||
        task.attemptState == ImportAttemptState.running;
  }

  Future<ImportAttemptWriteStatus> markAttemptRunning(
    ImportAttemptRef attempt,
  ) {
    return _enqueueAttemptTransition(
      attempt.taskId,
      expectedAttempt: attempt,
      transition: (task, next) {
        if (task.attemptState == ImportAttemptState.running) {
          return ImportAttemptWriteStatus.applied;
        }
        if (task.status != TaskStatus.processing ||
            task.attemptState != ImportAttemptState.queued) {
          return ImportAttemptWriteStatus.invalidState;
        }
        next.attemptStartedAt = _nowUtcSeconds();
        next.diagnostics = <String, dynamic>{
          ...?next.diagnostics,
          keyAttemptState: ImportAttemptState.running.name,
        };
        return null;
      },
    );
  }

  Future<ImportAttemptWriteStatus> updateAttemptProgress(
    ImportAttemptRef attempt,
    String text,
    double percent,
  ) {
    return _enqueueAttemptTransition(
      attempt.taskId,
      expectedAttempt: attempt,
      transition: (task, next) {
        if (!isAttemptRunnable(attempt)) {
          return ImportAttemptWriteStatus.invalidState;
        }
        next.progressText = text;
        next.percent = percent;
        return null;
      },
    );
  }

  Future<ImportAttemptWriteStatus> requestAttemptCancellation(
    ImportAttemptRef attempt, {
    TaskCenterTaskTarget? expectedTarget,
  }) {
    return _enqueueAttemptTransition(
      attempt.taskId,
      expectedAttempt: attempt,
      expectedTarget: expectedTarget,
      transition: (task, next) {
        switch (task.attemptState) {
          case ImportAttemptState.queued:
            _markAttemptCancelledInMemory(next);
            return null;
          case ImportAttemptState.running:
            next.diagnostics = <String, dynamic>{
              ...?next.diagnostics,
              keyAttemptState: ImportAttemptState.cancelRequested.name,
            };
            next.progressText = '正在等待当前 OCR 请求结束...';
            return null;
          case ImportAttemptState.cancelRequested:
          case ImportAttemptState.cancelled:
            return ImportAttemptWriteStatus.applied;
          case ImportAttemptState.readyForReview:
          case ImportAttemptState.failed:
          case ImportAttemptState.interrupted:
            return ImportAttemptWriteStatus.invalidState;
        }
      },
    );
  }

  Future<ImportAttemptWriteStatus> finalizeAttemptCancelled(
    ImportAttemptRef attempt,
  ) {
    return _enqueueAttemptTransition(
      attempt.taskId,
      expectedAttempt: attempt,
      transition: (task, next) {
        if (task.attemptState == ImportAttemptState.cancelled) {
          return ImportAttemptWriteStatus.applied;
        }
        if (task.attemptState != ImportAttemptState.queued &&
            task.attemptState != ImportAttemptState.running &&
            task.attemptState != ImportAttemptState.cancelRequested) {
          return ImportAttemptWriteStatus.invalidState;
        }
        _markAttemptCancelledInMemory(next);
        return null;
      },
    );
  }

  Future<ImportAttemptWriteStatus> requireAttemptReview(
    ImportAttemptRef attempt,
    String text,
    List<Map<String, dynamic>> data,
    String bank,
    String folder, {
    List<String> warnings = const <String>[],
    Map<String, dynamic> diagnostics = const <String, dynamic>{},
  }) {
    return _enqueueAttemptTransition(
      attempt.taskId,
      expectedAttempt: attempt,
      transition: (task, next) {
        if (!isAttemptRunnable(attempt)) {
          return ImportAttemptWriteStatus.invalidState;
        }
        final frozenBank = task.bankName;
        final preserveDocumentTarget =
            isDocumentImportEntryDiagnostics(task.diagnostics) &&
                frozenBank != null &&
                frozenBank.trim().isNotEmpty;
        if (preserveDocumentTarget &&
            bank.trim().isNotEmpty &&
            (bank != frozenBank ||
                (folder.trim().isNotEmpty && folder != task.folderName))) {
          return ImportAttemptWriteStatus.invalidState;
        }
        next.parsedAt = _nowUtcSeconds();
        next.status = TaskStatus.pendingReview;
        next.completedAt ??= DateTime.now().millisecondsSinceEpoch ~/ 1000;
        next.progressText = text;
        next.parsedData = _deduplicateQuestions(data);
        next.bankName = preserveDocumentTarget ? frozenBank : bank;
        next.folderName = preserveDocumentTarget ? task.folderName : folder;
        next.percent = 1.0;
        next.warnings = List<String>.from(warnings);
        next.diagnostics = _replaceDiagnosticsPreservingTaskMetadata(
          next,
          diagnostics,
        )..[keyAttemptState] = ImportAttemptState.readyForReview.name;
        return null;
      },
    );
  }

  Future<ImportAttemptWriteStatus> failAttempt(
    ImportAttemptRef attempt,
    String error, {
    List<String>? warnings,
    Map<String, dynamic>? diagnostics,
    bool clearSensitivePayload = false,
  }) {
    return _enqueueAttemptTransition(
      attempt.taskId,
      expectedAttempt: attempt,
      transition: (task, next) {
        if (!isAttemptRunnable(attempt)) {
          return ImportAttemptWriteStatus.invalidState;
        }
        if (clearSensitivePayload) {
          next.parsedData = null;
          next.pendingChunks = null;
          next.failedChunks = null;
          next.warnings = List<String>.from(warnings ?? const <String>[]);
        } else if (warnings != null) {
          next.warnings = List<String>.from(warnings);
        }
        if (clearSensitivePayload || diagnostics != null) {
          next.diagnostics = _replaceDiagnosticsPreservingTaskMetadata(
            next,
            diagnostics ?? const <String, dynamic>{},
          );
        }
        next.diagnostics = <String, dynamic>{
          ...?next.diagnostics,
          keyAttemptState: ImportAttemptState.failed.name,
        };
        next.failedAt = _nowUtcSeconds();
        next.status = TaskStatus.error;
        next.errorMsg = error;
        next.completedAt ??= DateTime.now().millisecondsSinceEpoch ~/ 1000;
        return null;
      },
    );
  }

  /// Persists a bounded, source-qualified owner for candidate bytes whose
  /// immediate deletion did not complete. The marker contains no path,
  /// provider locator, exception or content and can be swept by a later
  /// lifecycle phase without changing the typed sidecar authority.
  Future<ImportAttemptWriteStatus> persistCandidateAssetCleanupPending({
    required String taskId,
    required ContentAssetCandidateLease lease,
  }) {
    if (lease.localAssetIds.isEmpty) {
      return Future<ImportAttemptWriteStatus>.value(
        ImportAttemptWriteStatus.applied,
      );
    }
    return _enqueueAttemptTransition(
      taskId,
      transition: (_, next) {
        next.diagnostics = <String, dynamic>{
          ...?next.diagnostics,
          ...candidateAssetCleanupPendingDiagnostics(lease),
        };
        return null;
      },
    );
  }

  Future<ImportAttemptWriteStatus> restartAttempt(
    ImportAttemptRef nextAttempt, {
    required String parseMode,
    required ExplanationRetentionMode explanationRetentionMode,
    TaskCenterTaskTarget? expectedTarget,
  }) {
    return _enqueueAttemptTransition(
      nextAttempt.taskId,
      expectedTarget: expectedTarget,
      transition: (task, next) {
        if (nextAttempt.attemptNumber != task.attemptNumber + 1 ||
            nextAttempt.attemptToken.trim().isEmpty ||
            nextAttempt.traceId.trim().isEmpty) {
          return ImportAttemptWriteStatus.invalidState;
        }
        if (task.attemptState != ImportAttemptState.failed &&
            task.attemptState != ImportAttemptState.cancelled &&
            task.attemptState != ImportAttemptState.interrupted) {
          return ImportAttemptWriteStatus.invalidState;
        }

        final stableMetadata = _taskMetadata(task);
        // OBS-1 retry lineage: the new attempt inherits the same correlation
        // and points its parent trace at the previous attempt's trace.
        final previousTraceId = task.traceId;
        next.status = TaskStatus.processing;
        next.progressText = '已进入后台队列...';
        next.percent = 0.1;
        next.errorMsg = null;
        next.parsedData = null;
        if (!isDocumentImportEntryDiagnostics(task.diagnostics) ||
            task.bankName?.trim().isNotEmpty != true) {
          next.bankName = null;
          next.folderName = null;
        }
        next.sourceType = null;
        next.pendingChunks = null;
        next.failedChunks = null;
        next.warnings = null;
        next.completedAt = null;
        next.attemptStartedAt = null;
        next.parsedAt = null;
        next.failedAt = null;
        next.diagnostics = <String, dynamic>{
          if (stableMetadata.containsKey(questionSetCaptureMetadataKey))
            questionSetCaptureMetadataKey:
                stableMetadata[questionSetCaptureMetadataKey],
          if (stableMetadata[keyBatchId] != null)
            keyBatchId: stableMetadata[keyBatchId],
          if (stableMetadata[keySelectionIndex] != null)
            keySelectionIndex: stableMetadata[keySelectionIndex],
          if (stableMetadata[keyImportStorageRoute] != null)
            keyImportStorageRoute: stableMetadata[keyImportStorageRoute],
          if (stableMetadata[keyImportStorageReason] != null)
            keyImportStorageReason: stableMetadata[keyImportStorageReason],
          // Entry provenance is task metadata: a retry rebuilds diagnostics
          // from scratch, and dropping the marker here would demote a document
          // import to a compatibility task and bring its retention controls
          // back for the retried attempt. A stored null entry must survive so
          // the commit path still fails closed on it.
          if (stableMetadata.containsKey(documentImportEntryMarkerKey))
            documentImportEntryMarkerKey:
                stableMetadata[documentImportEntryMarkerKey],
          if (stableMetadata[importTargetKindMarkerKey] != null)
            importTargetKindMarkerKey:
                stableMetadata[importTargetKindMarkerKey],
          if (stableMetadata[keyCorrelationId] != null)
            keyCorrelationId: stableMetadata[keyCorrelationId],
          if (previousTraceId != null) keyParentTraceId: previousTraceId,
          keyTraceId: nextAttempt.traceId,
          keyParseMode: parseMode,
          keyParseExplanationRetentionMode: explanationRetentionMode.name,
          keyReviewExplanationRetentionMode: explanationRetentionMode.name,
          keyExplanationRetentionMode: explanationRetentionMode.name,
          keyAttemptNumber: nextAttempt.attemptNumber,
          keyAttemptToken: nextAttempt.attemptToken,
          keyAttemptState: ImportAttemptState.queued.name,
        };
        return null;
      },
    );
  }

  void _markAttemptCancelledInMemory(ImportTask task) {
    task.status = TaskStatus.error;
    task.progressText = '任务已取消';
    task.errorMsg = '任务已取消';
    task.completedAt ??= DateTime.now().millisecondsSinceEpoch ~/ 1000;
    task.parsedData = null;
    task.pendingChunks = null;
    task.failedChunks = null;
    task.warnings = <String>[];
    task.diagnostics = <String, dynamic>{
      ..._taskMetadata(task),
      keyAttemptState: ImportAttemptState.cancelled.name,
    };
  }

  ImportTask? _taskForAttempt(ImportAttemptRef attempt) {
    final index = tasks.indexWhere((task) => task.id == attempt.taskId);
    if (index < 0) return null;
    final task = tasks[index];
    if (task.attemptNumber != attempt.attemptNumber ||
        task.attemptToken != attempt.attemptToken ||
        task.traceId != attempt.traceId) {
      return null;
    }
    return task;
  }

  ImportTask? _taskById(String taskId) {
    final index = tasks.indexWhere((task) => task.id == taskId);
    return index < 0 ? null : tasks[index];
  }

  Future<ImportAttemptWriteStatus> _missingAttemptStatus(
    ImportAttemptRef attempt,
  ) {
    final taskExists = tasks.any((task) => task.id == attempt.taskId);
    return Future<ImportAttemptWriteStatus>.value(
      taskExists
          ? ImportAttemptWriteStatus.stale
          : ImportAttemptWriteStatus.taskMissing,
    );
  }

  Future<ImportAttemptWriteStatus> _enqueueAttemptTransition(
    String taskId, {
    ImportAttemptRef? expectedAttempt,
    TaskCenterTaskTarget? expectedTarget,
    required _AttemptTransition transition,
  }) {
    if (_cleanupInProgress.contains(taskId)) {
      return Future<ImportAttemptWriteStatus>.value(
        ImportAttemptWriteStatus.taskMissing,
      );
    }

    final completer = Completer<ImportAttemptWriteStatus>();
    final previous = _attemptWriteTails[taskId] ?? Future<void>.value();
    late final Future<void> operation;

    Future<void> execute() async {
      if (_cleanupInProgress.contains(taskId)) {
        completer.complete(ImportAttemptWriteStatus.taskMissing);
        return;
      }

      final current = expectedAttempt == null
          ? _taskById(taskId)
          : _taskForAttempt(expectedAttempt);
      if (current == null) {
        completer.complete(
          expectedAttempt == null
              ? ImportAttemptWriteStatus.taskMissing
              : await _missingAttemptStatus(expectedAttempt),
        );
        return;
      }

      if (expectedTarget != null && !matchesTaskCenterTarget(expectedTarget)) {
        completer.complete(ImportAttemptWriteStatus.stale);
        return;
      }
      if (_hasCommitLease(taskId)) {
        completer.complete(ImportAttemptWriteStatus.invalidState);
        return;
      }
      final previousSnapshot = current.toMap();
      final next = ImportTask.fromMap(previousSnapshot);
      ImportAttemptWriteStatus? shortCircuit;
      try {
        shortCircuit = transition(current, next);
      } catch (_) {
        _logTaskPersistenceFailure();
        completer.complete(ImportAttemptWriteStatus.persistenceFailed);
        return;
      }
      if (shortCircuit != null) {
        completer.complete(shortCircuit);
        return;
      }

      var skippedByCleanup = false;
      var persisted = true;
      BackupRestoreMutationLease? mutationLease;
      try {
        mutationLease =
            BackupRestoreMutationGate.instance.acquireMutationLease();
        await _enqueueTaskWrite(taskId, () async {
          if (_cleanupInProgress.contains(taskId)) {
            skippedByCleanup = true;
            return;
          }
          if (!_persistTasks) return;
          if (_saveTaskOverride != null) {
            await _persistTask(next);
          } else {
            persisted = await _taskRepository.saveImportTaskTransition(
                previousSnapshot, next.toMap());
          }
        });
        if (!persisted) {
          completer.complete(ImportAttemptWriteStatus.stale);
          return;
        }
        if (skippedByCleanup) {
          completer.complete(ImportAttemptWriteStatus.taskMissing);
          return;
        }

        final live = expectedAttempt == null
            ? _taskById(taskId)
            : _taskForAttempt(expectedAttempt);
        if (live == null) {
          completer.complete(
            expectedAttempt == null
                ? ImportAttemptWriteStatus.taskMissing
                : await _missingAttemptStatus(expectedAttempt),
          );
          return;
        }
        _publishTaskSnapshot(live, next);
        notifyListeners();
        completer.complete(ImportAttemptWriteStatus.applied);
      } catch (_) {
        _logTaskPersistenceFailure();
        completer.complete(ImportAttemptWriteStatus.persistenceFailed);
      } finally {
        mutationLease?.release();
      }
    }

    operation = previous.then<void>(
      (_) => execute(),
      onError: (_, __) => execute(),
    );
    _attemptWriteTails[taskId] = operation;
    unawaited(operation.whenComplete(() {
      if (identical(_attemptWriteTails[taskId], operation)) {
        _attemptWriteTails.remove(taskId);
      }
    }));
    return completer.future;
  }

  void _publishTaskSnapshot(ImportTask target, ImportTask source) {
    target.status = source.status;
    target.progressText = source.progressText;
    target.percent = source.percent;
    target.errorMsg = source.errorMsg;
    target.parsedData = source.parsedData;
    target.bankName = source.bankName;
    target.folderName = source.folderName;
    target.sourceType = source.sourceType;
    target.pendingChunks = source.pendingChunks;
    target.failedChunks = source.failedChunks;
    target.warnings = source.warnings;
    target.diagnostics = source.diagnostics;
    target.completedAt = source.completedAt;
    target.attemptStartedAt = source.attemptStartedAt;
    target.parsedAt = source.parsedAt;
    target.failedAt = source.failedAt;
  }

  Future<ImportAttemptWriteStatus> _persistAttemptSnapshot(
    ImportAttemptRef attempt,
    ImportTask task,
  ) {
    final snapshot = ImportTask.fromMap(task.toMap());
    final completer = Completer<ImportAttemptWriteStatus>();
    final previous = _attemptWriteTails[attempt.taskId] ?? Future<void>.value();
    late final Future<void> operation;
    operation = previous.then<void>((_) async {
      if (_cleanupInProgress.contains(attempt.taskId) ||
          _taskForAttempt(attempt) == null) {
        completer.complete(
          !_cleanupInProgress.contains(attempt.taskId) &&
                  tasks.any((task) => task.id == attempt.taskId)
              ? ImportAttemptWriteStatus.stale
              : ImportAttemptWriteStatus.taskMissing,
        );
        return;
      }
      var skippedByCleanup = false;
      try {
        await _enqueueTaskWrite(attempt.taskId, () async {
          if (_cleanupInProgress.contains(attempt.taskId)) {
            skippedByCleanup = true;
            return;
          }
          await _persistTask(snapshot);
        });
        completer.complete(
          skippedByCleanup
              ? ImportAttemptWriteStatus.taskMissing
              : ImportAttemptWriteStatus.applied,
        );
      } catch (_) {
        _logTaskPersistenceFailure();
        completer.complete(ImportAttemptWriteStatus.persistenceFailed);
      }
    });
    _attemptWriteTails[attempt.taskId] = operation;
    unawaited(operation.whenComplete(() {
      if (identical(_attemptWriteTails[attempt.taskId], operation)) {
        _attemptWriteTails.remove(attempt.taskId);
      }
    }));
    return completer.future;
  }

  Map<String, dynamic> _taskMetadata(ImportTask task) {
    final existing = task.diagnostics;
    final metadata = <String, dynamic>{};
    for (final key in <String>[
      // Presence is the authority for the reserved seed and entry keys: a
      // stored null is a present-but-invalid value that normalization and
      // retries must carry forward instead of silently dropping.
      questionSetCaptureMetadataKey,
      // Entry provenance decides whether Review fixes explanation retention or
      // keeps the controls that describe the task's own recorded policy, so it
      // is task metadata and must survive parse completion.
      documentImportEntryMarkerKey,
    ]) {
      if (existing?.containsKey(key) == true) {
        metadata[key] = existing![key];
      }
    }
    for (final key in <String>[
      keyTraceId,
      keyCorrelationId,
      keyParentTraceId,
      keyParseMode,
      keyBatchId,
      keySelectionIndex,
      keyParseExplanationRetentionMode,
      keyReviewExplanationRetentionMode,
      keyExplanationRetentionMode,
      importTargetKindMarkerKey,
      keyAttemptNumber,
      keyAttemptToken,
      keyAttemptState,
      keyImportStorageRoute,
      keyImportStorageReason,
      candidateAssetCleanupPendingKey,
      candidateAssetCleanupSourceIdKey,
      candidateAssetCleanupLocalIdsKey,
    ]) {
      final value = existing?[key];
      if (value != null) metadata[key] = value;
    }
    return metadata;
  }

  void updateProgress(String id, String text, double percent) {
    final attempt = ImportAttemptContext.current;
    if (attempt != null) {
      if (attempt.taskId == id) {
        unawaited(updateAttemptProgress(attempt, text, percent));
      }
      return;
    }
    if (_cleanupInProgress.contains(id)) return;
    final idx = tasks.indexWhere((t) => t.id == id);
    if (idx != -1) {
      tasks[idx].progressText = text;
      tasks[idx].percent = percent;
      _saveTask(tasks[idx]);
      notifyListeners();
    }
  }

  void requireReview(
    String id,
    String text,
    List<Map<String, dynamic>> data,
    String bank,
    String folder, {
    List<String> warnings = const [],
    Map<String, dynamic> diagnostics = const {},
  }) {
    final scoped = ImportAttemptContext.current;
    final accepted = scoped ?? _taskById(id)?.attemptRef;
    if (accepted != null) {
      if (accepted.taskId == id) {
        unawaited(requireAttemptReview(accepted, text, data, bank, folder,
            warnings: warnings, diagnostics: diagnostics));
      }
      return;
    }
    if (_cleanupInProgress.contains(id)) return;
    final idx = tasks.indexWhere((t) => t.id == id);
    if (idx != -1) {
      tasks[idx].status = TaskStatus.pendingReview;
      tasks[idx].completedAt ??= DateTime.now().millisecondsSinceEpoch ~/ 1000;
      tasks[idx].progressText = text;
      tasks[idx].parsedData = _deduplicateQuestions(data);
      tasks[idx].bankName = bank;
      tasks[idx].folderName = folder;
      tasks[idx].percent = 1.0;
      if (warnings.isNotEmpty) {
        tasks[idx].warnings = warnings;
      }
      if (diagnostics.isNotEmpty) {
        tasks[idx].diagnostics = _replaceDiagnosticsPreservingTaskMetadata(
          tasks[idx],
          diagnostics,
        );
      }
      _saveTask(tasks[idx]);
      notifyListeners();
    }
  }

  void attachDiagnostics(
    String id, {
    List<String> warnings = const [],
    Map<String, dynamic> diagnostics = const {},
  }) {
    final scoped = ImportAttemptContext.current;
    if (scoped != null && (scoped.taskId != id || !isAttemptRunnable(scoped))) {
      return;
    }
    if (_cleanupInProgress.contains(id)) return;
    final idx = tasks.indexWhere((t) => t.id == id);
    if (idx != -1) {
      tasks[idx].warnings = warnings;
      tasks[idx].diagnostics = _replaceDiagnosticsPreservingTaskMetadata(
        tasks[idx],
        diagnostics,
      );

      _saveTask(tasks[idx]);
      notifyListeners();
    }
  }

  Map<String, dynamic> _replaceDiagnosticsPreservingTaskMetadata(
    ImportTask task,
    Map<String, dynamic> diagnostics,
  ) {
    final existing = task.diagnostics;
    final next = Map<String, dynamic>.from(diagnostics);
    // Only creation owns these fields. An absent seed cannot be synthesized
    // by parser diagnostics, and a present null must remain invalid.
    for (final key in <String>[
      questionSetCaptureMetadataKey,
      documentImportEntryMarkerKey,
    ]) {
      next.remove(key);
      if (existing?.containsKey(key) == true) next[key] = existing![key];
    }
    for (final key in <String>[
      keyTraceId,
      keyCorrelationId,
      keyParentTraceId,
      keyParseMode,
      keyBatchId,
      keySelectionIndex,
      keyParseExplanationRetentionMode,
      keyReviewExplanationRetentionMode,
      keyExplanationRetentionMode,
      // Same reason as `_taskMetadata`: a diagnostics replacement mid-parse
      // must not silently demote a document import to a compatibility task.
      documentImportEntryMarkerKey,
      importTargetKindMarkerKey,
      keyAttemptNumber,
      keyAttemptToken,
      keyAttemptState,
      keyImportStorageRoute,
      keyImportStorageReason,
      candidateAssetCleanupPendingKey,
      candidateAssetCleanupSourceIdKey,
      candidateAssetCleanupLocalIdsKey,
    ]) {
      final value = existing?[key];
      if (value != null) {
        next[key] = value;
      }
    }
    return next;
  }

  int reviewDraftRevision(String id) {
    final idx = tasks.indexWhere((task) => task.id == id);
    if (idx < 0) return 0;
    return _readReviewDraftRevision(tasks[idx]);
  }

  bool hasActiveTypedCommitLease(String id) => _hasCommitLease(id);

  /// Materializes revision 1 after the parse result is already pendingReview.
  /// The shared review queue serializes this with manual saves and commit
  /// leases; the existing CAS writer remains the only revision write path.
  Future<InitialTypedDocumentReviewDraftStatus>
      materializeInitialTypedDocumentReviewDraft(
          ImportAttemptRef attempt) async {
    try {
      return await _enqueueReviewDraftWrite(() async {
        final task = _taskForAttempt(attempt);
        if (task == null) {
          return InitialTypedDocumentReviewDraftStatus.staleAttempt;
        }
        if (_cleanupInProgress.contains(attempt.taskId) ||
            !isDocumentImportEntryDiagnostics(task.diagnostics) ||
            task.status != TaskStatus.pendingReview ||
            task.attemptState != ImportAttemptState.readyForReview ||
            task.diagnostics?[keyImportStorageRoute] !=
                TypedImportCommitPersistence.typedV2RouteValue ||
            task.diagnostics?[keyImportStorageReason] !=
                TypedImportCommitPersistence.typedCandidateReadyReasonValue ||
            task.parsedData == null ||
            task.parsedData!.isEmpty ||
            _hasCommitLease(attempt.taskId)) {
          return InitialTypedDocumentReviewDraftStatus.ineligible;
        }
        final identity = _captureReviewDraftAttemptIdentity(task);
        if (identity?.attemptToken != attempt.attemptToken ||
            identity?.attemptNumber != attempt.attemptNumber ||
            identity?.traceId != attempt.traceId) {
          return InitialTypedDocumentReviewDraftStatus.staleAttempt;
        }
        final rawRevision = task.diagnostics?[keyReviewDraftRevision];
        if (rawRevision is int && rawRevision > 0) {
          return InitialTypedDocumentReviewDraftStatus.alreadyMaterialized;
        }
        if (rawRevision != null && rawRevision != 0) {
          return InitialTypedDocumentReviewDraftStatus.ineligible;
        }
        ReviewDraftCasStatus? casStatus;
        final saved = await _saveReviewDraftNow(
          attempt.taskId,
          questions: task.parsedData!,
          explanationRetentionMode: task.reviewExplanationRetentionMode,
          expectedRevision: 0,
          onCasStatus: (status) => casStatus = status,
        );
        return switch (saved.status) {
          ReviewDraftSaveStatus.saved =>
            InitialTypedDocumentReviewDraftStatus.materialized,
          ReviewDraftSaveStatus.stale
              when casStatus == ReviewDraftCasStatus.staleRevision &&
                  saved.revision > 0 =>
            InitialTypedDocumentReviewDraftStatus.alreadyMaterialized,
          ReviewDraftSaveStatus.stale
              when casStatus == ReviewDraftCasStatus.staleAttempt =>
            InitialTypedDocumentReviewDraftStatus.staleAttempt,
          ReviewDraftSaveStatus.stale =>
            InitialTypedDocumentReviewDraftStatus.ineligible,
          ReviewDraftSaveStatus.taskMissing =>
            InitialTypedDocumentReviewDraftStatus.staleAttempt,
          ReviewDraftSaveStatus.failed
              when casStatus == ReviewDraftCasStatus.invalidMetadata =>
            InitialTypedDocumentReviewDraftStatus.ineligible,
          ReviewDraftSaveStatus.failed =>
            InitialTypedDocumentReviewDraftStatus.failed,
          _ => InitialTypedDocumentReviewDraftStatus.ineligible,
        };
      });
    } catch (_) {
      _logTaskPersistenceFailure();
      return InitialTypedDocumentReviewDraftStatus.failed;
    }
  }

  /// Publishes a durable package task after its transaction. Older readers
  /// cannot overwrite a more recent edit or terminal projection.
  void publishSnapshotTask(ImportTask task) {
    if (task.diagnostics?[documentImportEntryMarkerKey] != snapshotEntry) {
      throw StateError('Invalid snapshot task');
    }
    final existing = _taskById(task.id);
    if (existing == null) {
      tasks.insert(0, task);
    } else {
      if (existing.status.isFinalState ||
          _readReviewDraftRevision(existing) > _readReviewDraftRevision(task)) {
        return;
      }
      _publishTaskSnapshot(existing, task);
    }
    notifyListeners();
  }

  Future<ReviewDraftSaveResult> saveSnapshotDraft(
          String id, List<Map<String, dynamic>> questions, int revision) =>
      _enqueueReviewDraftWrite(() async {
        if (_taskById(id)?.diagnostics?[documentImportEntryMarkerKey] !=
            snapshotEntry) {
          return const ReviewDraftSaveResult(ReviewDraftSaveStatus.taskMissing);
        }
        return _saveReviewDraftNow(id,
            questions: questions,
            explanationRetentionMode: ExplanationRetentionMode.allQuestionTypes,
            expectedRevision: revision);
      });

  Future<ReviewDraftSaveResult> saveReviewDraft(
    String id, {
    required List<Map<String, dynamic>> questions,
    required ExplanationRetentionMode explanationRetentionMode,
  }) {
    if (_taskById(id)?.diagnostics?[documentImportEntryMarkerKey] ==
        snapshotEntry) {
      return Future.value(
          const ReviewDraftSaveResult(ReviewDraftSaveStatus.failed));
    }
    if (_cleanupInProgress.contains(id)) {
      return Future<ReviewDraftSaveResult>.value(
        const ReviewDraftSaveResult(
          ReviewDraftSaveStatus.taskMissing,
          revision: 0,
        ),
      );
    }
    if (_hasCommitLease(id)) {
      return Future<ReviewDraftSaveResult>.value(
        ReviewDraftSaveResult(
          ReviewDraftSaveStatus.commitInProgress,
          revision: reviewDraftRevision(id),
        ),
      );
    }
    return _enqueueReviewDraftWrite(
      () => _saveReviewDraftNow(
        id,
        questions: questions,
        explanationRetentionMode: explanationRetentionMode,
      ),
    );
  }

  Future<ReviewDraftSaveResult> mergeReviewDraftAnswer(
    String id, {
    required String reviewItemId,
    required int expectedRevision,
    required String standardAnswer,
    required String status,
  }) {
    return mergeReviewDraftAnswerDistillation(
      id,
      reviewItemId: reviewItemId,
      expectedRevision: expectedRevision,
      standardAnswer: standardAnswer,
      status: status,
    );
  }

  /// Per-item CAS merge of an accepted AI review repair.
  ///
  /// Only the reviewed text fields, the derived review metadata projection and
  /// the bounded repair marker are writable. The typed review envelope, the
  /// review item identity and all provenance stay untouched. Any revision drift
  /// or missing item performs zero mutation and returns the fixed status.
  ///
  /// [reviewMetadata] must be the projection produced by
  /// `ImportReviewItem.toPersistedMetadata()`; it is written verbatim under the
  /// fixed review metadata key, and a null value leaves the existing entry
  /// untouched.
  Future<ReviewDraftSaveResult> mergeReviewDraftRepair(
    String id, {
    required String reviewItemId,
    required int expectedRevision,
    required String content,
    required List<String> options,
    required String standardAnswer,
    required String explanation,
    Map<String, dynamic>? reviewMetadata,
    ReviewRepairEdit? repairEdit,
  }) {
    if (_cleanupInProgress.contains(id)) {
      return Future<ReviewDraftSaveResult>.value(
        const ReviewDraftSaveResult(
          ReviewDraftSaveStatus.taskMissing,
          revision: 0,
        ),
      );
    }
    if (_hasCommitLease(id)) {
      return Future<ReviewDraftSaveResult>.value(
        ReviewDraftSaveResult(
          ReviewDraftSaveStatus.commitInProgress,
          revision: reviewDraftRevision(id),
        ),
      );
    }

    return _enqueueReviewDraftWrite(() async {
      if (_cleanupInProgress.contains(id)) {
        return const ReviewDraftSaveResult(
          ReviewDraftSaveStatus.taskMissing,
          revision: 0,
        );
      }
      final idx = tasks.indexWhere((task) => task.id == id);
      if (idx < 0) {
        return const ReviewDraftSaveResult(
          ReviewDraftSaveStatus.taskMissing,
          revision: 0,
        );
      }
      final task = tasks[idx];
      final revision = _readReviewDraftRevision(task);
      if (revision != expectedRevision) {
        return ReviewDraftSaveResult(
          ReviewDraftSaveStatus.stale,
          revision: revision,
        );
      }
      final questions = task.parsedData
          ?.map((question) => Map<String, dynamic>.from(question))
          .toList(growable: false);
      if (questions == null) {
        return ReviewDraftSaveResult(
          ReviewDraftSaveStatus.itemMissing,
          revision: revision,
        );
      }
      final questionIndex = questions.indexWhere(
        (question) => question[keyReviewItemId]?.toString() == reviewItemId,
      );
      if (questionIndex < 0) {
        return ReviewDraftSaveResult(
          ReviewDraftSaveStatus.itemMissing,
          revision: revision,
        );
      }
      final updatedQuestion = <String, dynamic>{
        ...questions[questionIndex],
        'content': content,
        'options': List<String>.from(options),
        'standard_answer': standardAnswer,
        'explanation': explanation,
      };
      if (reviewMetadata != null) {
        updatedQuestion[ImportReviewMetadata.key] = reviewMetadata;
      }
      if (repairEdit != null && repairEdit.isNotEmpty) {
        updatedQuestion[keyReviewRepairEdit] = repairEdit.toMap();
      } else {
        updatedQuestion.remove(keyReviewRepairEdit);
      }
      questions[questionIndex] = updatedQuestion;
      return _saveReviewDraftNow(
        id,
        questions: questions,
        explanationRetentionMode: task.reviewExplanationRetentionMode,
        expectedRevision: expectedRevision,
      );
    });
  }

  Future<ReviewDraftSaveResult> mergeReviewDraftAnswerDistillation(
    String id, {
    required String reviewItemId,
    required int expectedRevision,
    required String status,
    String? standardAnswer,
    String? reasonCode,
  }) {
    if (_cleanupInProgress.contains(id)) {
      return Future<ReviewDraftSaveResult>.value(
        const ReviewDraftSaveResult(
          ReviewDraftSaveStatus.taskMissing,
          revision: 0,
        ),
      );
    }
    if (_hasCommitLease(id)) {
      return Future<ReviewDraftSaveResult>.value(
        ReviewDraftSaveResult(
          ReviewDraftSaveStatus.commitInProgress,
          revision: reviewDraftRevision(id),
        ),
      );
    }
    if (!SubjectiveAnswerDistillationSnapshotPolicy.isAiStatus(status)) {
      throw ArgumentError.value(status, 'status', 'unsupported status');
    }
    final answer = standardAnswer?.trim();
    if (status == 'ai_applied' && (answer == null || answer.isEmpty)) {
      throw ArgumentError.value(
        standardAnswer,
        'standardAnswer',
        'must be non-empty when status is ai_applied',
      );
    }
    final safeReasonCode =
        SubjectiveAnswerDistillationSnapshotPolicy.sanitizeReason(
      status: status,
      value: reasonCode,
    );

    return _enqueueReviewDraftWrite(() async {
      if (_cleanupInProgress.contains(id)) {
        return const ReviewDraftSaveResult(
          ReviewDraftSaveStatus.taskMissing,
          revision: 0,
        );
      }
      final idx = tasks.indexWhere((task) => task.id == id);
      if (idx < 0) {
        return const ReviewDraftSaveResult(
          ReviewDraftSaveStatus.taskMissing,
          revision: 0,
        );
      }
      final task = tasks[idx];
      final revision = _readReviewDraftRevision(task);
      if (revision != expectedRevision) {
        return ReviewDraftSaveResult(
          ReviewDraftSaveStatus.stale,
          revision: revision,
        );
      }
      final questions = task.parsedData
          ?.map((question) => Map<String, dynamic>.from(question))
          .toList(growable: false);
      if (questions == null) {
        return ReviewDraftSaveResult(
          ReviewDraftSaveStatus.itemMissing,
          revision: revision,
        );
      }
      final questionIndex = questions.indexWhere(
        (question) => question[keyReviewItemId]?.toString() == reviewItemId,
      );
      if (questionIndex < 0) {
        return ReviewDraftSaveResult(
          ReviewDraftSaveStatus.itemMissing,
          revision: revision,
        );
      }
      final updatedQuestion = <String, dynamic>{
        ...questions[questionIndex],
        keyAnswerDistillationStatus: status,
      };
      if (status == 'ai_applied') {
        updatedQuestion['standard_answer'] = answer;
        updatedQuestion.remove(keyAnswerDistillationReason);
      } else if (safeReasonCode != null) {
        updatedQuestion[keyAnswerDistillationReason] = safeReasonCode;
      } else {
        updatedQuestion.remove(keyAnswerDistillationReason);
      }
      questions[questionIndex] = updatedQuestion;
      return _saveReviewDraftNow(
        id,
        questions: questions,
        explanationRetentionMode: task.reviewExplanationRetentionMode,
        expectedRevision: expectedRevision,
      );
    });
  }

  Future<ReviewDraftSaveResult> _saveReviewDraftNow(
    String id, {
    required List<Map<String, dynamic>> questions,
    required ExplanationRetentionMode explanationRetentionMode,
    int? expectedRevision,
    void Function(ReviewDraftCasStatus)? onCasStatus,
  }) async {
    if (_cleanupInProgress.contains(id)) {
      return const ReviewDraftSaveResult(
        ReviewDraftSaveStatus.taskMissing,
        revision: 0,
      );
    }
    if (_hasCommitLease(id)) {
      return ReviewDraftSaveResult(
        ReviewDraftSaveStatus.commitInProgress,
        revision: reviewDraftRevision(id),
      );
    }
    final idx = tasks.indexWhere((task) => task.id == id);
    if (idx < 0) {
      return const ReviewDraftSaveResult(
        ReviewDraftSaveStatus.taskMissing,
        revision: 0,
      );
    }

    final task = tasks[idx];
    final currentRevision = _readReviewDraftRevision(task);
    if (expectedRevision != null && currentRevision != expectedRevision) {
      return ReviewDraftSaveResult(
        ReviewDraftSaveStatus.stale,
        revision: currentRevision,
      );
    }
    final sanitizedQuestions = questions
        .map(_sanitizeAnswerDistillationSnapshot)
        .toList(growable: false);
    final expectedAttempt = _captureReviewDraftAttemptIdentity(task);
    if (expectedAttempt == null) {
      return const ReviewDraftSaveResult(ReviewDraftSaveStatus.failed);
    }
    late ReviewDraftCasResult casResult;
    try {
      await _enqueueTaskWrite(id, () async {
        if (_cleanupInProgress.contains(id)) {
          casResult = const ReviewDraftCasResult(
            ReviewDraftCasStatus.taskMissing,
            durableRevision: 0,
          );
          return;
        }
        casResult = await _persistReviewDraftCas(
          taskId: id,
          expectedAttempt: expectedAttempt,
          expectedRevision: currentRevision,
          questions: sanitizedQuestions,
          explanationRetentionMode: explanationRetentionMode.name,
        );
      });
    } catch (_) {
      _logTaskPersistenceFailure();
      return const ReviewDraftSaveResult(
        ReviewDraftSaveStatus.failed,
      );
    }

    onCasStatus?.call(casResult.status);
    final mapped = _mapReviewDraftCasResult(casResult);
    if (casResult.status != ReviewDraftCasStatus.saved) return mapped;
    final durableRevision = casResult.durableRevision!;
    task.parsedData = sanitizedQuestions;
    task.diagnostics = Map<String, dynamic>.from(
      ReviewDraftCasPersistence.diagnosticsAfterReviewSave(
        diagnostics: <String, Object?>{...?task.diagnostics},
        reviewExplanationRetentionMode: explanationRetentionMode.name,
        reviewDraftRevision: durableRevision,
      ),
    );
    notifyListeners();
    return mapped;
  }

  Future<ReviewDraftCasResult> _persistReviewDraftCas({
    required String taskId,
    required ReviewDraftAttemptIdentity expectedAttempt,
    required int expectedRevision,
    required List<Map<String, dynamic>> questions,
    required String explanationRetentionMode,
  }) async {
    if (!_persistTasks) {
      return ReviewDraftCasResult(
        ReviewDraftCasStatus.saved,
        durableRevision: expectedRevision + 1,
      );
    }
    final casOverride = _saveReviewDraftCasOverride;
    if (casOverride != null) {
      return casOverride(
        taskId: taskId,
        expectedAttempt: expectedAttempt,
        expectedRevision: expectedRevision,
        questions: questions,
        explanationRetentionMode: explanationRetentionMode,
      );
    }
    final saveOverride = _saveTaskOverride;
    if (saveOverride != null) {
      // Compatibility adapter for existing isolated TaskManager tests. The
      // production path below always uses repository-level persisted CAS.
      final task = tasks.singleWhere((candidate) => candidate.id == taskId);
      final next = ImportTask.fromMap(task.toMap());
      next.parsedData = questions;
      next.diagnostics = Map<String, dynamic>.from(
        ReviewDraftCasPersistence.diagnosticsAfterReviewSave(
          diagnostics: <String, Object?>{...?next.diagnostics},
          reviewExplanationRetentionMode: explanationRetentionMode,
          reviewDraftRevision: expectedRevision + 1,
        ),
      );
      await saveOverride(next.toMap());
      return ReviewDraftCasResult(
        ReviewDraftCasStatus.saved,
        durableRevision: expectedRevision + 1,
      );
    }
    return _taskRepository.saveReviewDraftCas(
      taskId: taskId,
      expectedAttempt: expectedAttempt,
      expectedRevision: expectedRevision,
      questions: questions,
      explanationRetentionMode: explanationRetentionMode,
    );
  }

  ReviewDraftSaveResult _mapReviewDraftCasResult(
    ReviewDraftCasResult result,
  ) {
    return switch (result.status) {
      ReviewDraftCasStatus.saved => ReviewDraftSaveResult(
          ReviewDraftSaveStatus.saved,
          revision: result.durableRevision,
        ),
      ReviewDraftCasStatus.staleRevision ||
      ReviewDraftCasStatus.staleAttempt ||
      ReviewDraftCasStatus.taskNotPendingReview =>
        ReviewDraftSaveResult(
          ReviewDraftSaveStatus.stale,
          revision: result.durableRevision,
        ),
      ReviewDraftCasStatus.taskMissing => ReviewDraftSaveResult(
          ReviewDraftSaveStatus.taskMissing,
          revision: result.durableRevision,
        ),
      ReviewDraftCasStatus.invalidMetadata => const ReviewDraftSaveResult(
          ReviewDraftSaveStatus.failed,
        ),
    };
  }

  ReviewDraftAttemptIdentity? _captureReviewDraftAttemptIdentity(
    ImportTask task,
  ) {
    final diagnostics = task.diagnostics;
    final token = diagnostics?[keyAttemptToken];
    final number = diagnostics?[keyAttemptNumber];
    final trace = diagnostics?[keyTraceId];
    if (token != null && (token is! String || token.isEmpty)) return null;
    if (number != null && (number is! int || number <= 0)) return null;
    if (trace != null && (trace is! String || trace.isEmpty)) return null;
    return ReviewDraftAttemptIdentity(
      attemptToken: token as String?,
      attemptNumber: number as int?,
      traceId: trace as String?,
    );
  }

  static Map<String, dynamic> _sanitizeAnswerDistillationSnapshot(
    Map<String, dynamic> question,
  ) {
    final sanitized = Map<String, dynamic>.from(question);
    final status = SubjectiveAnswerDistillationSnapshotPolicy.sanitizeStatus(
      sanitized[keyAnswerDistillationStatus],
    );
    if (status == null) {
      sanitized.remove(keyAnswerDistillationStatus);
      sanitized.remove(keyAnswerDistillationReason);
      return sanitized;
    }

    sanitized[keyAnswerDistillationStatus] = status;
    final reason = SubjectiveAnswerDistillationSnapshotPolicy.sanitizeReason(
      status: status,
      value: sanitized[keyAnswerDistillationReason],
    );
    if (reason == null) {
      sanitized.remove(keyAnswerDistillationReason);
    } else {
      sanitized[keyAnswerDistillationReason] = reason;
    }
    return sanitized;
  }

  Future<T> _enqueueReviewDraftWrite<T>(
    Future<T> Function() action,
  ) {
    final lease = BackupRestoreMutationGate.instance.acquireMutationLease();
    _pendingReviewWrites++;
    final completer = Completer<T>();
    final previous = _reviewDraftWriteTail.then<void>(
      (_) {},
      onError: (_, __) {},
    );
    late final Future<void> operation;
    operation = previous.then<void>((_) async {
      try {
        completer.complete(await action());
      } catch (error, stackTrace) {
        completer.completeError(error, stackTrace);
      } finally {
        _pendingReviewWrites--;
        lease.release();
      }
    });
    _reviewDraftWriteTail = operation;
    unawaited(operation.whenComplete(() {
      if (identical(_reviewDraftWriteTail, operation)) {
        _reviewDraftWriteTail = Future<void>.value();
      }
    }));
    return completer.future;
  }

  Future<LegacyCommitLeaseResult> beginLegacyCommitAttempt({
    required String taskId,
    required String? attemptToken,
    required int? attemptNumber,
    required String? traceId,
    required int expectedReviewDraftRevision,
    required String storageRoute,
    required String? storageReason,
  }) {
    final completer = Completer<LegacyCommitLeaseResult>();
    _reviewDraftWriteTail = _reviewDraftWriteTail.then((_) async {
      try {
        completer.complete(
          _beginLegacyCommitAttemptNow(
            taskId: taskId,
            attemptToken: attemptToken,
            attemptNumber: attemptNumber,
            traceId: traceId,
            expectedReviewDraftRevision: expectedReviewDraftRevision,
            storageRoute: storageRoute,
            storageReason: storageReason,
          ),
        );
      } catch (error, stackTrace) {
        completer.completeError(error, stackTrace);
      }
    });
    return completer.future;
  }

  LegacyCommitLeaseResult _beginLegacyCommitAttemptNow({
    required String taskId,
    required String? attemptToken,
    required int? attemptNumber,
    required String? traceId,
    required int expectedReviewDraftRevision,
    required String storageRoute,
    required String? storageReason,
  }) {
    if (_cleanupInProgress.contains(taskId)) {
      return const LegacyCommitLeaseResult(
        LegacyCommitLeaseStatus.taskNotPendingReview,
      );
    }
    if (_hasCommitLease(taskId)) {
      return const LegacyCommitLeaseResult(
        LegacyCommitLeaseStatus.commitInProgress,
      );
    }
    final index = tasks.indexWhere((task) => task.id == taskId);
    if (index < 0) {
      return const LegacyCommitLeaseResult(
        LegacyCommitLeaseStatus.taskMissing,
      );
    }
    final task = tasks[index];
    if (task.status != TaskStatus.pendingReview || task.parsedData == null) {
      return const LegacyCommitLeaseResult(
        LegacyCommitLeaseStatus.taskNotPendingReview,
      );
    }
    final captured = _captureReviewDraftAttemptIdentity(task);
    if (captured == null ||
        captured.attemptToken != attemptToken ||
        captured.attemptNumber != attemptNumber ||
        captured.traceId != traceId) {
      return const LegacyCommitLeaseResult(
        LegacyCommitLeaseStatus.staleAttempt,
      );
    }
    final route = task.diagnostics?[keyImportStorageRoute];
    final durableMemoryRoute =
        route ?? TypedImportCommitPersistence.legacyV1RouteValue;
    final reason = task.diagnostics?[keyImportStorageReason];
    if (storageRoute != TypedImportCommitPersistence.legacyV1RouteValue ||
        durableMemoryRoute != storageRoute ||
        (reason != null && reason is! String) ||
        reason != storageReason) {
      return const LegacyCommitLeaseResult(
        LegacyCommitLeaseStatus.taskNotPendingReview,
      );
    }
    final revision = _readReviewDraftRevision(task);
    if (expectedReviewDraftRevision < 0 ||
        revision != expectedReviewDraftRevision) {
      return const LegacyCommitLeaseResult(
        LegacyCommitLeaseStatus.staleReviewDraft,
      );
    }

    final lease = LegacyCommitAttemptLease(
      leaseId: _newImportCommitLeaseId('legacy'),
      taskId: taskId,
      attemptToken: attemptToken,
      attemptNumber: attemptNumber,
      traceId: traceId,
      reviewDraftRevision: expectedReviewDraftRevision,
      storageRoute: storageRoute,
      storageReason: storageReason,
    );
    _legacyCommitLeases[taskId] = lease;
    return LegacyCommitLeaseResult.acquired(lease);
  }

  void releaseLegacyCommitLease(LegacyCommitAttemptLease lease) {
    final active = _legacyCommitLeases[lease.taskId];
    if (active != null && active.leaseId == lease.leaseId) {
      _legacyCommitLeases.remove(lease.taskId);
    }
  }

  TypedDurableCompletionStatus applyDurableLegacyCommitCompletion({
    required LegacyCommitAttemptLease lease,
    required String completionText,
    required int completedAt,
  }) {
    final active = _legacyCommitLeases[lease.taskId];
    if (active == null || active.leaseId != lease.leaseId) {
      return TypedDurableCompletionStatus.staleLease;
    }
    final index = tasks.indexWhere((task) => task.id == lease.taskId);
    if (index < 0) {
      _legacyCommitLeases.remove(lease.taskId);
      _logTypedCommitTaskRemovedWarning();
      return TypedDurableCompletionStatus.taskRemovedDurable;
    }
    final task = tasks[index];
    final identity = _captureReviewDraftAttemptIdentity(task);
    if (identity == null ||
        identity.attemptToken != lease.attemptToken ||
        identity.attemptNumber != lease.attemptNumber ||
        identity.traceId != lease.traceId) {
      _legacyCommitLeases.remove(lease.taskId);
      return TypedDurableCompletionStatus.staleLease;
    }
    if (task.status == TaskStatus.completed) {
      _legacyCommitLeases.remove(lease.taskId);
      return TypedDurableCompletionStatus.alreadyCompleted;
    }
    task.status = TaskStatus.completed;
    task.progressText = completionText;
    task.completedAt = completedAt;
    task.parsedData = null;
    notifyListeners();
    _reviewDraftWriteTail = _reviewDraftWriteTail.then((_) {
      _legacyCommitLeases.remove(lease.taskId);
    });
    return TypedDurableCompletionStatus.applied;
  }

  /// Begins a typed commit attempt for one task.
  ///
  /// The lease registration is serialized with the review-draft queue: every
  /// review draft write enqueued before this call completes first, and every
  /// write enqueued afterwards observes the active lease and is rejected with
  /// [ReviewDraftSaveStatus.commitInProgress]. The in-memory current-attempt
  /// gate mirrors the persisted repository gate (P2-A).
  Future<TypedCommitLeaseResult> beginTypedCommitAttempt({
    required String taskId,
    required String attemptToken,
    required int attemptNumber,
    required int expectedReviewDraftRevision,
  }) {
    final completer = Completer<TypedCommitLeaseResult>();
    _reviewDraftWriteTail = _reviewDraftWriteTail.then((_) async {
      try {
        completer.complete(
          _beginTypedCommitAttemptNow(
            taskId: taskId,
            attemptToken: attemptToken,
            attemptNumber: attemptNumber,
            expectedReviewDraftRevision: expectedReviewDraftRevision,
          ),
        );
      } catch (error, stackTrace) {
        completer.completeError(error, stackTrace);
      }
    });
    return completer.future;
  }

  TypedCommitLeaseResult _beginTypedCommitAttemptNow({
    required String taskId,
    required String attemptToken,
    required int attemptNumber,
    required int expectedReviewDraftRevision,
  }) {
    if (_cleanupInProgress.contains(taskId)) {
      return const TypedCommitLeaseResult(
        TypedCommitLeaseStatus.taskNotPendingReview,
      );
    }
    if (_hasCommitLease(taskId)) {
      return const TypedCommitLeaseResult(
        TypedCommitLeaseStatus.commitInProgress,
      );
    }
    final index = tasks.indexWhere((task) => task.id == taskId);
    if (index < 0) {
      return const TypedCommitLeaseResult(
        TypedCommitLeaseStatus.taskMissing,
      );
    }
    final task = tasks[index];
    if (task.status != TaskStatus.pendingReview) {
      return const TypedCommitLeaseResult(
        TypedCommitLeaseStatus.taskNotPendingReview,
      );
    }
    if (task.attemptToken != attemptToken ||
        task.attemptNumber != attemptNumber) {
      return const TypedCommitLeaseResult(
        TypedCommitLeaseStatus.staleAttempt,
      );
    }
    if (task.attemptState != ImportAttemptState.readyForReview) {
      return const TypedCommitLeaseResult(
        TypedCommitLeaseStatus.taskNotPendingReview,
      );
    }
    final route = task.diagnostics?[keyImportStorageRoute];
    final reason = task.diagnostics?[keyImportStorageReason];
    if (route != TypedImportCommitPersistence.typedV2RouteValue ||
        reason !=
            (task.diagnostics?[documentImportEntryMarkerKey] == snapshotEntry
                ? snapshotReason
                : TypedImportCommitPersistence
                    .typedCandidateReadyReasonValue)) {
      return const TypedCommitLeaseResult(
        TypedCommitLeaseStatus.taskNotPendingReview,
      );
    }
    if (task.parsedData == null || task.parsedData!.isEmpty) {
      return const TypedCommitLeaseResult(
        TypedCommitLeaseStatus.taskNotPendingReview,
      );
    }
    final currentRevision = _readReviewDraftRevision(task);
    if (expectedReviewDraftRevision <= 0 ||
        currentRevision != expectedReviewDraftRevision) {
      return const TypedCommitLeaseResult(
        TypedCommitLeaseStatus.staleReviewDraft,
      );
    }

    final lease = TypedCommitAttemptLease(
      leaseId: _newImportCommitLeaseId('typed'),
      taskId: taskId,
      attemptToken: attemptToken,
      attemptNumber: attemptNumber,
      reviewDraftRevision: expectedReviewDraftRevision,
      storageRoute: TypedImportCommitPersistence.typedV2RouteValue,
      storageReason: reason as String,
    );
    _typedCommitLeases[taskId] = lease;
    return TypedCommitLeaseResult.acquired(lease);
  }

  /// Releases an active typed commit lease after a failed attempt. The task
  /// stays `pendingReview` and new review draft writes are allowed again.
  void releaseTypedCommitLease(TypedCommitAttemptLease lease) {
    final active = _typedCommitLeases[lease.taskId];
    if (active != null && active.leaseId == lease.leaseId) {
      _typedCommitLeases.remove(lease.taskId);
    }
  }

  /// Synchronizes the already-durable typed completion into memory only.
  ///
  /// Never persists: the SQLite transaction already wrote `import_tasks` to
  /// completed. No `_saveTask`, `ImportTaskRepository` or database write is
  /// ever triggered from this path. When the in-memory task was removed, a
  /// fixed safe warning is recorded and the durable database state remains
  /// authoritative. The lease is cleared only after every review draft write
  /// queued before the completion has drained, so no old pendingReview
  /// snapshot can be written after the task completed.
  TypedDurableCompletionStatus applyDurableTypedCommitCompletion({
    required TypedCommitAttemptLease lease,
    required String completionText,
    required int completedAt,
  }) {
    final index = tasks.indexWhere((task) => task.id == lease.taskId);
    if (index < 0) {
      _typedCommitLeases.remove(lease.taskId);
      _logTypedCommitTaskRemovedWarning();
      return TypedDurableCompletionStatus.taskRemovedDurable;
    }
    final task = tasks[index];
    if (task.attemptToken != lease.attemptToken ||
        task.attemptNumber != lease.attemptNumber) {
      _typedCommitLeases.remove(lease.taskId);
      return TypedDurableCompletionStatus.staleLease;
    }
    if (task.status == TaskStatus.completed) {
      _typedCommitLeases.remove(lease.taskId);
      return TypedDurableCompletionStatus.alreadyCompleted;
    }
    task.status = TaskStatus.completed;
    task.progressText = completionText;
    task.completedAt = completedAt;
    task.parsedData = null;
    notifyListeners();
    _scheduleTypedCommitLeaseCleanup(lease.taskId);
    return TypedDurableCompletionStatus.applied;
  }

  void _scheduleTypedCommitLeaseCleanup(String taskId) {
    _reviewDraftWriteTail = _reviewDraftWriteTail.then((_) {
      _typedCommitLeases.remove(taskId);
    });
  }

  void _logTypedCommitTaskRemovedWarning() {
    AppLogger.warning(
      'Typed import committed durably but the in-memory task was removed',
      module: 'ImportTask',
      data: const <String, Object?>{
        'stage': 'typed_commit_memory_sync',
        'status': 'durable_completed_task_removed',
      },
    );
  }

  bool _hasCommitLease(String taskId) {
    return _typedCommitLeases.containsKey(taskId) ||
        _legacyCommitLeases.containsKey(taskId);
  }

  static String _newImportCommitLeaseId(String route) {
    final timestamp = DateTime.now().toUtc().microsecondsSinceEpoch;
    final entropy = _leaseRandom.nextInt(0x7fffffff).toRadixString(16);
    return '$route-commit-$timestamp-$entropy';
  }

  int _readReviewDraftRevision(ImportTask task) {
    final raw = task.diagnostics?[keyReviewDraftRevision];
    return switch (raw) {
      final int value => value,
      final num value => value.toInt(),
      final String value => int.tryParse(value) ?? 0,
      _ => 0,
    };
  }

  List<Map<String, dynamic>> _deduplicateQuestions(
      List<Map<String, dynamic>> questions) {
    final seen = <QuestionIdentity>{};
    final result = <Map<String, dynamic>>[];

    for (final question in questions) {
      final identity = QuestionIdentity.fromMap(question);
      if (!identity.hasQuestionNumber && !identity.hasContent) {
        result.add(question);
        continue;
      }

      if (seen.add(identity)) {
        result.add(question);
      }
    }

    return result;
  }

  void appendPendingChunks(String id, String sourceType, List<String> chunks) {
    final scoped = ImportAttemptContext.current;
    if (scoped != null && (scoped.taskId != id || !isAttemptRunnable(scoped))) {
      return;
    }
    if (_cleanupInProgress.contains(id)) return;
    final idx = tasks.indexWhere((t) => t.id == id);
    if (idx != -1) {
      tasks[idx].sourceType = sourceType;
      tasks[idx].pendingChunks ??= [];
      tasks[idx].pendingChunks!.addAll(chunks);
      _saveTask(tasks[idx]);
      notifyListeners(); // UI 能实时看到 pendingChunks 变化
    }
  }

  void markChunkSuccess(
      String id, String chunk, List<Map<String, dynamic>> results) {
    final scoped = ImportAttemptContext.current;
    if (scoped != null && (scoped.taskId != id || !isAttemptRunnable(scoped))) {
      return;
    }
    if (_cleanupInProgress.contains(id)) return;
    final idx = tasks.indexWhere((t) => t.id == id);
    if (idx != -1) {
      tasks[idx].pendingChunks?.remove(chunk);
      tasks[idx].parsedData ??= [];
      tasks[idx].parsedData!.addAll(results);
      _saveTask(tasks[idx]);
      notifyListeners(); // UI 能实时看到批次完成、pending 数量减少
    }
  }

  void markChunkFailed(String id, String chunk) {
    final scoped = ImportAttemptContext.current;
    if (scoped != null && (scoped.taskId != id || !isAttemptRunnable(scoped))) {
      return;
    }
    if (_cleanupInProgress.contains(id)) return;
    final idx = tasks.indexWhere((t) => t.id == id);
    if (idx != -1) {
      tasks[idx].pendingChunks?.remove(chunk);
      tasks[idx].failedChunks ??= [];
      tasks[idx].failedChunks!.add(chunk);
      _saveTask(tasks[idx]);
      notifyListeners(); // UI 能实时看到失败批次
    }
  }

  void completeTask(String id, String text) {
    final scoped = ImportAttemptContext.current;
    if (scoped != null && (scoped.taskId != id || !isAttemptRunnable(scoped))) {
      return;
    }
    if (_cleanupInProgress.contains(id)) return;
    final idx = tasks.indexWhere((t) => t.id == id);
    if (idx != -1) {
      tasks[idx].status = TaskStatus.completed;
      tasks[idx].progressText = text;
      tasks[idx].completedAt ??= DateTime.now().millisecondsSinceEpoch ~/ 1000;
      tasks[idx].parsedData = null;
      _saveTask(tasks[idx]);
      notifyListeners();
    }
  }

  void failTask(
    String id,
    String error, {
    List<String>? warnings,
    Map<String, dynamic>? diagnostics,
    bool clearSensitivePayload = false,
  }) {
    final scoped = ImportAttemptContext.current;
    final accepted = scoped ?? _taskById(id)?.attemptRef;
    if (accepted != null) {
      if (accepted.taskId == id) {
        unawaited(failAttempt(accepted, error,
            warnings: warnings,
            diagnostics: diagnostics,
            clearSensitivePayload: clearSensitivePayload));
      }
      return;
    }
    if (_cleanupInProgress.contains(id)) return;
    final idx = tasks.indexWhere((t) => t.id == id);
    if (idx != -1) {
      final task = tasks[idx];
      if (clearSensitivePayload) {
        task.parsedData = null;
        task.pendingChunks = null;
        task.failedChunks = null;
        task.warnings = List<String>.from(warnings ?? const <String>[]);
      } else if (warnings != null) {
        task.warnings = List<String>.from(warnings);
      }
      if (clearSensitivePayload || diagnostics != null) {
        task.diagnostics = _replaceDiagnosticsPreservingTaskMetadata(
          task,
          diagnostics ?? const <String, dynamic>{},
        );
      }
      task.status = TaskStatus.error;
      task.errorMsg = error;
      task.completedAt ??= DateTime.now().millisecondsSinceEpoch ~/ 1000;
      _saveTask(task);
      notifyListeners();
    }
  }

  TaskCenterTaskTarget? taskCenterTarget(String id) {
    final task = _taskById(id);
    return task == null
        ? null
        : captureTaskCenterTaskTarget(task.id, task.diagnostics);
  }

  bool matchesTaskCenterTarget(TaskCenterTaskTarget target) {
    final captured = taskCenterTarget(target.taskId);
    return captured != null && sameTaskCenterTaskTarget(captured, target);
  }

  bool isTaskCenterBusy(String id) =>
      _cleanupInProgress.contains(id) ||
      _hasCommitLease(id) ||
      _pendingReviewWrites > 0 ||
      _taskWriteTails.containsKey(id) ||
      _attemptWriteTails.containsKey(id);

  Future<HomeTrainingFailure?> validateTaskCenterTarget(
      TaskCenterTaskTarget target) async {
    await ready;
    if (!taskCenterAvailable) return HomeTrainingFailure.unavailable;
    if (!matchesTaskCenterTarget(target)) return HomeTrainingFailure.stale;
    if (isTaskCenterBusy(target.taskId)) return HomeTrainingFailure.conflict;
    if (_persistTasks && _saveTaskOverride == null) {
      final task = _taskById(target.taskId)!;
      final failure = await _taskRepository.validateTaskCenterTarget(target,
          expectedStatus: task.status.index,
          expectedAttemptState: task.diagnostics?[keyAttemptState]);
      if (failure != null) return failure;
    }
    if (!matchesTaskCenterTarget(target)) return HomeTrainingFailure.stale;
    return isTaskCenterBusy(target.taskId)
        ? HomeTrainingFailure.conflict
        : null;
  }

  Future<HomeTrainingFailure?> deleteTaskCenterTarget(
      TaskCenterTaskTarget target,
      {required bool completedOnly}) async {
    if (!matchesTaskCenterTarget(target)) return HomeTrainingFailure.stale;
    final task = _taskById(target.taskId)!;
    if (isTaskCenterBusy(task.id) ||
        _isTaskDurableBusy(task) ||
        (completedOnly && task.status != TaskStatus.completed)) {
      return HomeTrainingFailure.conflict;
    }
    if (!_beginTaskCleanup(task.id)) return HomeTrainingFailure.conflict;
    BackupRestoreMutationLease? mutationLease;
    try {
      mutationLease = BackupRestoreMutationGate.instance.acquireMutationLease();
      // The reservation blocks all later task/review/attempt writers and leases.
      await _drainTaskWrites(task.id);
      if (!matchesTaskCenterTarget(target)) return HomeTrainingFailure.stale;
      final current = _taskById(task.id)!;
      if (_isTaskDurableBusy(current) ||
          (completedOnly && current.status != TaskStatus.completed)) {
        return HomeTrainingFailure.conflict;
      }
      final HomeTrainingFailure? failure;
      if (_persistTasks && _saveTaskOverride == null) {
        failure = await _taskRepository.deleteTaskCenterTarget(target,
            completedOnly: completedOnly);
      } else if (_deleteTaskPersistenceOverride != null) {
        final status = await _deleteTaskPersistenceOverride(task.id);
        failure = switch (status) {
          ImportTaskCleanupStatus.deleted => null,
          ImportTaskCleanupStatus.alreadyAbsent => HomeTrainingFailure.stale,
          ImportTaskCleanupStatus.busy => HomeTrainingFailure.conflict,
          ImportTaskCleanupStatus.failed => HomeTrainingFailure.unavailable,
        };
      } else if (_persistTasks) {
        return HomeTrainingFailure.unavailable;
      } else {
        failure = null;
      }
      if (failure != null) return failure;
      _removeTaskProjection(task.id);
      return null;
    } catch (_) {
      return HomeTrainingFailure.unavailable;
    } finally {
      mutationLease?.release();
      _finishTaskCleanup(task.id);
    }
  }

  Future<ImportTaskCleanupStatus> deleteTask(String id) {
    return _cleanupOneTask(id);
  }

  Future<ImportTaskCleanupStatus> clearCompletedTasks() {
    return _cleanupCompletedTasks();
  }
}
