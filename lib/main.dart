import 'application/practice/batch_practice.dart';
import 'application/profile/profile_study_stats_query.dart';
import 'application/practice/practice_variant_preview.dart';
import 'services/llm_service.dart';
import 'services/practice/llm_practice_variant_generator.dart';
import 'data/repositories/batch_practice_repository.dart';
import 'application/practice/immediate_practice.dart';
import 'data/repositories/practice_confirmation_repository.dart';
import 'services/practice/training_session_application_service.dart';
import 'services/today/today_training_query_adapter.dart';
import 'data/repositories/training_configuration_repository.dart';
import 'data/repositories/training_question_selection.dart';
import 'ui/dependencies/home_training_dependencies.dart';
import 'ui/dependencies/task_center_dependencies.dart';
import 'ui/composition/task_center_composition.dart';
import 'services/study_activity/study_activity_runtime.dart';
import 'data/repositories/study_activity_repository.dart';
import 'ui/dependencies/study_activity_dependencies_scope.dart';
import 'services/today/system_local_study_time_zone.dart';
import 'application/answer_completion/answer_completion_query.dart';
import 'application/answer_completion/answer_completion_supplemental.dart';
import 'data/repositories/imported_question_set_repository.dart';
import 'ui/dependencies/answer_completion_dependencies_scope.dart';
import 'application/practice/photo_answer_history.dart';
import 'core/observability/log_writer.dart';
import 'application/practice/photo_answer_submission.dart';
import 'application/practice/record_answer_attempt_command.dart';
import 'application/practice/practice_session_mutation_command.dart';
import 'application/questions/question_write_mutation_command.dart';
import 'data/repositories/answer_attempt_repository.dart';
import 'dart:async';
import 'application/external/android_foreground_access.dart';
import 'composition/android_device_app.dart';
import 'composition/android_http_app.dart';
import 'data/external/android_native_association_backend.dart';
import 'ui/dependencies/android_device_scope.dart';
import 'dart:io';
import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:uuid/uuid.dart';

import 'application/agent/agent_config_service.dart';
import 'application/ai_config/ai_config_service.dart';
import 'application/backup/backup_restore_coordinator.dart';
import 'application/agent/agent_runtime.dart';
import 'application/modules/module_composition.dart';
import 'application/modules/production_modules.dart';
import 'application/generated_question/generated_question_service.dart';
import 'application/generated_question/generated_local_authority.dart';
import 'application/backup/backup_restore_gate.dart';
import 'data/repositories/generated_local_authority_repository.dart';
import 'ui/dependencies/generated_question_dependencies_scope.dart';
import 'data/repositories/generated_proposal_repository.dart';
import 'application/agent/agent_turn.dart';
import 'application/answers/ai_answer_commit_command.dart';
import 'application/answers/ai_answer_entry_guard.dart';
import 'application/answers/ai_answer_generation.dart';
import 'application/questions/folder_query_port.dart';
import 'application/questions/question_bank_mutation_command.dart';
import 'application/questions/question_list_query_port.dart';
import 'application/questions/question_mutation_command.dart';
import 'application/safe_write/typed_answer_command.dart';
import 'application/supplemental_answers/supplemental_answer_activation_service.dart';
import 'application/supplemental_answers/supplemental_answer_command.dart';
import 'application/supplemental_answers/supplemental_answer_source_acquisition_service.dart';
import 'application/supplemental_answers/supplemental_source_inspection.dart';
import 'application/supplemental_answers/target_question_snapshot_service.dart';
import 'application/conversations/conversation_service.dart';
import 'application/content/content_asset_authority.dart';
import 'application/exam/exam_mutation_command.dart';
import 'application/practice/photo_answer_judgement.dart';
import 'application/file_library/library_folder_service.dart';
import 'application/import/import_advanced_preferences.dart';
import 'application/import/import_target_catalog_service.dart';
import 'application/import/snapshot_import.dart';
import 'services/import_review/local_snapshot_import_service.dart';
import 'ui/dependencies/snapshot_import_scope.dart';
import 'application/import/import_completion_navigation_policy.dart';
import 'application/retrieval/retrieval_scope_resolver.dart';
import 'application/retrieval/retrieval_service.dart';
import 'application/safe_write/agent_write_proposal_service.dart';
import 'application/study_plan/study_plan_command_service.dart';
import 'application/study_plan/study_plan_draft_service.dart';
import 'application/study_plan/study_plan_pool_order.dart';
import 'application/study_plan/study_plan_selection_service.dart';
import 'core/app_data_paths.dart';
import 'core/database/database_helper.dart';
import 'core/review_engine_service.dart';
import 'core/observability/app_logger.dart';
import 'application/projects/project_service.dart';
import 'application/study_query/study_query_service.dart';
import 'application/u1_workspace/u1_workspace_dtos.dart';
import 'application/u1_workspace/u1_workspace_facade.dart';
import 'data/repositories/ai_engine_repository.dart';
import 'data/credentials/secure_engine_credential_store.dart';
import 'data/persistence/engine_credential_store.dart';
import 'data/repositories/ai_config_store.dart';
import 'data/credentials/ai_engine_credential_activation.dart';
import 'data/repositories/agent_config_repository.dart';
import 'data/repositories/backup_database_authority.dart';
import 'data/repositories/backup_snapshot_repository.dart';
import 'data/repositories/registry_agent_profile_repository.dart';
import 'data/repositories/approved_agent_write_repository.dart';
import 'data/repositories/conversation_repository.dart';
import 'data/repositories/exam_repository.dart';
import 'data/repositories/library_file_repository.dart';
import 'data/repositories/library_folder_repository.dart';
import 'data/repositories/project_repository.dart';
import 'data/repositories/parsed_artifact_repository.dart';
import 'data/repositories/content_asset_reclamation_observation_repository.dart';
import 'data/repositories/retrieval_index_repository.dart';
import 'data/repositories/question_repository.dart';
import 'data/persistence/question_v2_persistence_mapper.dart';
import 'data/repositories/review_repository.dart';
import 'data/repositories/settings_repository.dart';
import 'application/external/local_authorization_service.dart';
import 'application/external/first_party_external_access.dart';
import 'composition/mcp_vnext_app_integration.dart';
import 'composition/mcp_vnext_windows_registration.dart';
import 'composition/mcp_vnext_development_pairing.dart';
import 'data/repositories/external_target_read_repository.dart';
import 'data/repositories/external_study_read_repository.dart';
import 'mcp/vnext_mcp_server.dart';
import 'data/repositories/external_question_read_repository.dart';
import 'data/repositories/external_file_read_repository.dart';
import 'ui/dependencies/first_party_external_scope.dart';
import 'data/repositories/external_authorization_repository.dart';
import 'ui/dependencies/local_authorization_scope.dart';
import 'data/repositories/ai_answer_commit_repository.dart';
import 'data/repositories/study_plan_persistence_repository.dart';
import 'data/repositories/study_plan_read_repository.dart';
import 'data/repositories/supplemental_answer_persistence_repository.dart';
import 'data/repositories/supplemental_answer_target_repository.dart';
import 'services/ai_service.dart';
import 'services/answers/ai_answer_provider_adapter.dart';
import 'services/agent/deepseek_responses_provider.dart';
import 'services/agent/deepseek_agent_model_compatibility_adapter.dart';
import 'services/backup/android_backup_directory_export.dart';
import 'services/backup/backup_restore_runtime.dart';
import 'services/backup/backup_preview_staging.dart';
import 'services/bank_update_notifier.dart' as bank_updates;
import 'services/import_review/import_perfect_auto_commit_service.dart';
import 'services/file_library/file_ingestion_service.dart';
import 'services/file_library/library_file_deletion_service.dart';
import 'services/file_library/managed_file_storage_adapter.dart';
import 'services/file_library/managed_artifact_storage_adapter.dart';
import 'services/file_library/managed_content_asset_store.dart';
import 'services/file_library/supplemental_source_reader.dart';
import 'services/file_library/content_asset_lifecycle_maintenance_service.dart';
import 'application/content/content_asset_maintenance.dart';
import 'data/repositories/content_asset_root_page_repository.dart';
import 'data/repositories/parsed_artifact_derived_maintenance_repository.dart';
import 'services/import_pipeline/import_pipeline_service.dart';
import 'services/import_pipeline/import_task_coordinator.dart';
import 'services/import_pipeline/ocr_request_scheduler.dart';
import 'services/import_pipeline/ocr_request_executor.dart';
import 'services/import_review/import_commit_service.dart';
import 'services/task_manager.dart';
import 'services/llm_providers/zhipu_ocr_client.dart';
import 'services/llm_providers/ai_provider_connection.dart';
import 'services/parsed_artifacts/deterministic_parsed_artifact_generation_adapter.dart';
import 'services/parsed_artifacts/ocr_parsed_artifact_generation_adapter.dart';
import 'services/parsed_artifacts/parsed_artifact_generation_router.dart';
import 'services/parsed_artifacts/parsed_artifact_lifecycle_service.dart';
import 'services/parsed_artifacts/parsed_artifact_derived_reconciliation_service.dart';
import 'services/practice/photo_answer_judgement_adapter.dart';
import 'services/retrieval/parsed_artifact_retrieval_source.dart';
import 'services/retrieval/deterministic_source_chunker.dart';
import 'services/study_plan/study_plan_practice_session_launcher.dart';
import 'ui/dependencies/ai_dependencies_scope.dart';
import 'ui/dependencies/content_asset_maintenance_scope.dart';
import 'ui/dependencies/practice_command_dependencies.dart';
import 'ui/dependencies/supplemental_answer_dependencies_scope.dart';
import 'ui/pages/backup/backup_restore_screen.dart';
import 'ui/pages/home_page.dart';
import 'ui/pages/import_staging_screen.dart';
import 'ui/theme/app_theme.dart';
import 'ui/theme/shiroha_theme_tokens.dart';
import 'application/appearance/appearance_settings_service.dart';
import 'ui/pages/main_screen.dart';
import 'ui/widgets/structured_content_renderer.dart';
import 'package:flutter_tex/flutter_tex.dart';

