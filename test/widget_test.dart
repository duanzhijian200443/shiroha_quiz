// This is a basic Flutter widget test.
//
// To perform an interaction with a widget in your test, use the WidgetTester
// utility in the flutter_test package. For example, you can send tap and scroll
// gestures. You can also use WidgetTester to find child widgets in the widget
// tree, read text, and verify that the values of widget properties are correct.

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:shiroha_quiz/ui/widgets/shiroha_icons.dart';

import 'package:shiroha_quiz/application/agent/agent_config.dart';
import 'package:shiroha_quiz/application/agent/agent_config_service.dart';
import 'package:shiroha_quiz/application/profile/profile_study_stats_query.dart';
import 'package:shiroha_quiz/application/agent/agent_turn.dart';
import 'package:shiroha_quiz/application/ai_config/ai_config_service.dart';
import 'package:shiroha_quiz/application/answers/ai_answer_commit_command.dart';
import 'package:shiroha_quiz/application/answers/ai_answer_entry_guard.dart';
import 'package:shiroha_quiz/application/answers/ai_answer_generation.dart';
import 'package:shiroha_quiz/application/answers/ai_answer_provider.dart';
import 'package:shiroha_quiz/application/content/content_asset_authority.dart';
import 'package:shiroha_quiz/application/exam/exam_mutation_command.dart';
import 'package:shiroha_quiz/application/file_library/file_library_ports.dart';
import 'package:shiroha_quiz/application/conversations/conversation_repository.dart';
import 'package:shiroha_quiz/application/conversations/conversation_service.dart';
import 'package:shiroha_quiz/application/file_library/library_folder_repository.dart';
import 'package:shiroha_quiz/application/file_library/library_folder_service.dart';
import 'package:shiroha_quiz/application/projects/project_repository.dart';
import 'package:shiroha_quiz/application/projects/project_service.dart';
import 'package:shiroha_quiz/application/practice/practice_session_mutation_command.dart';
import 'package:shiroha_quiz/application/practice/record_answer_attempt_command.dart';
import 'package:shiroha_quiz/application/questions/question_mutation_command.dart';
import 'package:shiroha_quiz/application/questions/question_presentation_read.dart';
import 'package:shiroha_quiz/application/questions/question_write_mutation_command.dart';
import 'package:shiroha_quiz/application/study_query/study_query_dtos.dart';
import 'package:shiroha_quiz/application/study_query/study_query_ports.dart';
import 'package:shiroha_quiz/application/study_query/study_query_service.dart';
import 'package:shiroha_quiz/application/safe_write/agent_write_persistence.dart';
import 'package:shiroha_quiz/application/safe_write/agent_write_proposal_service.dart';
import 'package:shiroha_quiz/application/u1_workspace/u1_workspace_dtos.dart';
import 'package:shiroha_quiz/application/u1_workspace/u1_workspace_facade.dart';
import 'package:shiroha_quiz/core/database/database_helper.dart';
import 'package:shiroha_quiz/core/review_engine_service.dart';
import 'package:shiroha_quiz/data/repositories/ai_engine_repository.dart';
import 'package:shiroha_quiz/data/repositories/answer_attempt_repository.dart';
import 'package:shiroha_quiz/data/repositories/question_repository.dart';
import 'package:shiroha_quiz/data/persistence/question_v2_persistence_mapper.dart';
import 'package:shiroha_quiz/domain/answers/answer_candidate.dart';
import 'package:shiroha_quiz/domain/assets/asset_ref.dart';
import 'package:shiroha_quiz/domain/assets/sourced_asset_ref.dart';
import 'package:shiroha_quiz/domain/content/content_node.dart';
import 'package:shiroha_quiz/domain/content/rich_content.dart';
import 'package:shiroha_quiz/domain/question/question_draft_v2.dart';
import 'package:shiroha_quiz/domain/source/source_ref.dart';
import 'package:shiroha_quiz/services/file_library/managed_content_asset_store.dart';

import 'support/memory_engine_credential_store.dart';
import 'support/theme_visual_evidence.dart';
import 'package:shiroha_quiz/domain/assets/library_file.dart';
import 'package:shiroha_quiz/domain/assets/library_folder.dart';
import 'package:shiroha_quiz/domain/conversations/conversation.dart';
import 'package:shiroha_quiz/domain/conversations/conversation_message.dart';
import 'package:shiroha_quiz/domain/projects/project.dart';
import 'package:shiroha_quiz/main.dart';
import 'package:shiroha_quiz/services/ai_service.dart';
import 'package:shiroha_quiz/services/import_pipeline/import_pipeline_service.dart';
import 'package:shiroha_quiz/services/import_pipeline/import_task_coordinator.dart';
import 'package:shiroha_quiz/services/import_pipeline/ocr_request_scheduler.dart';
import 'package:shiroha_quiz/services/practice/photo_answer_judgement_adapter.dart';
import 'package:shiroha_quiz/services/task_manager.dart';
import 'package:shiroha_quiz/ui/dependencies/ai_dependencies_scope.dart';
import 'package:shiroha_quiz/ui/dependencies/practice_command_dependencies.dart';
import 'package:shiroha_quiz/ui/pages/main_screen.dart';
import 'package:shiroha_quiz/ui/pages/typed_answer_repair_screen.dart';
import 'package:shiroha_quiz/ui/pages/wrong_book_page.dart';
import 'package:shiroha_quiz/ui/widgets/persisted_question_card.dart';
import 'package:shiroha_quiz/ui/pages/home_page.dart';
import 'package:shiroha_quiz/ui/pages/agent_settings_screen.dart';
import 'package:shiroha_quiz/ui/pages/ai_settings_screen.dart';
import 'package:shiroha_quiz/ui/theme/app_theme.dart';
import 'package:shiroha_quiz/ui/theme/shiroha_theme_tokens.dart';

import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/in_memory_agent_profiles.dart';
import 'support/in_memory_recent_library_files.dart';

final class _EmptyFiles extends Fake with InMemoryRecentLibraryFiles {
  @override
  Future<List<LibraryFile>> readFixtureFiles() async => const <LibraryFile>[];
}

final class _EmptyIngestion extends Fake implements FileIngestionPort {}

final class _EmptyFolders extends Fake implements LibraryFolderRepositoryPort {
  @override
  Future<List<LibraryFolder>> listFolders() async => const <LibraryFolder>[];

  @override
  Future<List<LibraryFile>> listUnclassifiedFiles() async =>
      const <LibraryFile>[];
}

final class _EmptyProjects extends Fake implements ProjectRepository {
  @override
  Future<List<Project>> listProjects() async => const <Project>[];
  @override
  Future<List<ProjectWithCounts>> listProjectsWithCounts(
          {String? linkedFileId}) async =>
      const [];
}

final class _EmptyQuestions extends Fake implements StudyQuestionQueryPort {
  @override
  Future<StudyPage<QuestionBankSummary>> listStudyQuestionBanks({
    required int nowUnixSeconds,
    required int limit,
    String? afterBankName,
  }) async =>
      const StudyPage<QuestionBankSummary>(
        items: <QuestionBankSummary>[],
        hasMore: false,
      );

  @override
  Future<StudyQuestionRead?> getStudyQuestionDetail(
    String questionId, {
    required int nowUnixSeconds,
  }) async =>
      null;
}

