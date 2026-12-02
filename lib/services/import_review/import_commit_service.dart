import '../../application/backup/backup_restore_gate.dart';
import '../../application/content/content_asset_authority.dart';
import '../../application/import_review/typed_review_snapshot.dart';
import '../../application/import/snapshot_import.dart';
import '../../core/observability/app_logger.dart';
import '../../data/models/question_draft.dart';
import '../../data/models/typed_import_commit_guard.dart';
import '../../data/repositories/question_repository.dart';
import '../import_pipeline/import_parse_result.dart';
import '../import_pipeline/candidate_asset_cleanup.dart';
import '../import_pipeline/candidate_asset_lease.dart';
import '../import_pipeline/candidate_asset_retention.dart';
import '../import_pipeline/final_question_latex_audit.dart';
import '../import_pipeline/import_question_field_policy.dart';
import '../import_pipeline/ocr_typed_candidate.dart';
import '../task_manager.dart';
import 'import_review_analyzer.dart';
import 'import_review_blocking_policy.dart';
import 'import_review_item.dart';
import 'typed_review_result_builder.dart';

/// Fixed classification of attempt-aware typed commit failures raised by
/// [ImportCommitService.commitTyped].
///
/// `TypedReviewCommitFailure` in `typed_review_result_builder.dart` keeps its
/// frozen R7C values; the R7C.1 attempt/ownership/persistence failures are
/// frozen here because that file is outside the R7C.1 write scope. The
/// exception carries only the enum: no cause, SQL, diagnostics JSON, question
/// content, path, token, task id, source id or database message.
enum TypedReviewCommitAttemptFailure {
  taskMissing,
  taskNotPendingReview,
  staleAttempt,
  staleReviewDraft,
  commitInProgress,
  proposedTargetExists,
  persistenceFailed,
}

enum LegacyReviewCommitAttemptFailure {
  taskMissing,
  taskNotPendingReview,
  staleAttempt,
  staleReviewDraft,
  commitInProgress,
  proposedTargetExists,
  persistenceFailed,
}

final class LegacyReviewCommitAttemptException implements Exception {
  const LegacyReviewCommitAttemptException(this.failure);

  final LegacyReviewCommitAttemptFailure failure;

  @override
  String toString() => 'LegacyReviewCommitAttemptException(${failure.name})';
}

final class TypedReviewCommitAttemptException implements Exception {
  const TypedReviewCommitAttemptException(this.failure);

  final TypedReviewCommitAttemptFailure failure;

  @override
  String toString() {
    final detail = switch (failure) {
      TypedReviewCommitAttemptFailure.taskMissing =>
        'The import task does not exist.',
      TypedReviewCommitAttemptFailure.taskNotPendingReview =>
        'The import task is not pending review.',
      TypedReviewCommitAttemptFailure.staleAttempt =>
        'The import task attempt does not match.',
      TypedReviewCommitAttemptFailure.staleReviewDraft =>
        'The import task review draft is stale.',
      TypedReviewCommitAttemptFailure.commitInProgress =>
        'A typed import commit is already in progress for this task.',
      TypedReviewCommitAttemptFailure.proposedTargetExists =>
        'The proposed import bank already exists.',
      TypedReviewCommitAttemptFailure.persistenceFailed =>
        'Typed commit persistence failed.',
    };
    return 'TypedReviewCommitAttemptException(${failure.name}): $detail';
  }
}

class ImportCommitBlockedException implements Exception {
  const ImportCommitBlockedException([this.reason]);

  final String? reason;

  @override
  String toString() => reason == null
      ? 'Import commit blocked by quality gate.'
      : 'Import commit blocked by quality gate: $reason';
}

class ImportCommitResult {
  const ImportCommitResult({required this.questionCount});

  final int questionCount;
}