final ValueNotifier<ShirohaAppearance> globalThemeNotifier =
    ValueNotifier(ShirohaAppearance.light);
// Enable only in the separately authorized, visually accepted rollout stage.
const paperDefaultEnabled = false;
final appearanceSettingsService = AppearanceSettingsService(
    SettingsRepository.instance,
    paperDefaultEnabled: paperDefaultEnabled);
// 核心新增：全局消息总线钥匙，用于跨页面/后台任务弹窗
final GlobalKey<ScaffoldMessengerState> rootScaffoldMessengerKey =
    GlobalKey<ScaffoldMessengerState>();
// 核心新增：全局路由钥匙，用于后台任务完成后弹出弹窗
final GlobalKey<NavigatorState> globalNavigatorKey =
    GlobalKey<NavigatorState>();

// 新增：题库刷新事件总线
final ValueNotifier<int> globalBankUpdateNotifier =
    bank_updates.globalBankUpdateNotifier;

class DevHttpOverrides extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) {
    return super.createHttpClient(context)
      // 强制流量走本地 7890 端口 (绝大多数代理软件的默认混合端口)
      ..findProxy = (uri) {
        return "PROXY 127.0.0.1:7890;";
      }
      // 忽略证书校验，防止代理软件的中间人劫持报错
      ..badCertificateCallback =
          (X509Certificate cert, String host, int port) => true;
  }
}

void main(List<String> arguments) {
  if (arguments.isEmpty) {
    runShirohaQuiz();
  } else if (arguments.length == 1 &&
      arguments.single == '--shiroha-bridge-pairing-ui') {
    unawaited(runDevelopmentBridgePairing());
  } else {
    exitCode = 64;
  }
}