/// Fail-closed P7 provider: the navigation smoke never invokes AI, so any
/// accidental call must fail loudly instead of hitting a live provider.
final class _FailClosedAiProvider extends Fake implements AiAnswerProviderPort {
  @override
  Future<AiAnswerProviderResult> generateAnswer(
    AiAnswerProviderRequest request,
  ) {
    throw UnimplementedError();
  }
}

/// Fail-closed P7 commit persistence: never reached by the smoke test.
final class _FailClosedCommitPort implements AiAnswerCommitPersistencePort {
  @override
  Future<void> commitAnswer(AnswerCandidate candidate) {
    throw UnimplementedError();
  }
}

final class _EmptyMetrics extends Fake implements StudyMetricsQueryPort {}

final class _EmptyConversations extends Fake
    implements ConversationRepositoryPort {
  @override
  Future<ConversationThreadSlice> createWithFirstMessage({
    required Conversation conversation,
    required ConversationMessage firstMessage,
    required List<String> fileIds,
    required DateTime attachedAt,
  }) async =>
      ConversationThreadSlice(
        conversation: conversation,
        messages: <ConversationMessage>[firstMessage],
        files: const <ConversationFileRef>[],
        hasMoreBefore: false,
        nextBeforeSequence: null,
      );

  @override
  Future<List<ConversationFileRef>> listAttachableFiles(
          {required int limit}) async =>
      const <ConversationFileRef>[];

  @override
  Future<List<Conversation>> listRecentConversations(
          {required int limit}) async =>
      const <Conversation>[];
}

final class _EmptyAgentConfigStore implements AgentConfigStorePort {
  @override
  Future<String?> readAgentConfig() async => null;

  @override
  Future<void> writeAgentConfig(String encodedConfig) async {}
}

final class _EmptyAgentProfiles implements AgentProfileCatalogPort {
  @override
  Future<List<AgentProfileSummary>> listMainProfiles() async => const [];
}

final class _ConfiguredAgentConfigStore implements AgentConfigStorePort {
  String? encoded = const AgentConfigCodec().encode(
    AgentConfig(
      providerKind: AgentProviderKind.deepSeekResponses,
      mainProfileId: 'profile-test',
    ),
  );

  @override
  Future<String?> readAgentConfig() async => encoded;

  @override
  Future<void> writeAgentConfig(String encodedConfig) async {
    encoded = encodedConfig;
  }
}

final class _ConfiguredAgentProfiles with InMemoryAgentProfiles {
  @override
  List<AgentProfileSummary> get profiles => <AgentProfileSummary>[
        AgentProfileSummary(
          profileId: 'profile-test',
          displayName: 'Test model',
          modelName: 'deepseek-v4-flash',
        ),
      ];
}

final class _EmptyExamMutationPersistence extends Fake
    implements ExamMutationPersistencePort {}

final class _EmptyWritePersistence implements AgentWritePersistencePort {
  @override
  Future<AgentWriteAdmissionResult> admitStagingTarget(
    AgentWriteAdmissionRequest request,
  ) async =>
      const AgentWriteAdmissionDenied();

  @override
  Future<void> commitApproved(AgentWriteCommitRequest request) async {}
}

AgentTurnSession _unusedAgentTurn({
  required String conversationId,
  required String userMessageId,
}) =>
    AgentTurnSession(
      events: const Stream<AgentTurnEvent>.empty(),
      result: Future<AgentTurnResult>.value(
        const AgentTurnFailed(AgentTurnFailure.internalError),
      ),
      cancel: () {},
    );

final class _PendingAgentTurn {
  final StreamController<AgentTurnEvent> events =
      StreamController<AgentTurnEvent>.broadcast();
  final Completer<AgentTurnResult> result = Completer<AgentTurnResult>();
  bool cancelled = false;
  int starts = 0;

  late final AgentTurnSession session = AgentTurnSession(
    events: events.stream,
    result: result.future,
    cancel: _cancel,
  );

  AgentTurnSession start({
    required String conversationId,
    required String userMessageId,
  }) {
    starts++;
    return session;
  }

  void complete() {
    if (result.isCompleted) return;
    result.complete(
      const AgentTurnFailed(AgentTurnFailure.temporarilyUnavailable),
    );
    unawaited(events.close());
  }

  void _cancel() {
    cancelled = true;
    complete();
  }
}

ConversationService _emptyConversationService({
  ConversationRepositoryPort? repository,
}) =>
    ConversationService(
      repository: repository ?? _EmptyConversations(),
      conversationIdFactory: () => 'conversation-empty',
      messageIdFactory: () => 'message-empty',
      clock: () => DateTime.fromMillisecondsSinceEpoch(1, isUtc: true),
    );

U1WorkspaceFacade _emptyWorkspaceFacade() {
  return U1WorkspaceFacade(
    projectService: ProjectService(repository: _EmptyProjects()),
    fileRepository: _EmptyFiles(),
    fileIngestion: _EmptyIngestion(),
    folderService: LibraryFolderService(
      repository: _EmptyFolders(),
      folderIdFactory: () => 'folder-empty',
    ),
    studyQueryService: StudyQueryService(
      questionQuery: _EmptyQuestions(),
      metricsQuery: _EmptyMetrics(),
    ),
    mcpProjection: McpWorkspaceProjection(
      state: McpCapabilityState.configuredAvailable,
      transport: McpTransport.localStdio,
      permission: McpPermission.readOnly,
      toolNames: const <String>[],
    ),
  );
}