class ImportCommitService {
  ImportCommitService({
    QuestionRepository? questionRepository,
    TaskManager? taskManager,
    TypedReviewResultBuilder? typedResultBuilder,
    ContentAssetStore? contentAssetStore,
  })  : _questionRepository = questionRepository ?? QuestionRepository.instance,
        _taskManager = taskManager ?? TaskManager.instance,
        _typedResultBuilder = typedResultBuilder ?? TypedReviewResultBuilder(),
        _contentAssetStore = contentAssetStore;

  final QuestionRepository _questionRepository;
  final TaskManager _taskManager;
  final TypedReviewResultBuilder _typedResultBuilder;
  final ContentAssetStore? _contentAssetStore;

  /// Package Review saves every edit before confirmation. Consume that exact
  /// typed result without running document/OCR field or retention policies.
  Future<void> commitSnapshotReview(SnapshotReview current) =>
      BackupRestoreMutationGate.instance.runMutation(() async {
        final drafts = current.acceptedDrafts();
        final acquired = await _taskManager.beginTypedCommitAttempt(
            taskId: current.taskId,
            attemptToken: current.attemptToken,
            attemptNumber: 1,
            expectedReviewDraftRevision: current.revision);
        final lease = acquired.lease;
        if (lease == null) {
          throw SnapshotImportException(
              acquired.status == TypedCommitLeaseStatus.commitInProgress
                  ? 'commit_in_progress'
                  : 'stale_review');
        }
        final message =
            drafts.isEmpty ? '已拒绝全部，导入 0 题' : '已导入 ${drafts.length} 题';
        try {
          if (lease.storageReason != snapshotReason ||
              lease.storageRoute != 'typedV2') {
            throw const SnapshotImportException('invalid_draft');
          }
          final result =
              await _questionRepository.commitQuestionDraftsV2ForImport(
                  bankName: current.bankName,
                  folderName: null,
                  questions: drafts,
                  guard: TypedImportCommitGuard(
                      taskId: current.taskId,
                      attemptToken: lease.attemptToken,
                      attemptNumber: lease.attemptNumber,
                      reviewDraftRevision: lease.reviewDraftRevision,
                      storageRoute: lease.storageRoute,
                      storageReason: lease.storageReason),
                  completionText: message);
          _taskManager.applyDurableTypedCommitCompletion(
              lease: lease,
              completionText: message,
              completedAt: result.completedAt);
        } finally {
          _taskManager.releaseTypedCommitLease(lease);
        }
      });

  /// Legacy V1 compatibility writer. Behavior is frozen by the R7B baseline:
  /// finalize -> analyzer -> blocking policy -> `saveQuestionDraftsToBank` ->
  /// complete task.
  Future<ImportCommitResult> commitLegacy({
    required String bankName,
    required String folderName,
    required List<QuestionDraft> questions,
    String? taskId,
    required Map<String, dynamic> diagnostics,
    ExplanationRetentionMode explanationRetentionMode =
        ExplanationRetentionMode.subjectiveOnly,
    List<QuestionExplanationOverride>? explanationOverrides,
  }) async {
    final boundTaskId = taskId?.trim();
    if (boundTaskId != null && boundTaskId.isNotEmpty) {
      final matches =
          _taskManager.tasks.where((task) => task.id == boundTaskId);
      if (matches.isEmpty) {
        throw const LegacyReviewCommitAttemptException(
          LegacyReviewCommitAttemptFailure.taskMissing,
        );
      }
      final task = matches.single;
      final taskDiagnostics = task.diagnostics;
      final token = taskDiagnostics?[TaskManager.keyAttemptToken];
      final number = taskDiagnostics?[TaskManager.keyAttemptNumber];
      final trace = taskDiagnostics?[TaskManager.keyTraceId];
      final reason = taskDiagnostics?[TaskManager.keyImportStorageReason];
      if ((token != null && (token is! String || token.isEmpty)) ||
          (number != null && (number is! int || number <= 0)) ||
          (trace != null && (trace is! String || trace.isEmpty)) ||
          (reason != null && reason is! String)) {
        throw const LegacyReviewCommitAttemptException(
          LegacyReviewCommitAttemptFailure.taskNotPendingReview,
        );
      }
      final rawRoute = taskDiagnostics?[TaskManager.keyImportStorageRoute];
      final ImportStorageRoute route;
      try {
        route = decodeImportStorageRoute(rawRoute);
      } on TypedReviewSnapshotException {
        throw const LegacyReviewCommitAttemptException(
          LegacyReviewCommitAttemptFailure.taskNotPendingReview,
        );
      }
      return commitLegacyForTask(
        bankName: bankName,
        folderName: folderName,
        questions: questions,
        taskId: boundTaskId,
        attemptToken: token as String?,
        attemptNumber: number as int?,
        traceId: trace as String?,
        expectedReviewDraftRevision:
            _taskManager.reviewDraftRevision(boundTaskId),
        storageRoute: route,
        storageReason: reason as String?,
        diagnostics: diagnostics,
        explanationRetentionMode: explanationRetentionMode,
        explanationOverrides: explanationOverrides,
      );
    }
    return BackupRestoreMutationGate.instance.runMutation(
      () => _commitLegacyUnchecked(
        bankName: bankName,
        folderName: folderName,
        questions: questions,
        diagnostics: diagnostics,
        explanationRetentionMode: explanationRetentionMode,
        explanationOverrides: explanationOverrides,
      ),
    );
  }