/// Runs the existing App composition with explicit isolated-smoke dependencies.
///
/// Normal startup supplies neither override and retains its OS data authority.
void runShirohaQuiz({
  AppDataPaths? dataPaths,
  EngineCredentialStore Function()? createCredentialStore,
}) {
  runZonedGuarded<Future<void>>(
    () async {
      WidgetsFlutterBinding.ensureInitialized();
      final appDataPaths = dataPaths ??
          AppDataPaths.fromApplicationSupportDirectory(
            await getApplicationSupportDirectory(),
            environment: kReleaseMode
                ? AppDataEnvironment.production
                : AppDataEnvironment.development,
          );
      await AppLogger.initialize(
        directory: Directory(appDataPaths.runtimeRoot),
      );

      FlutterError.onError = (details) {
        AppLogger.error(
          'Unhandled Flutter framework error',
          module: 'Flutter',
          error: details.exception,
          stackTrace: details.stack,
        );
        FlutterError.presentError(details);
      };

      PlatformDispatcher.instance.onError = (error, stackTrace) {
        AppLogger.error(
          'Unhandled platform error',
          module: 'Platform',
          error: error,
          stackTrace: stackTrace,
        );
        return false;
      };

      // 桌面端（Windows / Linux）与 Android 需通过 FFI 加载 SQLite 原生库
      if (Platform.isWindows || Platform.isLinux || Platform.isAndroid) {
        sqfliteFfiInit();
        databaseFactory = databaseFactoryFfi;
      }

      DatabaseHelper.configureAppDataPaths(appDataPaths);
      final databaseHelper = DatabaseHelper.instance;
      final managedFileStorage = ManagedFileStorageAdapter(
        managedRoot: Directory(appDataPaths.managedFilesRoot),
      );
      final contentAssetStore = ManagedContentAssetStore(
        managedRoot: Directory(appDataPaths.managedFilesRoot),
      );
      final reclamationObservations =
          ContentAssetReclamationObservationRepository(
        databaseHelper: databaseHelper,
      );
      final backupSnapshotRepository = BackupSnapshotRepository(
        databaseHelper: databaseHelper,
      );
      late Future<void> Function() relaunchApp;
      McpVnextWindowsAppRegistration? externalIntegration;
      AndroidAccessLifecycle? androidIntegration;
      final backupRestore = BackupRestoreCoordinator(
        createDirectoryExport: Platform.isAndroid
            ? () => AndroidBackupDirectoryExport(
                  profile: dataPaths == null
                      ? appDataPaths.environment.directoryName
                      : null,
                )
            : null,
        compositionReload: () => relaunchApp(),
        onRollbackFailed: BackupMaintenanceScreen.show,
        operations: BackupRestoreRuntime(
          databaseAuthority: SqliteBackupDatabaseAuthority(
            beforeClose: () async {
              await externalIntegration?.close();
              await androidIntegration?.close();
            },
            databaseHelper: databaseHelper,
            snapshotRepository: backupSnapshotRepository,
          ),
          snapshotRepository: backupSnapshotRepository,
          managedFileStorage: managedFileStorage,
          contentAssetStore: contentAssetStore,
          admitLiveOnStartup: true,
          restoreRoot: await BackupPreviewStaging.resolveRestoreRoot(
              Directory(appDataPaths.applicationSupportRoot),
              Directory(appDataPaths.restoreRoot)),
          managedFilesRoot: Directory(appDataPaths.managedFilesRoot),
        ),
      );
      // Hard B0-I0 startup order: unfinished restore journal recovery MUST
      // complete before any production DatabaseHelper open.
      final b0StartupRecovery = await backupRestore.recoverStartupIfNeeded();
      if (b0StartupRecovery.blocked) {
        AppLogger.error(
          'B0 restore startup recovery blocked normal initialization',
          module: 'Backup',
          data: <String, Object?>{
            'stage': 'startup_recovery',
            'status': 'blocked',
            'failureCode': b0StartupRecovery.failure?.name,
          },
        );
        BackupMaintenanceScreen.show(b0StartupRecovery.diagnosticId);
        return;
      }

      var isFirstComposition = true;
      GeneratedLocalAuthorityFactory? generatedLocalAuthority;
      LocalAuthorizationService? localAuthorization;
      LocalSnapshotImportService? localSnapshots;

      Future<void> composeAndRun() async {
        await externalIntegration?.close();
        await androidIntegration?.close();
        // B0 holds maintenance through recomposition. Old read sessions and
        // target confirmations must stay invalid after that window closes.
        generatedLocalAuthority?.invalidate();
        localAuthorization?.invalidate();
        localSnapshots?.invalidate();
        if (!isFirstComposition) {
          // B0-I0 in-memory invalidation: clear process-lifetime transient
          // state before constructing a fresh composition over the restored DB.
          SettingsRepository.instance.clearCache();
          await TaskManager.instance.resetTransientStateForRestore();
          ReviewEngineService().resetTransientStateForRestore();
          ApprovedAgentWriteRepository.instance.clearTransientState();
        }
        isFirstComposition = false;

        final authorizationDatabase = await databaseHelper.database;
        final activityService = await createStudyActivityRuntime(
            persistence: StudyActivityRepository(
                database: () => databaseHelper.database));
        final studyActivity = StudyActivityDependencies(
            service: activityService, query: activityService);

        final libraryFileRepository = LibraryFileRepository(
          databaseHelper: databaseHelper,
        );
        final managedArtifactStorage = ManagedArtifactStorageAdapter(
          managedRoot: Directory(appDataPaths.managedFilesRoot),
        );
        final fileIngestionService = FileIngestionService(
          storage: managedFileStorage,
          repository: libraryFileRepository,
        );
        final libraryFileDeletion = LibraryFileDeletionService(
          metadataRepository: libraryFileRepository,
          deletionRepository: libraryFileRepository,
          managedFileStorage: managedFileStorage,
          managedArtifactStorage: managedArtifactStorage,
        );
        final productionQuestionMapper = QuestionV2PersistenceMapper(
          contentAssetAuthority: contentAssetStore,
        );
        final projectRepository = SqliteProjectRepository(
          databaseHelper: databaseHelper,
        );
        final projectService = ProjectService(repository: projectRepository);
        const uuid = Uuid();
        final conversationService = ConversationService(
          repository: SqliteConversationRepository(
            databaseHelper: databaseHelper,
          ),
          conversationIdFactory: uuid.v4,
          messageIdFactory: uuid.v4,
          clock: () => DateTime.now().toUtc(),
        );
        final folderService = LibraryFolderService(
          repository: SqliteLibraryFolderRepository(
            databaseHelper: databaseHelper,
          ),
          folderIdFactory: uuid.v4,
        );
        final questionRepository = QuestionRepository(
          databaseHelper: databaseHelper,
          mapper: productionQuestionMapper,
        );
        final importTargetCatalog = ImportTargetCatalogService(
          catalog: questionRepository,
          selectionStore: SettingsRepository.instance,
        );
        final authorizationRepository = SqliteExternalAuthorizationRepository(
            databaseHelper: databaseHelper);
        final authorizationService = LocalAuthorizationService(
            repository: authorizationRepository,
            profiles: authorizationRepository,
            files: folderService,
            projects: projectService,
            mintProfileId: uuid.v4,
            compositionIsCurrent: () => authorizationDatabase.isOpen);
        localAuthorization = authorizationService;
        final examMutationCommand = ExamMutationCommand(
          ExamRepository(databaseHelper: databaseHelper),
        );
        final studyQueryService = StudyQueryService(
          questionQuery: questionRepository,
          metricsQuery: ReviewRepository(databaseHelper: databaseHelper),
        );
        final aiConfigStore = SqliteAiConfigStore(
          databaseHelper: databaseHelper,
        );
        final agentConfigStore = SqliteAgentConfigStore(
          databaseHelper: databaseHelper,
        );
        final engineRepository = await activateAiEngineRepository(
          openDatabase: () async {
            await databaseHelper.database;
          },
          store: databaseHelper,
          migrationStore: databaseHelper,
          createCredentialStore:
              createCredentialStore ?? SecureEngineCredentialStore.new,
          configStore: aiConfigStore,
          agentReferences: agentConfigStore,
        );
        final aiConfigService = AiConfigService(
          repository: engineRepository.configServiceRepository,
          providerConnection: HttpAiProviderConnection(client: http.Client()),
          modelRefFactory: uuid.v4,
          clock: () => DateTime.now().toUtc().millisecondsSinceEpoch,
        );
        // P7 composition: Presentation only sees the Application seams.
        final answerGenerationService = AiAnswerGenerationService(
          questionPort: questionRepository,
          providerPort: AiAnswerProviderAdapter(
            engineRepository: engineRepository,
          ),
          idFactory: uuid.v4,
          clock: () => DateTime.now().toUtc(),
        );
        final practiceVariantPreview = PracticeVariantPreviewService(
          LlmPracticeVariantGenerator(
              LLMService(engineRepository: engineRepository)),
        );
        final answerCommitCommand = AiAnswerCommitCommand(
          persistencePort: AiAnswerCommitRepository(
            databaseHelper: databaseHelper,
            mapper: productionQuestionMapper,
          ),
        );
        // ANSWER-ENTRY-GUARD: the legacy editor AI entry classifies its target
        // through the same typed-aware Application read the P7 seam uses.
        final answerEntryGuard = AiAnswerEntryGuard(
          questionPort: questionRepository,
          clock: () => DateTime.now().toUtc(),
        );
        // Agent candidates resolve directly from the Provider / Model
        // Registry (the model-asset authority), not the legacy projection.
        final agentProfileRepository = RegistryAgentProfileRepository(
          aiConfigRepository: engineRepository.configServiceRepository,
        );
        final agentSettingsService = AgentSettingsService.forTurns(
          configStore: agentConfigStore,
          profileCatalog: agentProfileRepository,
          transportCompatibility:
              const DeepSeekAgentModelCompatibilityAdapter(),
        );
        final agentWritePersistence = ApprovedAgentWriteRepository(
          databaseHelper: databaseHelper,
          mapper: productionQuestionMapper,
        );
        final agentWriteProposalService = AgentWriteProposalService(
          agentWritePersistence,
        );
        final studyPlanReadRepository = StudyPlanReadRepository(
          databaseHelper: databaseHelper,
        );
        final studyPlanDraftService = StudyPlanDraftService(
          planningPort: studyPlanReadRepository,
          draftIdFactory: uuid.v4,
          clock: () => DateTime.now().toUtc(),
        );
        final studyPlanPersistenceRepository = StudyPlanPersistenceRepository(
          databaseHelper: databaseHelper,
        );
        final studyPlanCommandService = StudyPlanCommandService(
          draftService: studyPlanDraftService,
          persistencePort: studyPlanPersistenceRepository,
          planIdFactory: uuid.v4,
          clock: () => DateTime.now().toUtc(),
        );
        // SPL-1-U0 focused seams: deterministic dynamic selection + the narrow
        // Practice materialization/session adapter. All read from the same
        // long-lived StudyPlan repositories; nothing new is persisted.
        final studyPlanSelectionService = StudyPlanSelectionService(
          persistencePort: studyPlanPersistenceRepository,
          planningPort: studyPlanReadRepository,
          candidateQueryPort: studyPlanReadRepository,
          poolOrder: const StudyPlanPoolOrder(),
          clock: () => DateTime.now().toUtc(),
        );
        final studyPlanSessionLauncher = StudyPlanPracticeSessionLauncher();
        final importPreferencesLoader =
            SettingsRepository.instance.getImportAdvancedPreferences;
        final initialImportPreferences = await importPreferencesLoader();
        final ocrRequestScheduler = OcrRequestScheduler(
          maxConcurrentRequests:
              initialImportPreferences.effectiveOcrTaskConcurrency,
        );
        Future<void> saveImportPreferences(
          ImportAdvancedPreferences preferences,
        ) async {
          await SettingsRepository.instance.setImportAdvancedPreferences(
            preferences,
          );
          ocrRequestScheduler.updateMaxConcurrentRequests(
            preferences.effectiveOcrTaskConcurrency,
          );
        }

        final ocrRequestExecutor = OcrRequestExecutor(
          scheduler: ocrRequestScheduler,
          preferencesLoader: importPreferencesLoader,
        );

        final parsedArtifactRepository = ParsedArtifactRepository(
          databaseHelper: databaseHelper,
        );
        final retrievalIndex = SqliteRetrievalIndexRepository(
          databaseHelper: databaseHelper,
        );
        final parsedArtifactLifecycle = ParsedArtifactLifecycleService(
          libraryFileRepository: libraryFileRepository,
          artifactRepository: parsedArtifactRepository,
          retrievalIndex: retrievalIndex,
          artifactStorage: managedArtifactStorage,
          reclamationReset: reclamationObservations,
          generationPort: ParsedArtifactGenerationRouter(
            deterministicGeneration:
                DeterministicParsedArtifactGenerationAdapter(
              managedFileStorage: managedFileStorage,
            ),
            ocrGeneration: OcrParsedArtifactGenerationAdapter(
              managedFileStorage: managedFileStorage,
              ocrClient: const ZhipuOcrClient(),
              requestScheduler: ocrRequestScheduler,
              requestExecutor: ocrRequestExecutor,
              activeOcrProfileLoader: engineRepository.getActiveOcrEngine,
              contentAssetStore: contentAssetStore,
              reclamationReset: reclamationObservations,
            ),
          ),
        );
        final answerCompletionQuery =
            ImportedQuestionSetRepository(databaseHelper: databaseHelper);
        final answerCompletionSupplemental =
            AnswerCompletionSupplementalService(
                query: answerCompletionQuery,
                fileCatalog: libraryFileRepository,
                artifactPort: parsedArtifactLifecycle,
                ingestion: fileIngestionService);
        // P6-ACT-1 composition: Presentation reaches the P6 supplemental-answer
        // chain only through this activation service and confirm command.
        final supplementalAnswerActivation =
            SupplementalAnswerActivationService(
          fileCatalog: libraryFileRepository,
          targetSnapshotService: TargetQuestionSnapshotService(
            port: SupplementalAnswerTargetRepository(
              questionRepository: questionRepository,
              projectRepository: projectRepository,
            ),
          ),
          artifactPort: parsedArtifactLifecycle,
        );
        final supplementalAnswerSourceAcquisition =
            SupplementalAnswerSourceAcquisitionService(
          ingestion: fileIngestionService,
          artifactPort: parsedArtifactLifecycle,
          activationService: supplementalAnswerActivation,
        );
        final supplementalAnswerConfirmCommand =
            SupplementalAnswerConfirmCommand(
          artifactPort: parsedArtifactLifecycle,
          persistencePort: SupplementalAnswerPersistenceRepository(
            databaseHelper: databaseHelper,
            mapper: productionQuestionMapper,
          ),
        );
        // P6 SV-B composition: the original-source inspection capability is
        // assembled once here and handed to the review flow through the
        // Answer Completion dependency scope.
        const supplementalSourceInspectionMaxBytes = 64 * 1024 * 1024;
        final supplementalSourceInspection =
            SupplementalSourceInspectionService(
          fileCatalog: libraryFileRepository,
          artifactPort: parsedArtifactLifecycle,
          sourceReader: SupplementalSourceReader(
            managedStorage: managedFileStorage,
          ),
          maxBytes: supplementalSourceInspectionMaxBytes,
        );
        final contentAssetMaintenance = ContentAssetLifecycleMaintenanceService(
          rootPages: SqliteContentAssetRootPageRepository(
            databaseHelper: databaseHelper,
          ),
          contentAssets: contentAssetStore,
          parsedArtifacts: parsedArtifactLifecycle,
          observations: reclamationObservations,
        );
        final derivedReconciliation =
            ParsedArtifactDerivedReconciliationService(
          derivedRows: SqliteParsedArtifactDerivedMaintenanceRepository(
            databaseHelper: databaseHelper,
          ),
          managedRoot: Directory(appDataPaths.managedFilesRoot),
          storage: managedArtifactStorage,
          artifacts: parsedArtifactLifecycle,
        );
        final retrievalService = RetrievalService(
          scopeResolver: ApplicationRetrievalScopeResolver(
            projectRepository: projectRepository,
            conversationService: conversationService,
          ),
          artifactSource: ParsedArtifactRetrievalSource(
            lifecycle: parsedArtifactLifecycle,
            metadata: parsedArtifactRepository,
          ),
          index: retrievalIndex,
          chunker: const DeterministicSourceChunker(),
        );
        final generatedProposalRepository =
            GeneratedProposalRepository(databaseHelper: databaseHelper);
        final generatedQuestionService = GeneratedQuestionService(
            generatedProposalRepository,
            admission: GeneratedQuestionAdmission(idFactory: uuid.v4));
        final localAuthorityRepository =
            GeneratedLocalAuthorityRepository(databaseHelper: databaseHelper);
        final localAuthority = GeneratedLocalAuthorityFactory(
            identity: localAuthorityRepository,
            proposals: localAuthorityRepository,
            compositionIsCurrent: () =>
                !BackupRestoreMutationGate.instance.isMaintenance);
        generatedLocalAuthority = localAuthority;
        final moduleComposition =
            const ModuleComposer().compose(buildDefaultModules(
          study: studyQueryService,
          retrieval: retrievalService,
          missingAnswerPersistence: agentWritePersistence,
          missingAnswerProposals: agentWriteProposalService,
          studyPlan: studyPlanDraftService,
          generatedQuestions: generatedQuestionService,
        ));
        final u1WorkspaceFacade = U1WorkspaceFacade(
          projectService: projectService,
          fileRepository: libraryFileRepository,
          fileIngestion: fileIngestionService,
          folderService: folderService,
          studyQueryService: studyQueryService,
          parsedArtifactLifecycle: parsedArtifactLifecycle,
          libraryFileDeletion: libraryFileDeletion,
          mcpProjection: McpWorkspaceProjection(
            state: McpCapabilityState.configuredAvailable,
            transport: McpTransport.localStdio,
            permission: McpPermission.readOnly,
            toolNames: moduleComposition.mcpSurface
                .map((p) => p.key)
                .toList(growable: false),
          ),
        );
        final agentRuntime = ShirohaAgentRuntime(
          conversationService: conversationService,
          configResolver: AgentRuntimeConfigResolver(
            configStore: agentConfigStore,
            admitFileHistory: agentConfigStore.admitFileHistory,
            profileResolver: agentProfileRepository,
            transportCompatibility:
                const DeepSeekAgentModelCompatibilityAdapter(),
          ),
          providerFactory: (resolved) => DeepSeekResponsesProvider(
            profile: resolved.profile,
            clientFactory: () => http.Client(),
          ),
          agentSurface: moduleComposition.agentSurface,
        );
        final taskManager = TaskManager.instance;
        final importCommitService = ImportCommitService(
          questionRepository: questionRepository,
          taskManager: taskManager,
          contentAssetStore: contentAssetStore,
        );
        final perfectAutoCommitService = ImportPerfectAutoCommitService(
          taskManager: taskManager,
          commitService: importCommitService,
          preferencesLoader: importPreferencesLoader,
          targetCatalog: importTargetCatalog,
        );
        final aiService = AiService(
          engineRepository: engineRepository,
          taskManager: taskManager,
        );
        final photoAnswerJudgement = PhotoAnswerJudgementAdapter(
            engineRepository: engineRepository,
            contentAssetResolver: contentAssetStore);
        final photoAnswerHistory = PhotoAnswerHistoryQuery(
            attempts: AnswerAttemptRepository(databaseHelper: databaseHelper),
            files: libraryFileRepository);
        final photoAnswerSubmission = PhotoAnswerSubmissionCommand(
          ingestion: fileIngestionService,
          attempts: RecordAnswerAttemptCommand(
              AnswerAttemptRepository(databaseHelper: databaseHelper)),
          deletion: libraryFileDeletion,
          diagnostic: (failure) => LogWriter.error(
              'Photo answer compensation pending',
              module: 'Practice',
              data: {'failure': failure.name}),
        );
        final immediatePractice = ImmediatePracticeCommand(
          PracticeConfirmationRepository(Future.value(authorizationDatabase)),
        );
        final practiceReview = ReviewRepository(databaseHelper: databaseHelper);
        final practiceCommands = PracticeCommandDependencies(
          immediate: immediatePractice,
          batch: BatchPracticeCommand(
            store: BatchPracticeRepository(Future.value(authorizationDatabase)),
            ticketFactory: uuid.v4,
            selectQuestions: (bank, filter) async {
              final quota = await SettingsRepository.instance
                  .getDailyQuota(bank, defaultQuota: 40);
              final questions =
                  await practiceReview.getPersistedStudySessionQuestions(
                      bank, DateTime.now().millisecondsSinceEpoch ~/ 1000,
                      type: filter, limit: quota > 0 ? quota : 40);
              return batchPracticeCandidates(questions);
            },
            preferences: immediatePractice.preferences,
            globalPreferences: immediatePractice.globalPreferences,
            judgeText: aiService.judgePracticeText,
            judgeBatch: aiService.judgePracticeBatch,
          ),
          questionMutation:
              QuestionMutationCommand(QuestionRepository.instance),
          practiceSessionMutation:
              PracticeSessionMutationCommand(QuestionRepository.instance),
          questionWriteMutation:
              QuestionWriteMutationCommand(QuestionRepository.instance),
          recordAttempt: RecordAnswerAttemptCommand(
              AnswerAttemptRepository(databaseHelper: databaseHelper)),
        );
        final importPipelineService = ImportPipelineService(
          aiService: aiService,
          engineRepository: engineRepository,
          taskManager: taskManager,
          ocrRequestScheduler: ocrRequestScheduler,
          importPreferencesLoader: importPreferencesLoader,
          contentAssetStore: contentAssetStore,
          reclamationReset: reclamationObservations,
        );
        var autoReviewNavigationInProgress = false;
        final importTaskCoordinator = ImportTaskCoordinator(
          taskManager: taskManager,
          parser: importPipelineService.parseFiles,
          requestScheduler: ocrRequestScheduler,
          contentAssetStore: contentAssetStore,
          ocrMaxConcurrencyResolver: () async {
            final preferences = await importPreferencesLoader();
            return preferences.effectiveOcrTaskConcurrency;
          },
          perfectAutoCommitService: perfectAutoCommitService,
          onAutoCommitted: (bankName, questionCount) {
            bank_updates.globalBankUpdateNotifier.value++;
            final messenger = rootScaffoldMessengerKey.currentState;
            messenger?.clearSnackBars();
            messenger?.showSnackBar(SnackBar(
              content: Text('已自动导入 $questionCount 题到「$bankName」'),
              backgroundColor: Colors.green,
            ));
          },
          onReadyForReview: (sourceDescription) {
            rootScaffoldMessengerKey.currentState?.showSnackBar(
              SnackBar(
                content: Text('$sourceDescription 解析完成，请前往传输中心校对入库'),
                backgroundColor: Colors.orange,
              ),
            );
          },
          onSingleReadyForReview: (taskId) async {
            final preferences = await importPreferencesLoader();
            final navigator = globalNavigatorKey.currentState;
            final task = taskManager.tasks
                .where((entry) => entry.id == taskId)
                .firstOrNull;
            if (navigator == null ||
                task == null ||
                task.parsedData == null ||
                !const ImportCompletionNavigationPolicy().shouldOpenReview(
                  behavior: preferences.completionBehavior,
                  singleUserTask: task.batchId == null,
                  pendingReview: task.status == TaskStatus.pendingReview,
                  foreground: WidgetsBinding.instance.lifecycleState ==
                      AppLifecycleState.resumed,
                  navigationFree:
                      !autoReviewNavigationInProgress && !navigator.canPop(),
                )) {
              return false;
            }
            autoReviewNavigationInProgress = true;
            unawaited(navigator
                .push(MaterialPageRoute<void>(
                  builder: (_) => ImportStagingScreen(
                    taskId: task.id,
                    parsedQuestions: task.parsedData!,
                    warnings: task.warnings,
                    diagnostics: task.diagnostics,
                    folderQuery: questionRepository,
                    commitService: importCommitService,
                    initialExplanationRetentionMode:
                        task.explanationRetentionMode,
                  ),
                ))
                .whenComplete(() => autoReviewNavigationInProgress = false));
            return true;
          },
        );

        await taskManager.ready;
        final lifecycleReport = await contentAssetMaintenance.reportOnly();
        AppLogger.info(
          'Content asset maintenance observation completed',
          module: 'ContentAssetLifecycle',
          data: <String, Object?>{
            'status': lifecycleReport.outcome.name,
            'physicalCount': lifecycleReport.physicalCount,
            'liveCount': lifecycleReport.liveCount,
            'unobservedCount': lifecycleReport.unobservedCount,
            'gracePendingCount': lifecycleReport.gracePendingCount,
            'graceEligibleCount': lifecycleReport.graceEligibleCount,
          },
        );
        final derivedReport = await derivedReconciliation.reconcile();
        AppLogger.info(
          'Parsed artifact derived reconciliation completed',
          module: 'ParsedArtifact',
          data: <String, Object?>{
            'status': derivedReport.outcome.name,
            'staleSidecars': derivedReport.staleSidecars,
            'deletedSidecars': derivedReport.deletedSidecars,
            'staleRetrievalBuilds': derivedReport.staleRetrievalBuilds,
          },
        );

        try {
          globalThemeNotifier.value = await appearanceSettingsService.load();
        } catch (_) {
          SettingsRepository.instance.clearCache();
          globalThemeNotifier.value = ShirohaAppearance.light;
          AppLogger.warning('Appearance setting unavailable; using light',
              module: 'Application');
        }

        // 初始化 flutter_tex MathJax 渲染服务
        // Windows/Linux/macOS 桌面端的 webview_flutter 无完整实现，跳过
        if (Platform.isAndroid || Platform.isIOS) {
          await TeXRenderingServer.start();
        }

        AppLogger.info('Application started', module: 'Application');
        McpVnextWindowsAppRegistration? externalRegistration;
        final legacyAndroid = Platform.isAndroid &&
            await AndroidDeviceMethodChannel.legacyValidationSelected();
        final unifiedAndroid = Platform.isAndroid &&
            (!legacyAndroid ||
                const bool.fromEnvironment('SHIROHA_UNIFIED_LINK'));
        McpVnextAppIntegration createExternalIntegration() =>
            McpVnextAppIntegration(
                profileVersion: unifiedAndroid ? 3 : 2,
                source: VnextDataSource(
                    Platform.isAndroid ? 'android' : 'windows', 'local'),
                study: unifiedAndroid
                    ? SqliteExternalStudyReadRepository(
                        databaseHelper: databaseHelper)
                    : null,
                targets: SqliteExternalTargetReadRepository(
                    databaseHelper: databaseHelper),
                questions: SqliteExternalQuestionReadRepository(
                    databaseHelper: databaseHelper),
                files: SqliteExternalFileReadRepository(
                    databaseHelper: databaseHelper),
                policy: authorizationService,
                authorization: authorizationRepository,
                proposals: generatedProposalRepository,
                localAuthority: localAuthority,
                artifacts: parsedArtifactLifecycle,
                artifactMetadata: parsedArtifactRepository,
                index: retrievalIndex,
                chunker: const DeterministicSourceChunker(),
                mintId: uuid.v4,
                observeRelay: () =>
                    externalRegistration?.relayObservation ??
                    const FirstPartyRelayObservation(
                        FirstPartyRelayPhase.unavailable),
                compositionIsCurrent: () => authorizationDatabase.isOpen);
        final integration =
            Platform.isWindows ? createExternalIntegration() : null;
        final androidLegacy = legacyAndroid
            ? AndroidDeviceApp(
                createIntegration: createExternalIntegration,
                policy: authorizationService,
                applicationCurrent: () => authorizationDatabase.isOpen,
                mintId: uuid.v4)
            : null;
        final androidHttp = Platform.isAndroid && !legacyAndroid
            ? AndroidHttpApp(
                createIntegration: createExternalIntegration,
                applicationCurrent: () => authorizationDatabase.isOpen,
                mintId: uuid.v4)
            : null;
        final android = androidIntegration = androidLegacy ?? androidHttp;
        externalRegistration = integration == null
            ? null
            : McpVnextWindowsAppRegistration.appOwnedRelay(integration,
                onRelayEvent: (event, connection) => AppLogger.info(
                        'Codex relay lifecycle',
                        module: 'MCP',
                        data: {
                          'event': event,
                          'connection': connection,
                          'appPid': pid
                        }));
        externalIntegration = externalRegistration;
        await externalRegistration?.start();
        localSnapshots = LocalSnapshotImportService(
            questions: questionRepository,
            manager: taskManager,
            commitService: importCommitService);
        final app = ShirohaQuizApp(
          profileStudyStatsQuery:
              ProfileStudyStatsQuery(questionRepository.getHeatmapData),
          snapshotImport: localSnapshots,
          localAuthorization: authorizationService,
          generatedLocalAuthority: localAuthority,
          generatedQuestionService: generatedQuestionService,
          generatedUiContributions: moduleComposition.uiContributions,
          assistantUiContributions: moduleComposition.uiContributions,
          taskCenter: createTaskCenterDependencies(
              manager: taskManager,
              coordinator: importTaskCoordinator,
              folderQuery: questionRepository,
              commitService: importCommitService),
          studyActivity: studyActivity,
          engineRepository: engineRepository,
          aiConfigService: aiConfigService,
          aiService: aiService,
          importPipelineService: importPipelineService,
          importTaskCoordinator: importTaskCoordinator,
          importPreferencesLoader: importPreferencesLoader,
          importPreferencesSaver: saveImportPreferences,
          importTargetCatalogService: importTargetCatalog,
          importCommitService: importCommitService,
          answerGenerationService: answerGenerationService,
          practiceVariantPreview: practiceVariantPreview,
          answerCommitCommand: answerCommitCommand,
          answerEntryGuard: answerEntryGuard,
          examMutationCommand: examMutationCommand,
          practiceCommands: practiceCommands,
          photoAnswerJudgement: photoAnswerJudgement,
          photoAnswerSubmission: photoAnswerSubmission,
          photoAnswerHistory: photoAnswerHistory,
          questionListQuery: questionRepository,
          questionMutationPersistence: questionRepository,
          typedAnswerPersistence: questionRepository,
          questionBankMutationPersistence: questionRepository,
          folderQuery: questionRepository,
          u1WorkspaceFacade: u1WorkspaceFacade,
          conversationService: conversationService,
          agentSettingsService: agentSettingsService,
          startAgentTurn: agentRuntime.startTurn,
          startRetrievalTurn: agentRuntime.startTurnWithRetrieval,
          proposalService: agentWriteProposalService,
          studyPlanDraftService: studyPlanDraftService,
          studyPlanCommandService: studyPlanCommandService,
          studyPlanSelectionService: studyPlanSelectionService,
          studyPlanSessionLauncher: studyPlanSessionLauncher,
          backupRestore: backupRestore,
          contentAssetResolver: contentAssetStore,
          contentAssetMaintenance: contentAssetMaintenance,
          answerCompletionQuery: answerCompletionQuery,
          answerCompletionSupplemental: answerCompletionSupplemental,
          supplementalAnswerActivationService: supplementalAnswerActivation,
          supplementalAnswerSourceAcquisitionService:
              supplementalAnswerSourceAcquisition,
          supplementalAnswerConfirmCommand: supplementalAnswerConfirmCommand,
          supplementalSourceInspectionService: supplementalSourceInspection,
          onRestoreCompleted: () {},
        );
        runApp(
          android != null
              ? AndroidAccessLifetime(
                  key: ObjectKey(android),
                  access: android,
                  child: androidHttp != null
                      ? AndroidHttpAccessScope(access: androidHttp, child: app)
                      : AndroidDeviceScope(access: androidLegacy!, child: app),
                )
              : integration == null
                  ? app
                  : FirstPartyExternalLifetime(
                      key: ObjectKey(integration),
                      access: integration.controls,
                      close: externalRegistration!.close,
                      flushExitLogs: AppLogger.flushForExit,
                      child: app,
                    ),
        );
      }

      relaunchApp = composeAndRun;
      await composeAndRun();
    },
    (error, stackTrace) {
      AppLogger.error(
        'Unhandled root-zone error',
        module: 'Application',
        error: error,
        stackTrace: stackTrace,
      );
      Error.throwWithStackTrace(error, stackTrace);
    },
  );
}

