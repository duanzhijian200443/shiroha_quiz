import '../../application/practice/photo_answer_history.dart';
import 'package:flutter/widgets.dart';

import '../../application/answers/ai_answer_commit_command.dart';
import '../../application/answers/ai_answer_entry_guard.dart';
import '../../application/ai_config/ai_config_service.dart';
import '../../application/import/import_advanced_preferences.dart';
import '../../application/import/import_target_catalog_service.dart';
import '../../application/answers/ai_answer_generation.dart';
import '../../application/exam/exam_mutation_command.dart';
import '../../application/practice/photo_answer_judgement.dart';
import '../../application/practice/photo_answer_submission.dart';
import '../../application/practice/practice_variant_preview.dart';
import '../../data/repositories/ai_engine_repository.dart';
import '../../services/ai_service.dart';
import '../../services/import_pipeline/import_pipeline_service.dart';
import '../../services/import_pipeline/import_task_coordinator.dart';

class AiDependenciesScope extends InheritedWidget {
  const AiDependenciesScope({
    super.key,
    required this.engineRepository,
    required this.aiConfigService,
    required this.aiService,
    required this.importPipelineService,
    required this.importTaskCoordinator,
    this.importPreferencesLoader,
    this.importPreferencesSaver,
    this.importTargetCatalogService,
    required this.answerGenerationService,
    required this.answerCommitCommand,
    required this.answerEntryGuard,
    required this.examMutationCommand,
    this.photoAnswerJudgement = const _UnavailablePhotoAnswerJudgement(),
    this.photoAnswerSubmission,
    this.photoAnswerHistory,
    this.practiceVariantPreview,
    required super.child,
  });

  final AiEngineRepository engineRepository;
  final AiConfigPresentationService aiConfigService;
  final AiService aiService;
  final ImportPipelineService importPipelineService;
  final ImportTaskCoordinator importTaskCoordinator;
  final ImportAdvancedPreferencesLoader? importPreferencesLoader;
  final ImportAdvancedPreferencesSaver? importPreferencesSaver;
  final ImportTargetCatalogService? importTargetCatalogService;

  /// P7 Application generation seam: Presentation never touches the
  /// provider adapter or any provider/DB type directly.
  final AiAnswerGenerationService answerGenerationService;

  /// P7 Application commit seam: the only formal write path for AI answers.
  final AiAnswerCommitCommand answerCommitCommand;

  /// ANSWER-ENTRY-GUARD routing seam: decides whether one persisted question
  /// may use the legacy AI answer entry, by real `storageId`. Fail-closed.
  final AiAnswerEntryGuard answerEntryGuard;

  /// Application authority for every production Exam write.
  final ExamMutationCommand examMutationCommand;

  /// Application seam for direct answer-image judgement. This path
  /// never creates an import task or a pending-review draft.
  final PhotoAnswerJudgementPort photoAnswerJudgement;
  final PhotoAnswerSubmissionCommand? photoAnswerSubmission;
  final PhotoAnswerHistoryQuery? photoAnswerHistory;

  /// Explicit, read-only variant generation; absent dependencies fail closed.
  final PracticeVariantPreviewService? practiceVariantPreview;

  static AiDependenciesScope of(BuildContext context) {
    final scope =
        context.dependOnInheritedWidgetOfExactType<AiDependenciesScope>();
    if (scope == null) {
      throw const AiEngineDependencyException();
    }
    return scope;
  }

  static AiDependenciesScope? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<AiDependenciesScope>();

  @override
  bool updateShouldNotify(AiDependenciesScope oldWidget) {
    return !identical(
            practiceVariantPreview, oldWidget.practiceVariantPreview) ||
        !identical(photoAnswerHistory, oldWidget.photoAnswerHistory) ||
        !identical(photoAnswerSubmission, oldWidget.photoAnswerSubmission) ||
        !identical(engineRepository, oldWidget.engineRepository) ||
        !identical(aiConfigService, oldWidget.aiConfigService) ||
        !identical(aiService, oldWidget.aiService) ||
        !identical(importPipelineService, oldWidget.importPipelineService) ||
        !identical(importTaskCoordinator, oldWidget.importTaskCoordinator) ||
        !identical(
            importPreferencesLoader, oldWidget.importPreferencesLoader) ||
        !identical(importPreferencesSaver, oldWidget.importPreferencesSaver) ||
        !identical(
            importTargetCatalogService, oldWidget.importTargetCatalogService) ||
        !identical(
            answerGenerationService, oldWidget.answerGenerationService) ||
        !identical(answerCommitCommand, oldWidget.answerCommitCommand) ||
        !identical(answerEntryGuard, oldWidget.answerEntryGuard) ||
        !identical(examMutationCommand, oldWidget.examMutationCommand) ||
        !identical(
          photoAnswerJudgement,
          oldWidget.photoAnswerJudgement,
        );
  }
}

final class _UnavailablePhotoAnswerJudgement
    implements PhotoAnswerJudgementPort {
  const _UnavailablePhotoAnswerJudgement();

  @override
  Future<PhotoAnswerJudgementResult> judge(
    PhotoAnswerJudgementRequest request,
  ) async {
    return PhotoAnswerJudgementResult.failed(
      PhotoAnswerJudgementFailure.engineUnavailable,
    );
  }
}