  Future<ImportCommitResult> _commitLegacyUnchecked({
    required String bankName,
    required String folderName,
    required List<QuestionDraft> questions,
    required Map<String, dynamic> diagnostics,
    ExplanationRetentionMode explanationRetentionMode =
        ExplanationRetentionMode.subjectiveOnly,
    List<QuestionExplanationOverride>? explanationOverrides,
  }) async {
    final finalizedMaps = finalizeAndAuditImportQuestions(
      questions.map((question) => question.toMap()),
      mode: explanationRetentionMode,
      overrides: explanationOverrides,
      preserveRawExplanation: false,
    );
    final finalizedItems = finalizedMaps
        .asMap()
        .entries
        .map((entry) => ImportReviewItem.fromMap(entry.value, entry.key))
        .toList(growable: false);
    final finalizedQuestions =
        finalizedItems.map((item) => item.draft).toList(growable: false);
    final review = ImportReviewAnalyzer.analyzeItems(finalizedItems);
    if (ImportReviewBlockingPolicy.isBlocked(review)) {
      throw const ImportCommitBlockedException(
        ImportReviewBlockingPolicy.reasonCode,
      );
    }

    await _questionRepository.saveQuestionDraftsToBank(
      bankName: bankName,
      folderName: folderName,
      questions: finalizedQuestions,
    );

    return ImportCommitResult(questionCount: finalizedQuestions.length);
  }

  Future<ImportCommitResult> commitLegacyForTask({
    required String bankName,
    required String folderName,
    required List<QuestionDraft> questions,
    required String taskId,
    required String? attemptToken,
    required int? attemptNumber,
    required String? traceId,
    required int expectedReviewDraftRevision,
    required ImportStorageRoute storageRoute,
    required String? storageReason,
    required Map<String, dynamic> diagnostics,
    ExplanationRetentionMode explanationRetentionMode =
        ExplanationRetentionMode.subjectiveOnly,
    List<QuestionExplanationOverride>? explanationOverrides,
  }) {
    return BackupRestoreMutationGate.instance.runMutation(
      () => _commitLegacyForTaskUnchecked(
        bankName: bankName,
        folderName: folderName,
        questions: questions,
        taskId: taskId,
        attemptToken: attemptToken,
        attemptNumber: attemptNumber,
        traceId: traceId,
        expectedReviewDraftRevision: expectedReviewDraftRevision,
        storageRoute: storageRoute,
        storageReason: storageReason,
        explanationRetentionMode: explanationRetentionMode,
        explanationOverrides: explanationOverrides,
      ),
    );
  }