// Both normal startup and the database splash route share the same wiring.
HomeTrainingDependencies _createHomeTrainingDependencies() {
  final configuration = TrainingConfigurationRepository();
  return HomeTrainingDependencies(
    today: TodayTrainingQueryAdapter(
        configuration: configuration,
        timeZone: const SystemLocalStudyTimeZone(),
        zoneName: SystemLocalStudyTimeZone.zoneName),
    contentQuery: configuration,
    command: configuration,
    configurationQuery: configuration,
    orderCommand: configuration,
    session: DefaultTrainingSessionApplicationService(
        selection: TrainingQuestionSelection(
            database: () => DatabaseHelper.instance.database),
        reviewEngine: ReviewEngineService()),
  );
}

class ShirohaQuizApp extends StatelessWidget {
  const ShirohaQuizApp({
    super.key,
    this.snapshotImport,
    this.generatedLocalAuthority,
    this.generatedQuestionService,
    this.generatedUiContributions = const [],
    this.assistantUiContributions,
    required this.engineRepository,
    required this.aiConfigService,
    required this.aiService,
    required this.importPipelineService,
    required this.importTaskCoordinator,
    this.importPreferencesLoader,
    this.importPreferencesSaver,
    this.importTargetCatalogService,
    this.importCommitService,
    required this.answerGenerationService,
    this.practiceVariantPreview,
    required this.answerCommitCommand,
    required this.answerEntryGuard,
    required this.examMutationCommand,
    required this.practiceCommands,
    this.studyActivity,
    this.taskCenter,
    required this.photoAnswerJudgement,
    this.photoAnswerSubmission,
    this.photoAnswerHistory,
    required this.questionListQuery,
    required this.questionMutationPersistence,
    required this.typedAnswerPersistence,
    required this.questionBankMutationPersistence,
    required this.folderQuery,
    required this.u1WorkspaceFacade,
    required this.conversationService,
    required this.agentSettingsService,
    required this.profileStudyStatsQuery,
    required this.startAgentTurn,
    this.startRetrievalTurn,
    this.proposalService,
    this.studyPlanDraftService,
    this.studyPlanCommandService,
    this.studyPlanSelectionService,
    this.studyPlanSessionLauncher,
    this.backupRestore,
    this.contentAssetResolver,
    this.contentAssetMaintenance,
    this.answerCompletionQuery,
    this.answerCompletionSupplemental,
    this.supplementalAnswerActivationService,
    this.supplementalAnswerSourceAcquisitionService,
    this.supplementalAnswerConfirmCommand,
    this.supplementalSourceInspectionService,
    this.onRestoreCompleted,
    this.localAuthorization,
  });