void main() {
  setUpAll(loadThemeEvidenceFonts);
  setUpAll(() {
    // Initialize sqflite ffi for desktop/testing
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  for (final appearance in [
    ShirohaAppearance.light,
    ShirohaAppearance.dark,
    ShirohaAppearance.colorful,
    ShirohaAppearance.paperLight,
    ShirohaAppearance.paperLight.copyWith(mode: ShirohaDisplayMode.dark)
  ]) {
    for (final window in [const Size(390, 1000), const Size(1200, 900)]) {
      testWidgets(
          'assistant reference colors $appearance width=${window.width}',
          (tester) async {
        final previousFactory = databaseFactory;
        final visualKey = GlobalKey();
        await tester.runAsync(() async {
          databaseFactory = databaseFactoryFfiNoIsolate;
          await DatabaseHelper.resetRuntimeProfileForTesting();
          DatabaseHelper.configureRuntimeProfile(
              DatabaseRuntimeProfile.isolatedSmokeInMemory);
          await DatabaseHelper.instance.database;
        });
        globalThemeNotifier.value = appearance;
        addTearDown(() async {
          globalThemeNotifier.value = ShirohaAppearance.light;
          await DatabaseHelper.resetRuntimeProfileForTesting();
          databaseFactory = previousFactory;
        });
        await pumpApp(tester, window, visualBoundaryKey: visualKey);
        final nav = find.byType(BottomNavigationBar);
        await tester.tap(find.descendant(of: nav, matching: find.text('助手')));
        await drainBackgroundWork(tester);
        final tokens = AppTheme.themeFor(
                appearance,
                appearance.mode == ShirohaDisplayMode.dark
                    ? Brightness.dark
                    : Brightness.light)
            .extension<ShirohaThemeTokens>()!;
        final send = tester
            .widget<IconButton>(find.byKey(const ValueKey('u1-ux0-send')));
        expect(send.style!.backgroundColor!.resolve({}),
            tokens.assistantActionBackground);
        expect(
            send.style!.foregroundColor!.resolve({}), tokens.assistantOnAction);
        expect(send.style!.foregroundColor!.resolve({WidgetState.disabled}),
            tokens.disabledForeground);
        await captureThemeEvidence(tester, visualKey,
            'assistant-page-$appearance-${window.width.toInt()}');
        if (window.width < 900) {
          await tester.tap(find.byKey(const ValueKey('u1-ux0-open-drawer')));
          await tester.pumpAndSettle();
        }
        await captureThemeEvidence(tester, visualKey,
            'assistant-sidebar-$appearance-${window.width.toInt()}');
        expect(find.byKey(const ValueKey('u1-ux01-new-conversation')),
            findsOneWidget);
        final newConversation = tester.widget<FilledButton>(
            find.byKey(const ValueKey('u1-ux01-new-conversation')));
        expect(newConversation.style!.backgroundColor!.resolve({}),
            tokens.assistantActionBackground);
        expect(newConversation.style!.foregroundColor!.resolve({}),
            tokens.assistantOnAction);
        if (window.width < 900) {
          final drawerScaffold = tester
              .widgetList<Scaffold>(find.byType(Scaffold))
              .singleWhere((scaffold) => scaffold.drawer != null);
          expect(drawerScaffold.drawerScrimColor, tokens.assistantDrawerScrim);
          await tester.tap(find.byTooltip('关闭菜单'));
          await tester.pumpAndSettle();
          expect(find.byKey(const ValueKey('u1-ux01-new-conversation')),
              findsNothing);
        }
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox());
        await drainBackgroundWork(tester);
      });
    }
    testWidgets('three appearance navigation colors: $appearance',
        (tester) async {
      final previousFactory = databaseFactory;
      final visualKey = GlobalKey();
      await tester.runAsync(() async {
        databaseFactory = databaseFactoryFfiNoIsolate;
        await DatabaseHelper.resetRuntimeProfileForTesting();
        DatabaseHelper.configureRuntimeProfile(
            DatabaseRuntimeProfile.isolatedSmokeInMemory);
        await DatabaseHelper.instance.database;
      });
      globalThemeNotifier.value = appearance;
      addTearDown(() async {
        globalThemeNotifier.value = ShirohaAppearance.light;
        await DatabaseHelper.resetRuntimeProfileForTesting();
        databaseFactory = previousFactory;
      });
      await pumpApp(tester, const Size(390, 1200),
          visualBoundaryKey: visualKey);
      await pumpUntilFound(tester, find.byType(BottomNavigationBar));
      for (var index = 0; index < 3; index++) {
        final navFinder = find.byType(BottomNavigationBar);
        final nav = tester.widget<BottomNavigationBar>(navFinder);
        expect(nav.items.map((item) => item.label), ['今日', '助手', '我的']);
        final expected = AppTheme.themeFor(
            appearance,
            appearance.mode == ShirohaDisplayMode.dark
                ? Brightness.dark
                : Brightness.light);
        expect(nav.selectedItemColor, expected.colorScheme.primary);
        expect(nav.unselectedItemColor, expected.colorScheme.onSurfaceVariant);
        expect(
            Theme.of(tester.element(navFinder))
                .extension<ShirohaThemeTokens>()!
                .appearance
                .name,
            appearance.name);
        await tester.tap(find.descendant(
            of: navFinder, matching: find.text(['今日', '助手', '我的'][index])));
        await tester.pump();
        final key = ValueKey(
            'main-nav-selected-${['home', 'assistant', 'profile'][index]}');
        final selected = find.byKey(key);
        if (index == 1) {
          final icon = tester.widget<ShirohaIcon>(find.descendant(
              of: selected, matching: find.byType(ShirohaIcon)));
          expect(icon.glyph, ShirohaGlyph.assistant);
          expect(icon.color, expected.colorScheme.onPrimaryContainer);
        } else {
          final iconFinder = index == 0
              ? selected
              : find.descendant(of: selected, matching: find.byType(Icon));
          expect(
              tester.widget<Icon>(iconFinder).color,
              index == 0
                  ? expected.colorScheme.primary
                  : expected.colorScheme.onPrimaryContainer);
        }
        if (index == 1) {
          await captureThemeEvidence(
              tester, visualKey, 'assistant-$appearance');
        } else if (index == 2) {
          await captureThemeEvidence(
              tester, visualKey, 'navigation-$appearance');
        }
      }
      await tester.pumpWidget(const SizedBox());
      await drainBackgroundWork(tester);
      expect(tester.takeException(), isNull);
    });
  }

  for (final style in [ShirohaThemeStyle.paper, ShirohaThemeStyle.grayscale]) {
    testWidgets(
        '$style system mode responds to platform brightness in the real app',
        (tester) async {
      final previousFactory = databaseFactory;
      await tester.runAsync(() async {
        databaseFactory = databaseFactoryFfiNoIsolate;
        await DatabaseHelper.resetRuntimeProfileForTesting();
        DatabaseHelper.configureRuntimeProfile(
            DatabaseRuntimeProfile.isolatedSmokeInMemory);
        await DatabaseHelper.instance.database;
      });
      final preference =
          ShirohaAppearance(style: style, mode: ShirohaDisplayMode.system);
      globalThemeNotifier.value = preference;
      tester.platformDispatcher.platformBrightnessTestValue = Brightness.light;
      addTearDown(() async {
        tester.platformDispatcher.clearPlatformBrightnessTestValue();
        globalThemeNotifier.value = ShirohaAppearance.light;
        await DatabaseHelper.resetRuntimeProfileForTesting();
        databaseFactory = previousFactory;
      });
      await pumpApp(tester, const Size(390, 1200));
      for (final brightness in [
        Brightness.light,
        Brightness.dark,
        Brightness.light
      ]) {
        tester.platformDispatcher.platformBrightnessTestValue = brightness;
        await tester.pumpAndSettle();
        final theme =
            Theme.of(tester.element(find.byType(BottomNavigationBar)));
        expect(theme.brightness, brightness);
        expect(theme.extension<ShirohaThemeTokens>()!.style, style);
        expect(theme.extension<ShirohaThemeTokens>()!.brightness, brightness);
        expect(globalThemeNotifier.value, preference);
      }
      // An explicit mode ignores further operating-system changes.
      globalThemeNotifier.value =
          preference.copyWith(mode: ShirohaDisplayMode.light);
      tester.platformDispatcher.platformBrightnessTestValue = Brightness.dark;
      await tester.pumpAndSettle();
      expect(
          Theme.of(tester.element(find.byType(BottomNavigationBar))).brightness,
          Brightness.light);
      await tester.pumpWidget(const SizedBox());
      await drainBackgroundWork(tester);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets(
      'returning to Profile reloads committed reviews without counting twice',
      (tester) async {
    final previousFactory = databaseFactory;
    await tester.runAsync(() async {
      databaseFactory = databaseFactoryFfiNoIsolate;
      await DatabaseHelper.resetRuntimeProfileForTesting();
      DatabaseHelper.configureRuntimeProfile(
          DatabaseRuntimeProfile.isolatedSmokeInMemory);
      final db = await DatabaseHelper.instance.database;
      for (var i = 0; i < 7; i++) {
        final questionId = 'profile$i';
        await db.insert('questions', {
          'id': questionId,
          'type': 3,
          'content': 'Practice question $i',
          'standard_answer': 'Answer',
          'created_at': 0,
        });
        await db.insert('review_states', {'question_id': questionId});
      }
    });
    addTearDown(() async {
      await DatabaseHelper.resetRuntimeProfileForTesting();
      databaseFactory = previousFactory;
    });

    await pumpApp(tester, const Size(800, 1200));
    Finder tab(String label) => find.descendant(
        of: find.byType(BottomNavigationBar), matching: find.text(label));
    final empty = find.text('累计完成 0 题 · 学习 0 天');
    final updated = find.text('累计完成 7 题 · 学习 2 天');
    await tester.tap(tab('我的'));
    await pumpUntilFound(tester, empty);
    await tester.tap(tab('今日'));
    await tester.pump();

    await tester.runAsync(() async {
      final db = await DatabaseHelper.instance.database;
      expect(await db.query('review_states'), hasLength(7));
      final reviews = ReviewEngineService();
      final beforeMidnight = DateTime(2026, 8, 30, 23, 59, 57);
      for (var i = 0; i < 7; i++) {
        // Repeat the first question before midnight and again the next day.
        final questionId = i == 2 || i == 6 ? 'profile0' : 'profile$i';
        await reviews.submitReview(questionId, 3);
        // Pin synthetic logs around local midnight for both SQLite runtimes.
        final reviewedAt = beforeMidnight.add(Duration(seconds: i));
        await db.update(
          'review_logs',
          {'review_time': reviewedAt.millisecondsSinceEpoch ~/ 1000},
          where: 'rowid = (SELECT MAX(rowid) FROM review_logs)',
        );
      }
      expect(await db.query('review_logs'), hasLength(7));
      await db.insert('review_logs', {
        'id': 'invalid-time',
        'question_id': 'profile0',
        'grade': 3,
        'review_time': 253402300800, // Beyond SQLite's last valid year.
        'duration_ms': 0,
      });
      final probe =
          await db.rawQuery("SELECT date(0, 'unixepoch', 'localtime') AS day");
      debugPrint(
          'Profile fixture: SQLite localtime available = ${probe.single['day'] != null}');
      final persisted = await QuestionRepository.instance.getHeatmapData();
      expect(persisted, {DateTime(2026, 8, 30): 3, DateTime(2026, 8, 31): 4});
    });

    for (var visit = 0; visit < 2; visit++) {
      await tester.tap(tab('我的'));
      await pumpUntilFound(tester, find.textContaining('累计完成'));
      expect(
        tester
            .widget<BottomNavigationBar>(find.byType(BottomNavigationBar))
            .currentIndex,
        2,
      );
      expect(updated, findsOneWidget);
      expect(empty, findsNothing);
      await tester.tap(tab('今日'));
      await tester.pump();
    }
    await tester.pumpWidget(const SizedBox());
    await drainBackgroundWork(tester);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Splash forwards its Profile query to the new main route',
      (tester) async {
    final previousFactory = databaseFactory;
    await tester.runAsync(() async {
      databaseFactory = databaseFactoryFfiNoIsolate;
      await DatabaseHelper.resetRuntimeProfileForTesting();
      DatabaseHelper.configureRuntimeProfile(
          DatabaseRuntimeProfile.isolatedSmokeInMemory);
      await DatabaseHelper.instance.database;
    });
    addTearDown(() async {
      await DatabaseHelper.resetRuntimeProfileForTesting();
      databaseFactory = previousFactory;
    });

    await pumpApp(tester, const Size(800, 1200));
    final app = tester.widget<ShirohaQuizApp>(find.byType(ShirohaQuizApp));
    final query = ProfileStudyStatsQuery(() async => {DateTime(2000): 11});
    final navigator = Navigator.of(tester.element(find.byType(MainScreen)));
    unawaited(navigator.pushReplacement<void, void>(MaterialPageRoute(
      builder: (_) => SplashScreen(
        u1WorkspaceFacade: app.u1WorkspaceFacade,
        conversationService: app.conversationService,
        agentSettingsService: app.agentSettingsService,
        startAgentTurn: app.startAgentTurn,
        profileStudyStatsQuery: query,
      ),
    )));
    await pumpUntilFound(
        tester,
        find.byWidgetPredicate((widget) =>
            widget is MainScreen &&
            identical(widget.profileStudyStatsQuery, query)));
    await tester.pumpAndSettle();
    await tester.tap(find.descendant(
        of: find.byType(BottomNavigationBar), matching: find.text('我的')));
    await pumpUntilFound(tester, find.text('累计完成 11 题 · 学习 1 天'));
    await tester.pumpWidget(const SizedBox());
    await drainBackgroundWork(tester);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'App exposes the canonical Assistant navigation and selected state',
      (WidgetTester tester) async {
    // A tall viewport materializes the whole Profile ListView so the key
    // settings rows are built without scrolling.
    await pumpApp(tester, const Size(800, 2000));

    // Verify that MainScreen is shown initially.
    expect(find.byType(MainScreen), findsOneWidget);
    final home = tester.widget<HomePage>(find.byType(HomePage));
    expect(home.taskCenter, isNotNull);
    expect(identical(home.taskCenter!.query, home.taskCenter!.command), isTrue);
    expect(
        identical(
            home.taskCenter!.command, home.taskCenter!.selectedSourceRetry),
        isTrue);
    expect(home.homeTraining, isNotNull);
    expect(home.todayContextQuery, isNull);
    expect(
        identical(home.homeTraining!.contentQuery, home.homeTraining!.command),
        isTrue);
    expect(
        identical(
            home.homeTraining!.configurationQuery, home.homeTraining!.command),
        isTrue);
    expect(
        find.descendant(
            of: find.byType(BottomNavigationBar), matching: find.text('今日')),
        findsOneWidget);
    expect(find.text('助手'), findsOneWidget);
    expect(find.text('我的'), findsOneWidget);

    // Final primary navigation is exactly 今日 | 助手 | 我的: the top-level
    // 模考 destination is retired from primary navigation.
    expect(find.text('模考'), findsNothing);
    final navLabels = tester
        .widget<BottomNavigationBar>(find.byType(BottomNavigationBar))
        .items
        .map((item) => item.label)
        .toList();
    expect(navLabels, <String>['今日', '助手', '我的']);
    expect(
      tester
          .widget<BottomNavigationBar>(find.byType(BottomNavigationBar))
          .selectedItemColor,
      const Color(0xFF545864),
    );

    await tester.tap(find.text('助手'));
    await tester.pump();

    expect(
      tester
          .widget<BottomNavigationBar>(find.byType(BottomNavigationBar))
          .currentIndex,
      1,
    );
    expect(
      find.byKey(const ValueKey<String>('u1-ux0-assistant-shell')),
      findsOneWidget,
    );

    await tester.tap(find.text('我的'));
    await tester.pump();

    expect(
      tester
          .widget<BottomNavigationBar>(find.byType(BottomNavigationBar))
          .currentIndex,
      2,
    );
    final selectedProfileIcon = tester.widget<Container>(
      find.byKey(const ValueKey<String>('main-nav-selected-profile')),
    );
    final decoration = selectedProfileIcon.decoration! as BoxDecoration;
    final selectedTheme = Theme.of(tester.element(
      find.byKey(const ValueKey<String>('main-nav-selected-profile')),
    ));
    expect(decoration.color, selectedTheme.colorScheme.primaryContainer);
    expect(decoration.borderRadius, BorderRadius.circular(12));

    // Profile key settings entries remain reachable after the 3-tab
    // migration.
    await pumpUntilFound(
      tester,
      find.byKey(const ValueKey<String>('profile-ai-service-row')),
    );
    expect(
      find.byKey(const ValueKey<String>('profile-ai-service-row')),
      findsOneWidget,
    );

    // Profile routes remain navigable without touching provider/config/
    // network: open each settings screen and return.
    final aiServiceRow =
        find.byKey(const ValueKey<String>('profile-ai-service-row'));
    await tester.tap(aiServiceRow);
    await pumpUntilFound(tester, find.byType(AiSettingsScreen));
    expect(find.byType(AiSettingsScreen), findsOneWidget);
    await tester.tap(
      find.byKey(const ValueKey<String>('ai-service-agent-settings-row')),
    );
    await pumpUntilFound(tester, find.byType(AgentSettingsScreen));
    expect(find.byType(AgentSettingsScreen), findsOneWidget);
    await tester.pumpAndSettle();
    await tester.pageBack();
    await tester.pump();
    await pumpUntilFound(tester, find.byType(AiSettingsScreen));
    await tester.pumpAndSettle();
    await tester.pageBack();
    await tester.pump();

    expect(tester.takeException(), isNull);
    await drainBackgroundWork(tester);
  });

  testWidgets(
    'Today handoff selects conversation, consumes prefill, and never auto-sends',
    (WidgetTester tester) async {
      await pumpApp(tester, const Size(1024, 1200));

      await pumpUntilFound(
        tester,
        find.byKey(const ValueKey<String>('home-training-card')),
      );
      await tester.tap(
        find.descendant(
          of: find.byType(BottomNavigationBar),
          matching: find.text('助手'),
        ),
      );
      await pumpUntilFound(
        tester,
        find.byKey(const ValueKey<String>('u1-ux01-open-file-library')),
      );
      await tester.tap(
        find.byKey(const ValueKey<String>('u1-ux01-open-file-library')),
      );
      await tester.pump();
      await tester.tap(
        find.descendant(
          of: find.byType(BottomNavigationBar),
          matching: find.text('今日'),
        ),
      );
      await pumpUntilFound(
        tester,
        find.byKey(const ValueKey<String>('home-training-card')),
      );
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey<String>('home-ask-assistant')),
        300,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(
        find.byKey(const ValueKey<String>('home-ask-assistant')),
      );
      await pumpUntilFound(
        tester,
        find.byKey(const ValueKey<String>('u1-ux0-composer')),
      );

      expect(
        tester
            .widget<BottomNavigationBar>(find.byType(BottomNavigationBar))
            .currentIndex,
        1,
      );
      final composer = tester.widget<TextField>(
        find.byKey(const ValueKey<String>('u1-ux0-composer')),
      );
      expect(composer.controller!.text, '请根据我的学习情况，帮我制定并预览学习计划。');
      expect(
        find.byKey(const ValueKey<String>('u1-ux0-send')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('a0-agent-cancel')),
        findsNothing,
      );

      await tester.enterText(
        find.byKey(const ValueKey<String>('u1-ux0-composer')),
        '保留中的草稿',
      );
      await tester.tap(
        find.descendant(
          of: find.byType(BottomNavigationBar),
          matching: find.text('今日'),
        ),
      );
      await pumpUntilFound(
        tester,
        find.byKey(const ValueKey<String>('home-training-card')),
      );
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey<String>('home-ask-assistant')),
        300,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(
        find.byKey(const ValueKey<String>('home-ask-assistant')),
      );
      await pumpUntilFound(
        tester,
        find.byKey(const ValueKey<String>('u1-ux0-composer')),
      );
      expect(
        tester
            .widget<TextField>(
              find.byKey(const ValueKey<String>('u1-ux0-composer')),
            )
            .controller!
            .text,
        '保留中的草稿',
      );

      tester
          .widget<TextField>(
            find.byKey(const ValueKey<String>('u1-ux0-composer')),
          )
          .controller!
          .clear();
      await tester.pump();
      await tester.tap(
        find.byKey(const ValueKey<String>('u1-ux01-open-file-library')),
      );
      await tester.pump();
      await tester.tap(
        find.byKey(const ValueKey<String>('u1-ux01-new-conversation')),
      );
      await pumpUntilFound(
        tester,
        find.byKey(const ValueKey<String>('u1-ux0-composer')),
      );
      expect(
        tester
            .widget<TextField>(
              find.byKey(const ValueKey<String>('u1-ux0-composer')),
            )
            .controller!
            .text,
        isEmpty,
      );

      expect(tester.takeException(), isNull);
      await drainBackgroundWork(tester);
    },
  );

  testWidgets('Today handoff preserves an active Agent turn', (
    WidgetTester tester,
  ) async {
    final turn = _PendingAgentTurn();
    addTearDown(turn.complete);
    await pumpApp(
      tester,
      const Size(1024, 1200),
      conversationService: _emptyConversationService(),
      agentSettingsService: AgentSettingsService(
        configStore: _ConfiguredAgentConfigStore(),
        profileCatalog: _ConfiguredAgentProfiles(),
      ),
      startAgentTurn: turn.start,
    );

    await pumpUntilFound(
      tester,
      find.byKey(const ValueKey<String>('home-training-card')),
    );
    await tester.tap(
      find.descendant(
        of: find.byType(BottomNavigationBar),
        matching: find.text('助手'),
      ),
    );
    await pumpUntilFound(
      tester,
      find.byKey(const ValueKey<String>('u1-ux0-composer')),
    );
    await tester.enterText(
      find.byKey(const ValueKey<String>('u1-ux0-composer')),
      '保持当前生成',
    );
    await tester.tap(find.byKey(const ValueKey<String>('u1-ux0-send')));
    await tester.pump();
    await tester.pump();
    expect(turn.starts, 1);
    expect(
      find.byKey(const ValueKey<String>('a0-agent-cancel')),
      findsOneWidget,
    );

    await tester.tap(
      find.descendant(
        of: find.byType(BottomNavigationBar),
        matching: find.text('今日'),
      ),
    );
    await pumpUntilFound(
      tester,
      find.byKey(const ValueKey<String>('home-training-card')),
    );
    expect(turn.cancelled, isFalse);
    await tester.scrollUntilVisible(
      find.byKey(const ValueKey<String>('home-ask-assistant')),
      300,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(find.byKey(const ValueKey<String>('home-ask-assistant')));
    await pumpUntilFound(
      tester,
      find.byKey(const ValueKey<String>('a0-agent-cancel')),
    );

    expect(turn.cancelled, isFalse);
    expect(
      tester
          .widget<BottomNavigationBar>(find.byType(BottomNavigationBar))
          .currentIndex,
      1,
    );
    expect(tester.takeException(), isNull);

    turn.complete();
    await tester.pump();
    await drainBackgroundWork(tester);
  });

  testWidgets('mobile Assistant drawer and edge gesture stay tab-scoped', (
    WidgetTester tester,
  ) async {
    await pumpApp(tester, const Size(360, 720));
    await pumpUntilFound(
      tester,
      find.byKey(const ValueKey<String>('home-training-card')),
    );
    await tester.tap(
      find.descendant(
        of: find.byType(BottomNavigationBar),
        matching: find.text('助手'),
      ),
    );
    await pumpUntilFound(
      tester,
      find.byKey(const ValueKey<String>('u1-ux0-open-drawer')),
    );
    await tester.dragFrom(
      const Offset(1, 300),
      const Offset(300, 0),
    );
    await tester.pump(const Duration(milliseconds: 500));

    final drawerScaffold = find
        .ancestor(of: find.byType(Drawer), matching: find.byType(Scaffold))
        .first;
    final navigationScaffold = find
        .ancestor(
          of: find.byType(BottomNavigationBar),
          matching: find.byType(Scaffold),
        )
        .first;
    expect(tester.element(drawerScaffold),
        same(tester.element(navigationScaffold)));
    final navigationScaffoldState =
        tester.state<ScaffoldState>(navigationScaffold);
    expect(navigationScaffoldState.isDrawerOpen, isTrue);

    navigationScaffoldState.closeDrawer();
    await tester.pump(const Duration(milliseconds: 500));
    expect(navigationScaffoldState.isDrawerOpen, isFalse);
    tester
        .widget<BottomNavigationBar>(find.byType(BottomNavigationBar))
        .onTap!(0);
    await tester.pump(const Duration(milliseconds: 500));
    await pumpUntilFound(
      tester,
      find.byKey(const ValueKey<String>('home-training-card')),
    );
    expect(navigationScaffoldState.isDrawerOpen, isFalse);
    await tester.dragFrom(
      const Offset(1, 300),
      const Offset(300, 0),
    );
    await tester.pump(const Duration(milliseconds: 500));
    expect(navigationScaffoldState.isDrawerOpen, isFalse);

    tester
        .widget<BottomNavigationBar>(find.byType(BottomNavigationBar))
        .onTap!(1);
    await tester.pump();
    await tester.dragFrom(
      const Offset(1, 300),
      const Offset(300, 0),
    );
    await tester.pump(const Duration(milliseconds: 500));
    expect(navigationScaffoldState.isDrawerOpen, isTrue);
    navigationScaffoldState.closeDrawer();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump();
    expect(navigationScaffoldState.isDrawerOpen, isFalse);

    tester
        .widget<BottomNavigationBar>(find.byType(BottomNavigationBar))
        .onTap!(2);
    await tester.pump();
    await tester.dragFrom(
      const Offset(1, 300),
      const Offset(300, 0),
    );
    await tester.pump(const Duration(milliseconds: 500));
    expect(navigationScaffoldState.isDrawerOpen, isFalse);
    expect(tester.takeException(), isNull);
    await drainBackgroundWork(tester);
  });

  testWidgets('mobile Assistant menu opens the global drawer', (
    WidgetTester tester,
  ) async {
    await pumpApp(tester, const Size(360, 720));
    await pumpUntilFound(
      tester,
      find.byKey(const ValueKey<String>('home-training-card')),
    );
    await tester.tap(
      find.descendant(
        of: find.byType(BottomNavigationBar),
        matching: find.text('助手'),
      ),
    );
    await pumpUntilFound(
      tester,
      find.byKey(const ValueKey<String>('u1-ux0-open-drawer')),
    );

    final menuButton = find.byKey(
      const ValueKey<String>('u1-ux0-open-drawer'),
    );
    expect(menuButton.hitTestable(), findsOneWidget);
    await tester.tap(menuButton);
    await tester.pump(const Duration(milliseconds: 500));

    final navigationScaffold = find
        .ancestor(
          of: find.byType(BottomNavigationBar),
          matching: find.byType(Scaffold),
        )
        .first;
    expect(
      tester.state<ScaffoldState>(navigationScaffold).isDrawerOpen,
      isTrue,
    );
    expect(tester.takeException(), isNull);
    await drainBackgroundWork(tester);
  });

  testWidgets('Assistant drawer owner follows responsive layout changes', (
    WidgetTester tester,
  ) async {
    await pumpApp(tester, const Size(360, 720));
    await pumpUntilFound(
      tester,
      find.byKey(const ValueKey<String>('home-training-card')),
    );
    await tester.tap(
      find.descendant(
        of: find.byType(BottomNavigationBar),
        matching: find.text('助手'),
      ),
    );
    await pumpUntilFound(
      tester,
      find.byKey(const ValueKey<String>('u1-ux0-open-drawer')),
    );

    final navigationScaffold = find
        .ancestor(
          of: find.byType(BottomNavigationBar),
          matching: find.byType(Scaffold),
        )
        .first;
    final navigationScaffoldState =
        tester.state<ScaffoldState>(navigationScaffold);

    tester.view.physicalSize = const Size(1024, 768);
    await tester.pump();
    await pumpUntilFound(
      tester,
      find.byKey(const ValueKey<String>('u1-ux01-workspace-shell')),
    );
    final desktopScaffold = tester.widget<Scaffold>(navigationScaffold);
    expect(desktopScaffold.drawer, isNull);
    expect(desktopScaffold.drawerEnableOpenDragGesture, isFalse);
    await tester.dragFrom(
      const Offset(1, 300),
      const Offset(300, 0),
    );
    await tester.pump(const Duration(milliseconds: 500));
    expect(navigationScaffoldState.isDrawerOpen, isFalse);

    tester.view.physicalSize = const Size(360, 720);
    await tester.pump();
    await pumpUntilFound(
      tester,
      find.byKey(const ValueKey<String>('u1-ux0-open-drawer')),
    );
    await tester.dragFrom(
      const Offset(1, 300),
      const Offset(300, 0),
    );
    await tester.pump(const Duration(milliseconds: 500));
    expect(navigationScaffoldState.isDrawerOpen, isTrue);

    navigationScaffoldState.closeDrawer();
    await tester.pump(const Duration(milliseconds: 500));
    expect(tester.takeException(), isNull);
    await drainBackgroundWork(tester);
  });

  testWidgets('full responsive primary navigation is reachable at 360x720',
      (WidgetTester tester) async {
    await pumpApp(tester, const Size(360, 720));
    await expectResponsiveNavigation(
      tester,
      assistantShellKey: 'u1-ux0-assistant-shell',
      expectProfileAiServiceRow: false,
    );
    await drainBackgroundWork(tester);
  });

  testWidgets('full responsive primary navigation is reachable at 1024x768',
      (WidgetTester tester) async {
    await pumpApp(tester, const Size(1024, 768));
    await expectResponsiveNavigation(
      tester,
      assistantShellKey: 'u1-ux01-workspace-shell',
      expectProfileAiServiceRow: true,
    );
    await drainBackgroundWork(tester);
  });

  testWidgets(
      'Profile wrong-book route saves an answer with its managed '
      'stem image and refuses a later save when the image is missing',
      (tester) async {
    final previousFactory = databaseFactory;
    final temp = Directory.systemTemp.createTempSync('profile_wrong_book_');
    addTearDown(() async {
      await DatabaseHelper.resetRuntimeProfileForTesting();
      databaseFactory = previousFactory;
      await temp.delete(recursive: true);
    });
    tester.view.physicalSize = const Size(800, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    const sourceId = 'wrong_book_source';
    const assetId = 'figure';
    const storageId = 'a3f9c2e4-5b6d-4e7f-8a9b-0c1d2e3f4a01';
    final assets = ManagedContentAssetStore(managedRoot: temp);
    final mapper = QuestionV2PersistenceMapper(contentAssetAuthority: assets);
    final repository = QuestionRepository(
      databaseHelper: DatabaseHelper.instance,
      mapper: mapper,
    );
    final initial = QuestionDraftV2(
      questionId: 'figure_question',
      kind: QuestionKind.shortAnswer,
      stem: RichContent(nodes: [
        const TextNode('Synthetic diagram'),
        ImageNode(sourceId: sourceId, localAssetId: assetId),
      ]),
      sourceRefs: [SourceRef.document(sourceId: sourceId)],
      assetRefs: [
        SourcedAssetRef(
          sourceId: sourceId,
          asset: AssetRef(assetId: assetId, kind: AssetKind.image),
        ),
      ],
      answer: ContentAnswer(
          content: RichContent(nodes: const [TextNode('Initial answer')])),
    );
    late Database db;
    await tester.runAsync(() async {
      databaseFactory = databaseFactoryFfiNoIsolate;
      await DatabaseHelper.resetRuntimeProfileForTesting();
      DatabaseHelper.configureRuntimeProfile(
          DatabaseRuntimeProfile.explicitFile,
          databasePath: temp.path);
      db = await DatabaseHelper.instance.database;
      assets.storeBytesSync(
          sourceId: sourceId,
          localAssetId: assetId,
          bytes: img.encodePng(img.Image(width: 2, height: 2)),
          mimeType: 'image/png');
      final frozen = mapper.freezeForWrite(
        storageId: storageId,
        bankName: 'image_bank',
        createdAt: 1,
        draft: initial,
      );
      await db.insert('questions', frozen.questionRow);
      await db.insert('question_v2_payloads', frozen.payloadRow);
      await db.insert('answer_attempts', {
        'attempt_id': 'failed_attempt',
        'question_id': storageId,
        'session_kind': 'normal',
        'modality': 'text',
        'answer_payload_json': '{}',
        'correctness': 0,
        'answered_at': 1,
      });
    });
    await tester.pumpWidget(_buildTestApp(
        questionRepository: repository, contentAssetResolver: assets));
    await tester.tap(find.descendant(
        of: find.byType(BottomNavigationBar), matching: find.text('我的')));
    final entry = find.text('错题记录');
    await pumpUntilFound(tester, entry);
    await tester.ensureVisible(entry);
    await tester.tap(entry);
    final card = find.byType(PersistedQuestionCard);
    await pumpUntilFound(
        tester, find.descendant(of: card, matching: find.byType(Image)));
    expect(
        tester
            .widget<WrongBookPage>(find.byType(WrongBookPage))
            .questionListQuery,
        same(repository));
    expect(find.text('Initial answer'), findsOneWidget);
    expect(find.textContaining('错误次数：'), findsNothing);

    Future<void> editAnswer(String text, {bool removeImage = false}) async {
      await tester.pumpAndSettle();
      final edit = find.descendant(of: card, matching: find.text('修正答案'));
      await tester.ensureVisible(edit);
      expect(edit.hitTestable(), findsOneWidget);
      await tester.tap(edit);
      await tester.pumpAndSettle();
      final editor = find.byType(TypedAnswerRepairScreen);
      await tester.enterText(
          find.descendant(of: editor, matching: find.byType(TextField)), text);
      if (removeImage) {
        final key =
            assets.storageKey(sourceId: sourceId, localAssetId: assetId);
        File.fromUri(temp.uri.resolve(key)).deleteSync();
      }
      final save = find.widgetWithText(FilledButton, '保存');
      await tester.ensureVisible(save);
      await tester.tap(save);
    }

    await editAnswer('Saved answer');
    await pumpUntilFound(
        tester, find.descendant(of: card, matching: find.text('Saved answer')));
    final saved = (await tester.runAsync(() async =>
        (await repository.listQuestionsForBank('🔥 全局错题本')).single
            as TypedQuestionPresentationRead))!;
    expect(saved.draft.stem, initial.stem);
    expect(saved.draft.assetRefs, initial.assetRefs);
    expect(
        saved.draft.answer,
        ContentAnswer(
            content: RichContent(nodes: const [TextNode('Saved answer')])));

    Future<List<Map<String, Object?>>> storedAnswer() => db.rawQuery(
        'SELECT q.standard_answer, p.payload_json FROM questions q '
        'JOIN question_v2_payloads p ON p.question_id = q.id WHERE q.id = ?',
        [storageId]);
    final before = (await tester.runAsync(storedAnswer))!;
    await editAnswer('Refused answer', removeImage: true);
    await pumpUntilFound(tester, find.text('保存失败，请稍后重试'));
    expect(find.byType(TypedAnswerRepairScreen), findsOneWidget);
    expect(await tester.runAsync(storedAnswer), before);
    await tester.pumpWidget(const SizedBox());
    await drainBackgroundWork(tester);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'production composition forwards configured question and asset seams',
      (WidgetTester tester) async {
    final temp = Directory.systemTemp.createTempSync('wiring_assets_');
    try {
      final contentAssetStore = ManagedContentAssetStore(managedRoot: temp);
      final configured = QuestionRepository(
        databaseHelper: DatabaseHelper.instance,
        mapper: QuestionV2PersistenceMapper(
          contentAssetAuthority: contentAssetStore,
        ),
      );
      await tester.pumpWidget(
        _buildTestApp(
          questionRepository: configured,
          contentAssetResolver: contentAssetStore,
        ),
      );
      await tester.pump();

      final app = tester.widget<ShirohaQuizApp>(
        find.byType(ShirohaQuizApp),
      );
      expect(app.questionListQuery, same(configured));
      expect(app.questionMutationPersistence, same(configured));
      expect(app.typedAnswerPersistence, same(configured));
      expect(app.questionBankMutationPersistence, same(configured));
      expect(app.folderQuery, same(configured));
      expect(app.contentAssetResolver, same(contentAssetStore));
      expect(
        app.photoAnswerJudgement,
        isA<PhotoAnswerJudgementAdapter>(),
      );
      expect(
        tester
            .widget<AiDependenciesScope>(find.byType(AiDependenciesScope))
            .photoAnswerJudgement,
        same(app.photoAnswerJudgement),
      );
      expect(
        tester.widget<MainScreen>(find.byType(MainScreen)).questionListQuery,
        same(configured),
      );
      expect(
        tester.widget<HomePage>(find.byType(HomePage)).questionListQuery,
        same(configured),
      );
      expect(tester.takeException(), isNull);
      await drainBackgroundWork(tester);
    } finally {
      if (temp.existsSync()) temp.deleteSync(recursive: true);
    }
  });
}

/// Practice mutation bundle mirroring the composition-root wiring in
/// lib/main.dart: the same test-database repositories this harness already uses
/// for its other persistence seams.
///
/// The navigation smoke never enters a mutating practice flow, so none of these
/// commands is invoked; the bundle exists because [ShirohaQuizApp] requires it.
PracticeCommandDependencies _practiceCommands(QuestionRepository repository) {
  return PracticeCommandDependencies(
    questionMutation: QuestionMutationCommand(repository),
    practiceSessionMutation: PracticeSessionMutationCommand(repository),
    questionWriteMutation: QuestionWriteMutationCommand(repository),
    recordAttempt: RecordAnswerAttemptCommand(
      AnswerAttemptRepository(databaseHelper: DatabaseHelper.instance),
    ),
  );
}

/// Builds the full app with deterministic fail-closed fakes. Never touches a
/// live provider, network, or real credential store.
Widget _buildTestApp({
  QuestionRepository? questionRepository,
  ContentAssetResolver? contentAssetResolver,
  ConversationService? conversationService,
  AgentSettingsService? agentSettingsService,
  AgentTurnStarter? startAgentTurn,
}) {
  final engineRepository = AiEngineRepository(
    store: DatabaseHelper.instance,
    credentialStore: MemoryEngineCredentialStore(),
  );
  final taskManager = TaskManager.forTesting();
  final aiService = AiService(
    engineRepository: engineRepository,
    taskManager: taskManager,
  );
  final ocrRequestScheduler = OcrRequestScheduler();
  final importPipelineService = ImportPipelineService(
    aiService: aiService,
    engineRepository: engineRepository,
    taskManager: taskManager,
    ocrRequestScheduler: ocrRequestScheduler,
  );
  final importTaskCoordinator = ImportTaskCoordinator(
    taskManager: taskManager,
    requestScheduler: ocrRequestScheduler,
  );
  // P7 seams: real Application services over deterministic fail-closed
  // ports. The navigation smoke never triggers an AI action, so no
  // provider/network/database path can run.
  final answerGenerationService = AiAnswerGenerationService(
    questionPort: _EmptyQuestions(),
    providerPort: _FailClosedAiProvider(),
    idFactory: () => 'gen-empty',
    clock: () => DateTime.fromMillisecondsSinceEpoch(1, isUtc: true),
  );
  final answerCommitCommand = AiAnswerCommitCommand(
    persistencePort: _FailClosedCommitPort(),
  );
  final answerEntryGuard = AiAnswerEntryGuard(
    questionPort: _EmptyQuestions(),
    clock: () => DateTime.fromMillisecondsSinceEpoch(1, isUtc: true),
  );
  final examMutationCommand = ExamMutationCommand(
    _EmptyExamMutationPersistence(),
  );
  final configuredQuestionRepository = questionRepository ??
      QuestionRepository(
        databaseHelper: DatabaseHelper.instance,
        mapper: const QuestionV2PersistenceMapper(),
      );
  return ShirohaQuizApp(
    profileStudyStatsQuery:
        ProfileStudyStatsQuery(configuredQuestionRepository.getHeatmapData),
    engineRepository: engineRepository,
    aiConfigService: const UnavailableAiConfigPresentationService(),
    aiService: aiService,
    importPipelineService: importPipelineService,
    importTaskCoordinator: importTaskCoordinator,
    answerGenerationService: answerGenerationService,
    answerCommitCommand: answerCommitCommand,
    answerEntryGuard: answerEntryGuard,
    examMutationCommand: examMutationCommand,
    practiceCommands: _practiceCommands(configuredQuestionRepository),
    photoAnswerJudgement: PhotoAnswerJudgementAdapter(
      contentAssetResolver: contentAssetResolver ?? _EmptyContentAssets(),
      engineRepository: engineRepository,
    ),
    questionListQuery: configuredQuestionRepository,
    questionMutationPersistence: configuredQuestionRepository,
    typedAnswerPersistence: configuredQuestionRepository,
    questionBankMutationPersistence: configuredQuestionRepository,
    folderQuery: configuredQuestionRepository,
    contentAssetResolver: contentAssetResolver,
    u1WorkspaceFacade: _emptyWorkspaceFacade(),
    conversationService: conversationService ?? _emptyConversationService(),
    agentSettingsService: agentSettingsService ??
        AgentSettingsService(
          configStore: _EmptyAgentConfigStore(),
          profileCatalog: _EmptyAgentProfiles(),
        ),
    startAgentTurn: startAgentTurn ?? _unusedAgentTurn,
    proposalService: AgentWriteProposalService(_EmptyWritePersistence()),
  );
}

/// Pumps the full app at [size] and registers viewport teardown.
Future<void> pumpApp(
  WidgetTester tester,
  Size size, {
  ConversationService? conversationService,
  AgentSettingsService? agentSettingsService,
  AgentTurnStarter? startAgentTurn,
  GlobalKey? visualBoundaryKey,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final app = _buildTestApp(
    conversationService: conversationService,
    agentSettingsService: agentSettingsService,
    startAgentTurn: startAgentTurn,
  );
  await tester.pumpWidget(visualBoundaryKey == null
      ? app
      : RepaintBoundary(key: visualBoundaryKey, child: app));
}

/// Proves every final primary destination is reachable at the current
/// viewport: 今日 | 助手 | 我的, no 模考, Today loads, Assistant shell for the
/// viewport form appears, Profile loads and a stable settings row is
/// reachable.
Future<void> expectResponsiveNavigation(
  WidgetTester tester, {
  required String assistantShellKey,
  required bool expectProfileAiServiceRow,
}) async {
  expect(find.byType(MainScreen), findsOneWidget);
  expect(find.text('模考'), findsNothing);
  final navLabels = tester
      .widget<BottomNavigationBar>(find.byType(BottomNavigationBar))
      .items
      .map((item) => item.label)
      .toList();
  expect(navLabels, <String>['今日', '助手', '我的']);

  // Default Today destination is reachable.
  await pumpUntilFound(
    tester,
    find.byKey(const ValueKey<String>('home-training-card')),
  );

  await tester.tap(find.text('助手'));
  await tester.pump();
  expect(
    tester
        .widget<BottomNavigationBar>(find.byType(BottomNavigationBar))
        .currentIndex,
    1,
  );
  expect(
    find.byKey(ValueKey<String>(assistantShellKey)),
    findsOneWidget,
  );

  await tester.tap(find.text('我的'));
  await tester.pump();
  expect(
    tester
        .widget<BottomNavigationBar>(find.byType(BottomNavigationBar))
        .currentIndex,
    2,
  );
  await pumpUntilFound(
    tester,
    find.byKey(const ValueKey<String>('profile-wrong-book-row')),
  );
  expect(
    find.byKey(const ValueKey<String>('profile-wrong-book-row')),
    findsOneWidget,
  );
  if (expectProfileAiServiceRow) {
    expect(
      find.byKey(const ValueKey<String>('profile-ai-service-row')),
      findsOneWidget,
    );
  }
  expect(tester.takeException(), isNull);
}

/// Lets any remaining background DB work finish, then elapses fake time so
/// no sqflite lock-warning timer is left pending at teardown.
Future<void> drainBackgroundWork(WidgetTester tester) async {
  for (var frame = 0; frame < 20; frame++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 25)),
    );
    await tester.pump();
  }
  await tester.pump(const Duration(seconds: 11));
}

Future<void> pumpUntilFound(
  WidgetTester tester,
  Finder finder, {
  int maxFrames = 80,
}) async {
  for (var frame = 0; frame < maxFrames; frame++) {
    await tester.pump();
    if (finder.evaluate().isNotEmpty) {
      return;
    }
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 25)),
    );
  }
  fail('Expected widget did not appear within ${maxFrames * 25} ms: $finder');
}

final class _EmptyContentAssets extends Fake implements ContentAssetResolver {}