  Future<ImportCommitResult> _commitLegacyForTaskUnchecked({
    required String bankName,
    required String folderName,
    required List<QuestionDraft> questions,
    required String taskId,
    required String? attemptToken,
    required int? attemptNumber,
    required String? traceId,
    required int expectedReviewDraftRevision,
    required ImportStorageRoute storageRoute,
    required String? storageReason,
    required ExplanationRetentionMode explanationRetentionMode,
    List<QuestionExplanationOverride>? explanationOverrides,
  }) async {
    final ValidatedImportStorageMetadata validated;
    try {
      validated = validateImportStorageMetadata(
        route: storageRoute,
        reason: storageReason,
      );
    } on TypedReviewSnapshotException {
      throw const LegacyReviewCommitAttemptException(
        LegacyReviewCommitAttemptFailure.taskNotPendingReview,
      );
    }
    if (validated.route != ImportStorageRoute.legacyV1 ||
        taskId.trim().isEmpty ||
        expectedReviewDraftRevision < 0) {
      throw const LegacyReviewCommitAttemptException(
        LegacyReviewCommitAttemptFailure.taskNotPendingReview,
      );
    }

    final leaseResult = await _taskManager.beginLegacyCommitAttempt(
      taskId: taskId,
      attemptToken: attemptToken,
      attemptNumber: attemptNumber,
      traceId: traceId,
      expectedReviewDraftRevision: expectedReviewDraftRevision,
      storageRoute: importStorageRouteSerialization(validated.route),
      storageReason: validated.reason,
    );
    if (leaseResult.status != LegacyCommitLeaseStatus.acquired) {
      throw LegacyReviewCommitAttemptException(
        _legacyLeaseStatusToFailure(leaseResult.status),
      );
    }
    final lease = leaseResult.lease!;
    var durableApplied = false;
    try {
      final finalizedMaps = finalizeAndAuditImportQuestions(
        questions.map((question) => question.toMap()),
        mode: explanationRetentionMode,
        overrides: explanationOverrides,
        preserveRawExplanation: false,
      );
      final finalizedItems = finalizedMaps
          .asMap()
          .entries
          .map((entry) => ImportReviewItem.fromMap(entry.value, entry.key))
          .toList(growable: false);
      final review = ImportReviewAnalyzer.analyzeItems(finalizedItems);
      if (ImportReviewBlockingPolicy.isBlocked(review)) {
        throw const ImportCommitBlockedException(
          ImportReviewBlockingPolicy.reasonCode,
        );
      }
      final finalizedQuestions =
          finalizedItems.map((item) => item.draft).toList(growable: false);
      final completionText = '已成功导入题库: $bankName';
      final persistenceResult =
          await _questionRepository.commitQuestionDraftsLegacyForImport(
        bankName: bankName,
        folderName: folderName,
        questions: finalizedQuestions,
        guard: LegacyImportCommitGuard(
          taskId: lease.taskId,
          attemptToken: lease.attemptToken,
          attemptNumber: lease.attemptNumber,
          traceId: lease.traceId,
          reviewDraftRevision: lease.reviewDraftRevision,
          storageRoute: lease.storageRoute,
          storageReason: lease.storageReason,
        ),
        completionText: completionText,
      );
      _taskManager.applyDurableLegacyCommitCompletion(
        lease: lease,
        completionText: completionText,
        completedAt: persistenceResult.completedAt,
      );
      durableApplied = true;
      return ImportCommitResult(questionCount: persistenceResult.questionCount);
    } on ImportCommitBlockedException {
      rethrow;
    } on LegacyImportCommitPersistenceException catch (error) {
      throw LegacyReviewCommitAttemptException(
        _legacyPersistenceFailureToAttemptFailure(error.failure),
      );
    } on LegacyReviewCommitAttemptException {
      rethrow;
    } catch (_) {
      throw const LegacyReviewCommitAttemptException(
        LegacyReviewCommitAttemptFailure.persistenceFailed,
      );
    } finally {
      if (!durableApplied) {
        _taskManager.releaseLegacyCommitLease(lease);
      }
    }
  }