  final AiEngineRepository engineRepository;
  final LocalAuthorizationService? localAuthorization;
  final SnapshotImport? snapshotImport;
  final GeneratedLocalAuthorityFactory? generatedLocalAuthority;
  final GeneratedQuestionService? generatedQuestionService;
  final List<ModuleUiContribution> generatedUiContributions;
  final List<ModuleUiContribution>? assistantUiContributions;
  final AiConfigPresentationService aiConfigService;
  final AiService aiService;
  final ImportPipelineService importPipelineService;
  final ImportTaskCoordinator importTaskCoordinator;
  final ImportAdvancedPreferencesLoader? importPreferencesLoader;
  final ImportAdvancedPreferencesSaver? importPreferencesSaver;
  final ImportTargetCatalogService? importTargetCatalogService;
  final ImportCommitService? importCommitService;

  /// P7 Application seams for the AI answer review UI.
  final AiAnswerGenerationService answerGenerationService;
  final PracticeVariantPreviewService? practiceVariantPreview;
  final AiAnswerCommitCommand answerCommitCommand;

  /// ANSWER-ENTRY-GUARD routing seam for the legacy editor AI entry.
  final AiAnswerEntryGuard answerEntryGuard;
  final ExamMutationCommand examMutationCommand;

  /// Assembled practice mutation commands for the practice surfaces.
  final PracticeCommandDependencies practiceCommands;
  final StudyActivityDependencies? studyActivity;
  final TaskCenterDependencies? taskCenter;
  final PhotoAnswerJudgementPort photoAnswerJudgement;
  final PhotoAnswerSubmissionCommand? photoAnswerSubmission;
  final PhotoAnswerHistoryQuery? photoAnswerHistory;
  final QuestionListQueryPort questionListQuery;
  final QuestionMutationPersistencePort questionMutationPersistence;
  final TypedAnswerPersistencePort typedAnswerPersistence;
  final QuestionBankMutationPersistencePort questionBankMutationPersistence;
  final FolderQueryPort folderQuery;
  final U1WorkspaceFacade u1WorkspaceFacade;
  final ConversationService conversationService;
  final AgentSettingsService agentSettingsService;
  final ProfileStudyStatsQuery profileStudyStatsQuery;
  final AgentTurnStarter startAgentTurn;
  final AgentRetrievalTurnStarter? startRetrievalTurn;
  final AgentWriteProposalService? proposalService;
  final StudyPlanDraftService? studyPlanDraftService;
  final StudyPlanCommandService? studyPlanCommandService;

  /// SPL-1-U0 focused seams (selection + Practice materialization adapter).
  final StudyPlanSelectionService? studyPlanSelectionService;
  final StudyPlanPracticeSessionLauncher? studyPlanSessionLauncher;
  final BackupRestoreCoordinator? backupRestore;
  final ContentAssetResolver? contentAssetResolver;
  final ContentAssetMaintenancePort? contentAssetMaintenance;

  final AnswerCompletionQuery? answerCompletionQuery;
  final AnswerCompletionSupplementalService? answerCompletionSupplemental;

  /// P6-ACT-1 Application seams for the ordinary-user supplemental entry.
  final SupplementalAnswerActivationService?
      supplementalAnswerActivationService;
  final SupplementalAnswerSourceAcquisitionService?
      supplementalAnswerSourceAcquisitionService;
  final SupplementalAnswerConfirmCommand? supplementalAnswerConfirmCommand;

  /// P6 SV-B original-source inspection capability for the review flow.
  final SupplementalSourceInspectionService?
      supplementalSourceInspectionService;
  final VoidCallback? onRestoreCompleted;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<ShirohaAppearance>(
      valueListenable: globalThemeNotifier,
      builder: (context, themeName, _) {
        final materialApp = MaterialApp(
          title: 'Shiroha Quiz',
          navigatorKey: globalNavigatorKey, // 核心新增：挂载全局路由引擎
          scaffoldMessengerKey: rootScaffoldMessengerKey, // 挂载全局钥匙
          debugShowCheckedModeBanner: false,
          theme: AppTheme.themeFor(themeName, Brightness.light),
          darkTheme: AppTheme.themeFor(themeName, Brightness.dark),
          themeMode: AppTheme.themeMode(themeName),
          home: MainScreen(
            profileStudyStatsQuery: profileStudyStatsQuery,
            appearanceSettings: appearanceSettingsService,
            taskCenter: taskCenter ??
                createTaskCenterDependencies(
                    manager: TaskManager.instance,
                    coordinator: importTaskCoordinator,
                    folderQuery: folderQuery,
                    commitService: importCommitService),
            homeTraining: _createHomeTrainingDependencies(),
            u1WorkspaceFacade: u1WorkspaceFacade,
            conversationService: conversationService,
            agentSettingsService: agentSettingsService,
            startAgentTurn: startAgentTurn,
            questionListQuery: questionListQuery,
            questionMutationPersistence: questionMutationPersistence,
            typedAnswerPersistence: typedAnswerPersistence,
            questionBankMutationPersistence: questionBankMutationPersistence,
            folderQuery: folderQuery,
            practiceCommands: practiceCommands,
            importCommitService: importCommitService,
            startRetrievalTurn: startRetrievalTurn,
            proposalService: proposalService,
            artifactContributions: assistantUiContributions,
            studyPlanDraftService: studyPlanDraftService,
            studyPlanCommandService: studyPlanCommandService,
            studyPlanSelectionService: studyPlanSelectionService,
            studyPlanSessionLauncher: studyPlanSessionLauncher,
            backupRestore: backupRestore,
            onRestoreCompleted: onRestoreCompleted,
          ),
        );
        final snapshotContent = snapshotImport == null
            ? materialApp
            : SnapshotImportScope(service: snapshotImport!, child: materialApp);
        final localAuthorizationContent = localAuthorization == null
            ? snapshotContent
            : LocalAuthorizationScope(
                key: ObjectKey(localAuthorization),
                service: localAuthorization!,
                child: snapshotContent);
        final generatedContent =
            generatedLocalAuthority == null || generatedQuestionService == null
                ? localAuthorizationContent
                : GeneratedQuestionDependenciesScope(
                    key: ObjectKey(generatedLocalAuthority),
                    authority: generatedLocalAuthority!,
                    service: generatedQuestionService!,
                    contributions: generatedUiContributions,
                    onCommitted: () => globalBankUpdateNotifier.value++,
                    child: localAuthorizationContent);
        final activityContent = studyActivity == null
            ? generatedContent
            : StudyActivityDependenciesScope(
                key: ObjectKey(studyActivity),
                dependencies: studyActivity!,
                child: generatedContent);
        final content = contentAssetResolver == null
            ? activityContent
            : ContentAssetResolverScope(
                resolver: contentAssetResolver!,
                child: activityContent,
              );
        final withMaintenance = contentAssetMaintenance == null
            ? content
            : ContentAssetMaintenanceScope(
                maintenance: contentAssetMaintenance!,
                child: content,
              );
        final supplementalAnswers = supplementalAnswerActivationService;
        final supplementalAcquisition =
            supplementalAnswerSourceAcquisitionService;
        final supplementalConfirm = supplementalAnswerConfirmCommand;
        final withSupplementalAnswers = (supplementalAnswers == null ||
                supplementalAcquisition == null ||
                supplementalConfirm == null)
            ? withMaintenance
            : SupplementalAnswerDependenciesScope(
                activationService: supplementalAnswers,
                sourceAcquisitionService: supplementalAcquisition,
                confirmCommand: supplementalConfirm,
                child: withMaintenance,
              );
        return AiDependenciesScope(
          engineRepository: engineRepository,
          aiConfigService: aiConfigService,
          aiService: aiService,
          importPipelineService: importPipelineService,
          importTaskCoordinator: importTaskCoordinator,
          importPreferencesLoader: importPreferencesLoader,
          importPreferencesSaver: importPreferencesSaver,
          importTargetCatalogService: importTargetCatalogService,
          answerGenerationService: answerGenerationService,
          practiceVariantPreview: practiceVariantPreview,
          answerCommitCommand: answerCommitCommand,
          answerEntryGuard: answerEntryGuard,
          examMutationCommand: examMutationCommand,
          photoAnswerJudgement: photoAnswerJudgement,
          photoAnswerSubmission: photoAnswerSubmission,
          photoAnswerHistory: photoAnswerHistory,
          child: answerCompletionQuery == null
              ? withSupplementalAnswers
              : AnswerCompletionDependenciesScope(
                  query: answerCompletionQuery!,
                  supplemental: answerCompletionSupplemental,
                  confirmCommand: supplementalAnswerConfirmCommand,
                  sourceInspectionService: supplementalSourceInspectionService,
                  generationService: answerGenerationService,
                  aiCommitCommand: answerCommitCommand,
                  child: withSupplementalAnswers),
        );
      },
    );
  }
}