  /// Compatibility alias that only delegates to [commitLegacy].
  Future<ImportCommitResult> commit({
    required String bankName,
    required String folderName,
    required List<QuestionDraft> questions,
    String? taskId,
    required Map<String, dynamic> diagnostics,
    ExplanationRetentionMode explanationRetentionMode =
        ExplanationRetentionMode.subjectiveOnly,
    List<QuestionExplanationOverride>? explanationOverrides,
  }) async {
    return commitLegacy(
      bankName: bankName,
      folderName: folderName,
      questions: questions,
      taskId: taskId,
      diagnostics: diagnostics,
      explanationRetentionMode: explanationRetentionMode,
      explanationOverrides: explanationOverrides,
    );
  }

  /// Typed V2 writer activated for eligible new OCR tasks only.
  ///
  /// Validates the storage metadata strictly, finalizes the current legacy
  /// drafts through the existing quality gate, builds the typed ReviewResult
  /// through [TypedReviewResultBuilder], and calls only
  /// `saveQuestionDraftsV2ToBank`. Repository failure never completes the
  /// task, never falls back to the legacy writer, and maps to the fixed safe
  /// [TypedReviewCommitException].
  Future<ImportCommitResult> commitTyped({
    required String bankName,
    required String folderName,
    required List<TypedReviewCommitInput> items,
    required String taskId,
    required String attemptToken,
    required int attemptNumber,
    required int expectedReviewDraftRevision,
    required ImportStorageRoute storageRoute,
    required String storageReason,
    required ExplanationRetentionMode explanationRetentionMode,
    List<QuestionExplanationOverride>? explanationOverrides,
  }) {
    return BackupRestoreMutationGate.instance.runMutation(
      () => _commitTypedUnchecked(
        bankName: bankName,
        folderName: folderName,
        items: items,
        taskId: taskId,
        attemptToken: attemptToken,
        attemptNumber: attemptNumber,
        expectedReviewDraftRevision: expectedReviewDraftRevision,
        storageRoute: storageRoute,
        storageReason: storageReason,
        explanationRetentionMode: explanationRetentionMode,
        explanationOverrides: explanationOverrides,
      ),
    );
  }

  Future<ImportCommitResult> _commitTypedUnchecked({
    required String bankName,
    required String folderName,
    required List<TypedReviewCommitInput> items,
    required String taskId,
    required String attemptToken,
    required int attemptNumber,
    required int expectedReviewDraftRevision,
    required ImportStorageRoute storageRoute,
    required String storageReason,
    required ExplanationRetentionMode explanationRetentionMode,
    List<QuestionExplanationOverride>? explanationOverrides,
  }) async {
    final ValidatedImportStorageMetadata validated;
    try {
      validated = validateImportStorageMetadata(
        route: storageRoute,
        reason: storageReason,
      );
    } on TypedReviewSnapshotException {
      throw const TypedReviewCommitException(
        TypedReviewCommitFailure.invalidRoute,
      );
    }
    if (validated.route != ImportStorageRoute.typedV2 ||
        validated.reason != ocrTypedCandidateReadyReason) {
      throw const TypedReviewCommitException(
        TypedReviewCommitFailure.invalidRoute,
      );
    }
    if (items.isEmpty) {
      throw const TypedReviewCommitException(
        TypedReviewCommitFailure.emptyCommit,
      );
    }
    if (taskId.trim().isEmpty ||
        attemptToken.trim().isEmpty ||
        attemptNumber <= 0) {
      throw const TypedReviewCommitException(
        TypedReviewCommitFailure.invalidOrigin,
      );
    }
    if (expectedReviewDraftRevision <= 0) {
      throw const TypedReviewCommitAttemptException(
        TypedReviewCommitAttemptFailure.staleReviewDraft,
      );
    }

    final leaseResult = await _taskManager.beginTypedCommitAttempt(
      taskId: taskId,
      attemptToken: attemptToken,
      attemptNumber: attemptNumber,
      expectedReviewDraftRevision: expectedReviewDraftRevision,
    );
    if (leaseResult.status != TypedCommitLeaseStatus.acquired) {
      throw TypedReviewCommitAttemptException(
        _leaseStatusToFailure(leaseResult.status),
      );
    }
    final lease = leaseResult.lease!;

    var durableApplied = false;
    try {
      if (lease.storageReason != validated.reason) {
        throw const TypedReviewCommitException(
            TypedReviewCommitFailure.invalidRoute);
      }
      final finalizedMaps = finalizeAndAuditImportQuestions(
        items.map((input) => input.currentDraft.toMap()),
        mode: explanationRetentionMode,
        overrides: explanationOverrides,
        preserveRawExplanation: false,
      );
      final finalizedItems = finalizedMaps
          .asMap()
          .entries
          .map((entry) => ImportReviewItem.fromMap(entry.value, entry.key))
          .toList(growable: false);
      final review = ImportReviewAnalyzer.analyzeItems(finalizedItems);
      if (ImportReviewBlockingPolicy.isBlocked(review)) {
        throw const TypedReviewCommitException(
          TypedReviewCommitFailure.qualityBlocked,
        );
      }

      final buildInputs = <TypedReviewCommitInput>[
        for (var index = 0; index < items.length; index++)
          TypedReviewCommitInput(
            reviewItemId: items[index].reviewItemId,
            envelope: items[index].envelope,
            currentDraft: finalizedItems[index].draft,
            repairEdit: items[index].repairEdit,
            // Carry the caller's resolved review decisions through unchanged.
            // Rebuilding this input without them would silently replace the
            // explanation retention and edit provenance the Review preview
            // used, which is exactly how a structure shown in Review gets
            // flattened at commit time.
            explanationRetained: items[index].explanationRetained,
            explanationEditProvenance: items[index].explanationEditProvenance,
          ),
      ];
      final built = _typedResultBuilder.build(
        inputs: buildInputs,
        taskId: taskId,
        attemptToken: attemptToken,
        attemptNumber: attemptNumber,
      );
      if (built.acceptedDrafts.isEmpty) {
        throw const TypedReviewCommitException(
          TypedReviewCommitFailure.emptyCommit,
        );
      }

      final candidateLease = _candidateAssetLeaseForTask(taskId);
      final retentionPlan = candidateLease == null
          ? null
          : partitionCandidateAssets(
              lease: candidateLease,
              drafts: built.acceptedDrafts,
            );
      final unusedCandidateAssets = retentionPlan?.unused;
      final contentAssetStore = _contentAssetStore;
      if (unusedCandidateAssets != null && contentAssetStore == null) {
        throw const TypedReviewCommitAttemptException(
          TypedReviewCommitAttemptFailure.persistenceFailed,
        );
      }

      final persistenceResult =
          await _questionRepository.commitQuestionDraftsV2ForImport(
        bankName: bankName,
        folderName: folderName,
        questions: built.acceptedDrafts,
        guard: TypedImportCommitGuard(
          taskId: lease.taskId,
          attemptToken: lease.attemptToken,
          attemptNumber: lease.attemptNumber,
          reviewDraftRevision: lease.reviewDraftRevision,
          storageRoute: lease.storageRoute,
          storageReason: lease.storageReason,
        ),
        completionText: '已成功导入题库: $bankName',
      );
      final cleanupOutcome = unusedCandidateAssets == null
          ? null
          : await deleteCandidateAssetsWithRetry(
              store: contentAssetStore ??
                  (throw const TypedReviewCommitAttemptException(
                    TypedReviewCommitAttemptFailure.persistenceFailed,
                  )),
              lease: unusedCandidateAssets,
            );
      final completionStatus = _taskManager.applyDurableTypedCommitCompletion(
        lease: lease,
        completionText: '已成功导入题库: $bankName',
        completedAt: persistenceResult.completedAt,
      );
      durableApplied = true;
      final cleanupLease = unusedCandidateAssets;
      if (cleanupOutcome != null &&
          cleanupLease != null &&
          cleanupOutcome.failedCount > 0) {
        _logCommitCleanupIncomplete(cleanupOutcome);
        if (completionStatus == TypedDurableCompletionStatus.applied ||
            completionStatus == TypedDurableCompletionStatus.alreadyCompleted) {
          await _persistCommitCleanupPending(
            taskId: taskId,
            lease: cleanupLease,
          );
        }
      }
      return ImportCommitResult(questionCount: persistenceResult.questionCount);
    } on TypedReviewCommitException {
      rethrow;
    } on TypedReviewCommitAttemptException {
      rethrow;
    } on TypedImportCommitPersistenceException catch (error) {
      throw TypedReviewCommitAttemptException(
        _persistenceFailureToAttemptFailure(error.failure),
      );
    } catch (_) {
      throw const TypedReviewCommitAttemptException(
        TypedReviewCommitAttemptFailure.persistenceFailed,
      );
    } finally {
      if (!durableApplied) {
        _taskManager.releaseTypedCommitLease(lease);
      }
    }
  }