/// Displays the app logo / name while the database is initialised
/// in the background. On success, replaces itself with [HomePage].
/// On failure, shows an error with a retry button.
class SplashScreen extends StatefulWidget {
  const SplashScreen({
    super.key,
    required this.u1WorkspaceFacade,
    required this.conversationService,
    required this.agentSettingsService,
    required this.profileStudyStatsQuery,
    required this.startAgentTurn,
    this.proposalService,
    this.studyPlanDraftService,
    this.studyPlanCommandService,
    this.studyPlanSelectionService,
    this.studyPlanSessionLauncher,
  });

  final U1WorkspaceFacade u1WorkspaceFacade;
  final ConversationService conversationService;
  final AgentSettingsService agentSettingsService;
  final ProfileStudyStatsQuery profileStudyStatsQuery;
  final AgentTurnStarter startAgentTurn;
  final AgentWriteProposalService? proposalService;
  final StudyPlanDraftService? studyPlanDraftService;
  final StudyPlanCommandService? studyPlanCommandService;
  final StudyPlanSelectionService? studyPlanSelectionService;
  final StudyPlanPracticeSessionLauncher? studyPlanSessionLauncher;

  @override
  State<SplashScreen> createState() => _SplashScreenState();
}

class _SplashScreenState extends State<SplashScreen> {
  String? _errorMessage;

  @override
  void initState() {
    super.initState();
    _initApp();
  }

  Future<void> _initApp() async {
    try {
      // Offload the heavy I/O to the database isolate.
      await DatabaseHelper.instance.database;
      if (!mounted) return;
      _navigateToHome();
    } catch (e) {
      if (!mounted) return;
      setState(() => _errorMessage = e.toString());
    }
  }

  void _navigateToHome() {
    Navigator.of(context).pushReplacement(
      MaterialPageRoute(
        builder: (_) => MainScreen(
          profileStudyStatsQuery: widget.profileStudyStatsQuery,
          appearanceSettings: appearanceSettingsService,
          homeTraining: _createHomeTrainingDependencies(),
          u1WorkspaceFacade: widget.u1WorkspaceFacade,
          conversationService: widget.conversationService,
          agentSettingsService: widget.agentSettingsService,
          startAgentTurn: widget.startAgentTurn,
          proposalService: widget.proposalService,
          studyPlanDraftService: widget.studyPlanDraftService,
          studyPlanCommandService: widget.studyPlanCommandService,
          studyPlanSelectionService: widget.studyPlanSelectionService,
          studyPlanSessionLauncher: widget.studyPlanSessionLauncher,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final ColorScheme colors = Theme.of(context).colorScheme;

    return Scaffold(
      backgroundColor: colors.surface,
      body: Center(
        child: _errorMessage != null ? _buildError(colors) : _buildLoading(),
      ),
    );
  }

  Widget _buildLoading() {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(
          Icons.school,
          size: 64,
          color: Theme.of(context).colorScheme.primary,
        ),
        const SizedBox(height: 24),
        Text(
          'Shiroha Quiz',
          style: Theme.of(
            context,
          ).textTheme.headlineMedium?.copyWith(fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 24),
        const CircularProgressIndicator(),
        const SizedBox(height: 12),
        Text(
          '正在准备题库...',
          style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
        ),
      ],
    );
  }

  Widget _buildError(ColorScheme colors) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 32),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.error_outline, size: 48, color: colors.error),
          const SizedBox(height: 16),
          Text(
            '初始化失败',
            style: Theme.of(
              context,
            ).textTheme.titleMedium?.copyWith(color: colors.error),
          ),
          const SizedBox(height: 8),
          Text(
            _errorMessage!,
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.bodySmall,
          ),
          const SizedBox(height: 24),
          FilledButton.icon(
            onPressed: () {
              setState(() => _errorMessage = null);
              _initApp();
            },
            icon: const Icon(Icons.refresh),
            label: const Text('重试'),
          ),
        ],
      ),
    );
  }
}