  ContentAssetCandidateLease? _candidateAssetLeaseForTask(String taskId) {
    for (final task in _taskManager.tasks) {
      if (task.id == taskId) {
        return decodeCandidateAssetLeaseFromDiagnostics(task.diagnostics);
      }
    }
    return null;
  }

  void _logCommitCleanupIncomplete(ContentAssetRollbackResult outcome) {
    AppLogger.warning(
      'Candidate asset commit cleanup did not complete',
      module: 'ImportCommit',
      data: <String, Object?>{
        'stage': 'candidate_asset_commit_cleanup',
        'code': 'candidate_asset_commit_cleanup_incomplete',
        'status': 'incomplete',
        'deletedCount': outcome.deletedCount,
        'missingCount': outcome.missingCount,
        'failedCount': outcome.failedCount,
      },
    );
  }

  Future<void> _persistCommitCleanupPending({
    required String taskId,
    required ContentAssetCandidateLease lease,
  }) async {
    try {
      final status = await _taskManager.persistCandidateAssetCleanupPending(
        taskId: taskId,
        lease: lease,
      );
      if (status != ImportAttemptWriteStatus.applied) {
        AppLogger.warning(
          'Candidate asset cleanup ownership was not persisted',
          module: 'ImportCommit',
          data: const <String, Object?>{
            'stage': 'candidate_asset_commit_cleanup',
            'code': 'candidate_asset_cleanup_ownership_incomplete',
            'status': 'incomplete',
          },
        );
      }
    } catch (_) {
      AppLogger.warning(
        'Candidate asset cleanup ownership was not persisted',
        module: 'ImportCommit',
        data: const <String, Object?>{
          'stage': 'candidate_asset_commit_cleanup',
          'code': 'candidate_asset_cleanup_ownership_incomplete',
          'status': 'incomplete',
        },
      );
    }
  }

  LegacyReviewCommitAttemptFailure _legacyLeaseStatusToFailure(
    LegacyCommitLeaseStatus status,
  ) {
    return switch (status) {
      LegacyCommitLeaseStatus.taskMissing =>
        LegacyReviewCommitAttemptFailure.taskMissing,
      LegacyCommitLeaseStatus.taskNotPendingReview =>
        LegacyReviewCommitAttemptFailure.taskNotPendingReview,
      LegacyCommitLeaseStatus.staleAttempt =>
        LegacyReviewCommitAttemptFailure.staleAttempt,
      LegacyCommitLeaseStatus.staleReviewDraft =>
        LegacyReviewCommitAttemptFailure.staleReviewDraft,
      LegacyCommitLeaseStatus.commitInProgress =>
        LegacyReviewCommitAttemptFailure.commitInProgress,
      LegacyCommitLeaseStatus.acquired => throw StateError(
          'An acquired legacy lease must never be mapped as a failure.',
        ),
    };
  }

  LegacyReviewCommitAttemptFailure _legacyPersistenceFailureToAttemptFailure(
    LegacyImportCommitPersistenceFailure failure,
  ) {
    return switch (failure) {
      LegacyImportCommitPersistenceFailure.taskMissing =>
        LegacyReviewCommitAttemptFailure.taskMissing,
      LegacyImportCommitPersistenceFailure.taskNotPendingReview ||
      LegacyImportCommitPersistenceFailure.invalidTaskMetadata ||
      LegacyImportCommitPersistenceFailure.alreadyCompleted =>
        LegacyReviewCommitAttemptFailure.taskNotPendingReview,
      LegacyImportCommitPersistenceFailure.staleAttempt =>
        LegacyReviewCommitAttemptFailure.staleAttempt,
      LegacyImportCommitPersistenceFailure.staleReviewDraft =>
        LegacyReviewCommitAttemptFailure.staleReviewDraft,
      LegacyImportCommitPersistenceFailure.proposedTargetExists =>
        LegacyReviewCommitAttemptFailure.proposedTargetExists,
      LegacyImportCommitPersistenceFailure.transactionFailed =>
        LegacyReviewCommitAttemptFailure.persistenceFailed,
    };
  }

  TypedReviewCommitAttemptFailure _leaseStatusToFailure(
    TypedCommitLeaseStatus status,
  ) {
    return switch (status) {
      TypedCommitLeaseStatus.taskMissing =>
        TypedReviewCommitAttemptFailure.taskMissing,
      TypedCommitLeaseStatus.taskNotPendingReview =>
        TypedReviewCommitAttemptFailure.taskNotPendingReview,
      TypedCommitLeaseStatus.staleAttempt =>
        TypedReviewCommitAttemptFailure.staleAttempt,
      TypedCommitLeaseStatus.staleReviewDraft =>
        TypedReviewCommitAttemptFailure.staleReviewDraft,
      TypedCommitLeaseStatus.commitInProgress =>
        TypedReviewCommitAttemptFailure.commitInProgress,
      TypedCommitLeaseStatus.acquired => throw StateError(
          'An acquired lease must never be mapped as a failure.',
        ),
    };
  }

  TypedReviewCommitAttemptFailure _persistenceFailureToAttemptFailure(
    TypedImportCommitPersistenceFailure failure,
  ) {
    return switch (failure) {
      TypedImportCommitPersistenceFailure.taskMissing =>
        TypedReviewCommitAttemptFailure.taskMissing,
      TypedImportCommitPersistenceFailure.taskNotPendingReview ||
      TypedImportCommitPersistenceFailure.invalidTaskMetadata ||
      TypedImportCommitPersistenceFailure.alreadyCompleted =>
        TypedReviewCommitAttemptFailure.taskNotPendingReview,
      TypedImportCommitPersistenceFailure.staleAttempt =>
        TypedReviewCommitAttemptFailure.staleAttempt,
      TypedImportCommitPersistenceFailure.staleReviewDraft =>
        TypedReviewCommitAttemptFailure.staleReviewDraft,
      TypedImportCommitPersistenceFailure.proposedTargetExists =>
        TypedReviewCommitAttemptFailure.proposedTargetExists,
      TypedImportCommitPersistenceFailure.transactionFailed =>
        TypedReviewCommitAttemptFailure.persistenceFailed,
    };
  }
}
