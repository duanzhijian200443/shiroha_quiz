import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shiroha_quiz/application/agent/agent_config_service.dart';
import 'package:shiroha_quiz/application/ai_config/ai_config_service.dart';
import 'package:shiroha_quiz/application/appearance/appearance_settings_service.dart';
import 'package:shiroha_quiz/application/practice/batch_practice.dart';
import 'package:shiroha_quiz/application/practice/immediate_practice.dart';
import 'package:shiroha_quiz/application/practice/practice_origin.dart';
import 'package:shiroha_quiz/application/practice/practice_session_mutation_command.dart';
import 'package:shiroha_quiz/application/practice/record_answer_attempt_command.dart';
import 'package:shiroha_quiz/application/practice/study_session_launch.dart';
import 'package:shiroha_quiz/application/profile/profile_study_stats_query.dart';
import 'package:shiroha_quiz/application/questions/question_mutation_command.dart';
import 'package:shiroha_quiz/application/questions/question_write_mutation_command.dart';
import 'package:shiroha_quiz/application/today/today_context_query.dart';
import 'package:shiroha_quiz/core/database/database_helper.dart';
import 'package:shiroha_quiz/data/models/persisted_question.dart';
import 'package:shiroha_quiz/data/models/question.dart';
import 'package:shiroha_quiz/data/repositories/batch_practice_repository.dart';
import 'package:shiroha_quiz/data/repositories/practice_confirmation_repository.dart';
import 'package:shiroha_quiz/ui/dependencies/practice_command_dependencies.dart';
import 'package:shiroha_quiz/ui/pages/bank_detail_screen.dart';
import 'package:shiroha_quiz/ui/pages/batch_practice_page.dart';
import 'package:shiroha_quiz/ui/home/today_category_training_card.dart';
import 'package:shiroha_quiz/ui/pages/home_page.dart';
import 'package:shiroha_quiz/ui/pages/profile_screen.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:uuid/uuid.dart';
import 'package:shiroha_quiz/ui/theme/app_theme.dart';
import 'package:shiroha_quiz/application/training/training_session_contracts.dart';
import 'package:shiroha_quiz/domain/training/category_key.dart';
import 'package:shiroha_quiz/domain/attempt/answer_attempt.dart';
import 'package:shiroha_quiz/domain/study_activity/study_activity_values.dart';
import '../../support/home_training_fakes.dart';
import '../../support/study_activity_runtime_fakes.dart';
import 'package:shiroha_quiz/ui/dependencies/study_activity_dependencies_scope.dart';
import 'package:shiroha_quiz/application/study_plan/study_plan_ports.dart';
import 'package:shiroha_quiz/application/study_plan/study_plan_pool_order.dart';
import 'package:shiroha_quiz/application/study_plan/study_plan_selection_service.dart';
import 'package:shiroha_quiz/domain/study_plan/active_study_plan.dart';
import 'package:shiroha_quiz/services/study_plan/study_plan_practice_session_launcher.dart';

class _Ports extends Fake
    implements
        QuestionMutationPersistencePort,
        QuestionWriteMutationPersistencePort,
        PracticeSessionMutationPersistencePort,
        AnswerAttemptPersistencePort,
        AiConfigPresentationService,
        AgentConfigStorePort,
        AgentProfileCatalogPort,
        AppearanceSettingsPort {}

class _Today implements TodayContextQuery {
  _Today({this.reviewCount = 2});
  final int reviewCount;
  @override
  Future<TodayContextSnapshot> loadContext() async => TodayContextSnapshot(
      bankName: 'bank-Amath',
      newCount: 2,
      reviewCount: reviewCount,
      totalCount: 2);
}

class _ResumeAvailability extends Fake implements BatchPracticeCommand {
  String? unfinishedOrigin;

  @override
  Future<bool> hasUnfinished(PracticeOrigin origin) async =>
      origin.key == unfinishedOrigin;
}

class _Prepared implements StudySessionLauncher {
  _Prepared(this.candidates);
  final List<BatchPracticeCandidate> candidates;
  final pools = <StudySessionPool>[];
  @override
  Future<StudySessionLaunchResult> launch(
      {required String bankName, required StudySessionPool pool}) async {
    pools.add(pool);
    return StudySessionReady(candidates.length, preparedCandidates: candidates);
  }
}

class _PlanPorts extends Fake
    implements
        StudyPlanPersistencePort,
        StudyPlanPlanningPort,
        StudyPlanCandidateQueryPort {}

class _PlanSelection extends StudyPlanSelectionService {
  _PlanSelection(this.plan, this.ids)
      : super(
            persistencePort: _PlanPorts(),
            planningPort: _PlanPorts(),
            candidateQueryPort: _PlanPorts(),
            poolOrder: const StudyPlanPoolOrder(),
            clock: DateTime.now);
  ActiveStudyPlan plan;
  final List<String> ids;
  bool empty = false;
  int selections = 0;
  @override
  Future<ActiveStudyPlan?> loadActivePlanForPractice() async => plan;
  @override
  Future<StudyPlanFocusedState> loadFocusedState() async {
    selections++;
    const advisory =
        StudyPlanFocusedAdvisory(masteryReached: false, horizonElapsed: false);
    return empty
        ? StudyPlanFocusedNoCandidates(plan, advisory)
        : StudyPlanFocusedReady(plan, ids, advisory);
  }
}

class _PlanLauncher extends StudyPlanPracticeSessionLauncher {
  _PlanLauncher(this.candidates);
  final List<BatchPracticeCandidate> candidates;
  final launches = <List<String>>[];
  @override
  Future<StudyPlanPracticeLaunchResult> launch(
      List<String> selectedStorageIds) async {
    launches.add(List.of(selectedStorageIds));
    return StudyPlanPracticeLaunchSuccess(candidates.length,
        preparedCandidates: candidates);
  }
}

Future<void> _wait(WidgetTester tester, bool Function() ready) async {
  for (var i = 0; i < 100; i++) {
    await tester.pump(const Duration(milliseconds: 32));
    if (ready()) return;
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
  }
  fail('Expected navigation state did not become ready');
}

void main() {
  late Database db;
  late ImmediatePracticeCommand settings;
  late BatchPracticeCommand batch;
  late PracticeCommandDependencies commands;
  late List<BatchPracticeCandidate> candidates;
  final bankSelections = <int?>[];
  final ports = _Ports();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfiNoIsolate;
  });
  setUp(() async {
    db = await DatabaseHelper.instance.openPathForTesting(inMemoryDatabasePath);
    final questions = [
      for (final id in ['q1', 'q2'])
        Question(
            id: id,
            bankName: 'bank-Amath',
            type: 3,
            content: '题目$id',
            answer: '参考$id',
            createdAt: 1)
    ];
    for (final question in questions) {
      await db.insert('questions', question.toMap());
      await db.insert('review_states', {'question_id': question.id});
    }
    candidates = batchPracticeCandidates([
      for (final row in await db.query('questions', orderBy: 'id'))
        LegacyPersistedQuestion(question: Question.fromMap(row))
    ]);
    settings = ImmediatePracticeCommand(
        PracticeConfirmationRepository(Future.value(db)));
    await settings.setGlobalPreferences((
      mode: PracticeMode.batch,
      strategy: PracticeStrategy.self,
      manualRating: false
    ));
    bankSelections.clear();
    batch = BatchPracticeCommand(
        store: BatchPracticeRepository(Future.value(db)),
        preferences: settings.preferences,
        globalPreferences: settings.globalPreferences,
        ticketFactory: const Uuid().v4,
        selectQuestions: (bank, filter) async {
          bankSelections.add(filter);
          return candidates;
        },
        judgeBatch: (_) async => {});
    commands = PracticeCommandDependencies(
        immediate: settings,
        batch: batch,
        questionMutation: QuestionMutationCommand(ports),
        practiceSessionMutation: PracticeSessionMutationCommand(ports),
        questionWriteMutation: QuestionWriteMutationCommand(ports),
        recordAttempt: RecordAnswerAttemptCommand(ports));
  });
  tearDown(() => db.close());

  Future<void> useMode(WidgetTester tester, PracticeMode mode) async {
    await tester.runAsync(() => settings.setGlobalPreferences(
        (mode: mode, strategy: PracticeStrategy.self, manualRating: false)));
  }

  Future<List<BatchPracticeCandidate>> seedCandidates(WidgetTester tester,
      {int count = 10, bool crossBank = false}) async {
    await tester.runAsync(() async {
      for (var i = 3; i <= count; i++) {
        final q = Question(
            id: 'q$i',
            bankName: crossBank && i.isOdd ? 'second-bank' : 'bank-Amath',
            type: 3,
            content: '题目$i',
            answer: '参考$i',
            createdAt: i);
        await db.insert('questions', q.toMap());
        await db.insert('review_states', {'question_id': q.id});
      }
      candidates = batchPracticeCandidates([
        for (final row
            in await db.query('questions', orderBy: 'created_at DESC'))
          LegacyPersistedQuestion(question: Question.fromMap(row))
      ]);
    });
    return candidates;
  }

  Future<void> tap(WidgetTester tester, String key) async {
    final finder = find.byKey(ValueKey(key));
    await tester.ensureVisible(finder);
    await tester.tap(finder);
    await _wait(
        tester, () => find.byType(BatchPracticePage).evaluate().isNotEmpty);
  }

  PracticeCommandDependencies recreatedCommands() {
    final freshSettings = ImmediatePracticeCommand(
        PracticeConfirmationRepository(Future.value(db)));
    final freshBatch = BatchPracticeCommand(
        store: BatchPracticeRepository(Future.value(db)),
        preferences: freshSettings.preferences,
        globalPreferences: freshSettings.globalPreferences,
        ticketFactory: const Uuid().v4,
        selectQuestions: (bank, filter) async {
          bankSelections.add(filter);
          return candidates;
        },
        judgeBatch: (_) async => {});
    return PracticeCommandDependencies(
        immediate: freshSettings,
        batch: freshBatch,
        questionMutation: QuestionMutationCommand(ports),
        practiceSessionMutation: PracticeSessionMutationCommand(ports),
        questionWriteMutation: QuestionWriteMutationCommand(ports),
        recordAttempt: RecordAnswerAttemptCommand(ports));
  }

  Future<void> jumpCard(WidgetTester tester, int position,
      {required String status}) async {
    final card = find.byTooltip('答题卡');
    await tester.ensureVisible(card);
    await tester.tap(card);
    final target = find.widgetWithText(ChoiceChip, '$position · $status');
    await _wait(tester, () => target.evaluate().isNotEmpty);
    await tester.pumpAndSettle();
    await tester.ensureVisible(target);
    await tester.tap(target);
    await _wait(
        tester,
        () =>
            find.text('第 $position / 12 题 · $status').evaluate().isNotEmpty &&
            find.byType(TextFormField).evaluate().isNotEmpty);
    await tester.pumpAndSettle();
  }

  String currentAnswer(WidgetTester tester) =>
      tester.widget<EditableText>(find.byType(EditableText)).controller.text;

  for (final home in [true, false]) {
    for (final mode in PracticeMode.values) {
      testWidgets(
          '${home ? 'V3 Home' : 'Bank'} $mode actual card 1-10 edits survive fresh route and commands',
          (tester) async {
        await useMode(tester, mode);
        await seedCandidates(tester);
        await tester.runAsync(() async {
          for (var i = 11; i <= 12; i++) {
            final q = Question(
                id: 'q$i',
                bankName: 'bank-Amath',
                type: 3,
                content: 'distinct question $i',
                answer: 'reference $i',
                createdAt: i);
            await db.insert('questions', q.toMap());
            await db.insert('review_states', {'question_id': q.id});
          }
          candidates = batchPracticeCandidates([
            for (final row in await db.query('questions',
                orderBy: 'created_at DESC, id DESC'))
              LegacyPersistedQuestion(question: Question.fromMap(row))
          ]);
        });
        final order = candidates.map((c) => c.storageId).toList();
        expect(order.toSet(), hasLength(12));
        final training = HomeTrainingFake(categories: 1, newCount: 12)
          ..launchResult =
              TrainingSessionReady(12, preparedCandidates: candidates);
        Future<void> launch(PracticeCommandDependencies injected) async {
          final activity = RecordingActivity();
          await tester.pumpWidget(StudyActivityDependenciesScope(
              dependencies:
                  StudyActivityDependencies(service: activity, query: activity),
              child: MaterialApp(
                  theme: AppTheme.lightTheme,
                  home: home
                      ? HomePage(
                          homeTraining: training.ports,
                          studyActivityQuery: training,
                          practiceCommands: injected)
                      : BankDetailScreen(
                          bankName: 'bank-Amath',
                          practiceCommands: injected))));
          await tester.pumpAndSettle();
          await tap(tester, home ? 'home-new-task' : 'bank-practice-all');
          await _wait(
              tester, () => find.byType(TextFormField).evaluate().isNotEmpty);
          await tester.pumpAndSettle();
          expect(activity.begins.single.scene,
              StudyActivityScene.ordinaryPractice);
          expect(find.text('无法读取本次练习，请重试'), findsNothing);
        }

        await launch(commands);
        final initial =
            tester.widget<BatchPracticePage>(find.byType(BatchPracticePage));
        final originalId = initial.initialSession!.id;
        expect(initial.initialSession!.mode, mode);
        expect(initial.initialSession!.items.map((i) => i.questionId), order);
        expect(
            initial.studyActivity!.scene, StudyActivityScene.ordinaryPractice);
        if (home) {
          expect(initial.studyActivity!.context.categoryKey, homeA);
          expect(initial.studyActivity!.context.contentId, 'Amath');
        } else {
          expect(initial.studyActivity!.context.bankName, 'bank-Amath');
          expect(initial.studyActivity!.context.categoryKey, isNull);
          expect(initial.studyActivity!.context.planId, isNull);
        }
        expect(find.text('第 1 / 12 题 · 未答'), findsOneWidget);
        final firstAnswer =
            '${mode.name}-${home ? 'home' : 'bank'}-first-answer';
        final tenthAnswer =
            '${mode.name}-${home ? 'home' : 'bank'}-tenth-answer';
        await tester.enterText(find.byType(TextFormField), firstAnswer);
        tester.testTextInput.hide();
        await jumpCard(tester, 10, status: '未答');
        expect(currentAnswer(tester), isEmpty);
        await tester.enterText(find.byType(TextFormField), tenthAnswer);
        tester.testTextInput.hide();
        await jumpCard(tester, 1, status: '已答');
        expect(currentAnswer(tester), firstAnswer);
        expect(find.text('第 1 / 12 题 · 已答'), findsOneWidget);
        await jumpCard(tester, 10, status: '已答');
        expect(currentAnswer(tester), tenthAnswer);
        await tester.tap(find.byType(BackButton));
        await _wait(
            tester, () => find.byType(BatchPracticePage).evaluate().isEmpty);
        await tester.pumpWidget(const SizedBox.shrink());
        final freshCommands = recreatedCommands();
        await launch(freshCommands);
        final restored = tester
            .widget<BatchPracticePage>(find.byType(BatchPracticePage))
            .initialSession!;
        expect(restored.id, originalId);
        expect(restored.mode, mode);
        expect(restored.currentIndex, 9);
        expect(restored.items.map((i) => i.questionId), order);
        expect(restored.items.first.payload,
            AnswerAttemptPayload.text(text: firstAnswer));
        expect(restored.items[9].payload,
            AnswerAttemptPayload.text(text: tenthAnswer));
        expect(find.text('第 10 / 12 题 · 已答'), findsOneWidget);
        expect(currentAnswer(tester), tenthAnswer);
        await jumpCard(tester, 1, status: '已答');
        expect(currentAnswer(tester), firstAnswer);
        expect(training.starts, home ? 1 : 0);
        expect(bankSelections, home ? isEmpty : [null]);
      });
    }
  }

  testWidgets('bank detail actual type click uses persisted global batch mode',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
        theme: AppTheme.lightTheme,
        home: BankDetailScreen(
            bankName: 'bank-Amath', practiceCommands: commands)));
    await tester.pumpAndSettle();
    expect(find.byType(SegmentedButton<bool>), findsNothing);
    await tap(tester, 'bank-practice-short');
    final page =
        tester.widget<BatchPracticePage>(find.byType(BatchPracticePage));
    expect(page.initialSession!.filterType, 3);
    expect(bankSelections, [3]);
  });

  testWidgets(
      'home new entry consumes exact prepared order without bank selection',
      (tester) async {
    final launcher = _Prepared(candidates.reversed.toList());
    await tester.pumpWidget(MaterialApp(
        theme: AppTheme.lightTheme,
        home: HomePage(
            todayContextQuery: _Today(),
            studySessionLauncher: launcher,
            practiceCommands: commands)));
    await _wait(
        tester,
        () => find
            .byKey(const ValueKey('home-context-loading'))
            .evaluate()
            .isEmpty);
    await tap(tester, 'home-new-task');
    final page =
        tester.widget<BatchPracticePage>(find.byType(BatchPracticePage));
    expect(page.initialSession!.items.map((i) => i.questionId), ['q2', 'q1']);
    expect(launcher.pools, [StudySessionPool.newQuestions]);
    expect(bankSelections, isEmpty);
  });

  testWidgets(
      'home zero due entry resumes old batch after switching global mode',
      (tester) async {
    final saved = await tester.runAsync(() => batch.openFormal(
        PracticeOrigin.ordinary('bank-Amath', StudySessionPool.dueReviews.name),
        bank: 'bank-Amath',
        select: () async => candidates));
    await tester.runAsync(() => settings.setGlobalPreferences((
          mode: PracticeMode.immediate,
          strategy: PracticeStrategy.smart,
          manualRating: true
        )));
    final launcher = _Prepared(const []);
    await tester.pumpWidget(MaterialApp(
        theme: AppTheme.lightTheme,
        home: HomePage(
            todayContextQuery: _Today(reviewCount: 0),
            studySessionLauncher: launcher,
            practiceCommands: commands)));
    await _wait(
        tester,
        () =>
            tester
                .widget<InkWell>(find.byKey(const ValueKey('home-review-task')))
                .onTap !=
            null);
    await tap(tester, 'home-review-task');
    final page =
        tester.widget<BatchPracticePage>(find.byType(BatchPracticePage));
    expect(page.initialSession!.id, saved!.id);
    expect(page.initialSession!.strategy, PracticeStrategy.self);
    expect(launcher.pools, isEmpty);
    expect(bankSelections, isEmpty);
  });

  testWidgets(
      'profile settings actual entry persists across recreated commands',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
        theme: AppTheme.lightTheme,
        home: ProfileScreen(
            aiConfigService: ports,
            agentSettingsService:
                AgentSettingsService(configStore: ports, profileCatalog: ports),
            appearanceSettings: AppearanceSettingsService(ports),
            studyStatsQuery: ProfileStudyStatsQuery(() async => {}),
            practiceSettings: settings)));
    await tester.pumpAndSettle();
    final row = find.byKey(const ValueKey('profile-practice-settings-row'));
    await tester.scrollUntilVisible(row, 300);
    await tester.tap(row);
    await _wait(
        tester,
        () => find
            .byKey(const ValueKey('practice-global-mode'))
            .evaluate()
            .isNotEmpty);
    await tester.tap(find.text('即时答题'));
    await _wait(
        tester,
        () => tester
            .widget<SegmentedButton<PracticeMode>>(
                find.byKey(const ValueKey('practice-global-mode')))
            .selected
            .contains(PracticeMode.immediate));
    final restarted = ImmediatePracticeCommand(
        PracticeConfirmationRepository(Future.value(db)));
    final persisted =
        await tester.runAsync(() => restarted.globalPreferences());
    expect(persisted!.mode, PracticeMode.immediate);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(MaterialApp(
        theme: AppTheme.lightTheme,
        home: BankDetailScreen(
            bankName: 'bank-Amath', practiceCommands: commands)));
    await tester.pumpAndSettle();
    expect(find.byType(SegmentedButton<bool>), findsNothing);
    await tap(tester, 'bank-practice-all');
    expect(
        tester
            .widget<BatchPracticePage>(find.byType(BatchPracticePage))
            .initialSession!
            .mode,
        PracticeMode.immediate);
  });

  for (final mode in PracticeMode.values) {
    testWidgets(
        'production training Home new $mode keeps all 53 mixed-bank positions and normal attribution',
        (tester) async {
      await useMode(tester, mode);
      final ordered = await seedCandidates(tester, count: 53, crossBank: true);
      final training = HomeTrainingFake(categories: 1, newCount: ordered.length)
        ..launchResult =
            TrainingSessionReady(ordered.length, preparedCandidates: ordered);
      await tester.pumpWidget(MaterialApp(
          theme: AppTheme.lightTheme,
          home: HomePage(
              homeTraining: training.ports,
              studyActivityQuery: training,
              practiceCommands: commands)));
      await tester.pumpAndSettle();
      await tap(tester, 'home-new-task');
      final page =
          tester.widget<BatchPracticePage>(find.byType(BatchPracticePage));
      expect(page.initialSession!.mode, mode);
      expect(page.initialSession!.items.map((i) => i.questionId),
          ordered.map((c) => c.storageId));
      expect(page.initialSession!.items, hasLength(53));
      expect(page.initialSession!.origin!.sessionKind,
          AnswerAttemptSessionKind.normal);
      expect(page.studyActivity!.scene, StudyActivityScene.ordinaryPractice);
      expect(page.studyActivity!.context.categoryKey, homeA);
      expect(page.studyActivity!.context.contentId, 'Amath');
      expect(training.starts, 1);
      expect(training.launchedTarget!.contentId, 'Amath');
      expect(bankSelections, isEmpty);
    });

    testWidgets(
        'production category review Home $mode keeps exact single selection',
        (tester) async {
      await useMode(tester, mode);
      final training = HomeTrainingFake(categories: 1, reviewCount: 1)
        ..launchResult =
            TrainingSessionReady(1, preparedCandidates: [candidates.last]);
      await tester.pumpWidget(MaterialApp(
          theme: AppTheme.lightTheme,
          home: HomePage(
              homeTraining: training.ports,
              studyActivityQuery: training,
              practiceCommands: commands)));
      await tester.pumpAndSettle();
      await tap(tester, 'home-review-task');
      final page =
          tester.widget<BatchPracticePage>(find.byType(BatchPracticePage));
      expect(page.initialSession!.mode, mode);
      expect(page.initialSession!.items.single.questionId,
          candidates.last.storageId);
      expect(page.initialSession!.origin!.sessionKind,
          AnswerAttemptSessionKind.normal);
      expect(page.studyActivity!.scene, StudyActivityScene.categoryReview);
      expect(page.studyActivity!.context.categoryKey, homeA);
      expect(page.studyActivity!.context.contentId, isNull);
      expect(training.launchedCategory, homeA);
      expect(training.starts, 1);
      expect(bankSelections, isEmpty);
    });
  }

  for (final mode in PracticeMode.values) {
    testWidgets(
        'plan detail actual start $mode keeps focused source and exact order',
        (tester) async {
      await useMode(tester, mode);
      final plan = ActiveStudyPlan(
          planId: 'plan-A',
          bankName: 'bank-Amath',
          adoptedAt: DateTime.utc(2026),
          dailyTarget: 2);
      final ordered = candidates.reversed.toList();
      final selection =
          _PlanSelection(plan, ordered.map((c) => c.storageId).toList());
      final launcher = _PlanLauncher(ordered);
      await tester.pumpWidget(MaterialApp(
          theme: AppTheme.lightTheme,
          home: HomePage(
              homeTraining: HomeTrainingFake(categories: 1).ports,
              studyPlanSelectionService: selection,
              studyPlanSessionLauncher: launcher,
              practiceCommands: commands)));
      await tester.pumpAndSettle();
      final entry = find.byKey(const ValueKey('home-view-plan'));
      await tester.ensureVisible(entry);
      await tester.tap(entry);
      await tester.pumpAndSettle();
      await tap(tester, 'today-focused-start');
      final page =
          tester.widget<BatchPracticePage>(find.byType(BatchPracticePage));
      expect(page.initialSession!.mode, mode);
      expect(page.initialSession!.origin!.key,
          PracticeOrigin.plan('bank-Amath', 'plan-A').key);
      expect(page.initialSession!.origin!.sessionKind,
          AnswerAttemptSessionKind.focused);
      expect(page.studyActivity!.scene, StudyActivityScene.studyPlanPractice);
      expect(page.studyActivity!.context.planId, 'plan-A');
      expect(page.initialSession!.items.map((i) => i.questionId),
          ordered.map((c) => c.storageId));
      expect(launcher.launches.single, ordered.map((c) => c.storageId));
      expect(bankSelections, isEmpty);
    });
  }

  testWidgets(
      'refresh updates resume for unchanged training and plan without a weekly read',
      (tester) async {
    final training = HomeTrainingFake(categories: 1, reviewCount: 0)
      ..weekGate = Completer();
    final selection = _PlanSelection(
        ActiveStudyPlan(
            planId: 'plan-A',
            bankName: 'bank-Amath',
            adoptedAt: DateTime.utc(2026)),
        ['q1']);
    final availability = _ResumeAvailability();
    await tester.pumpWidget(MaterialApp(
        theme: AppTheme.lightTheme,
        home: HomePage(
            homeTraining: training.ports,
            studyActivityQuery: training,
            studyPlanSelectionService: selection,
            practiceCommands: PracticeCommandDependencies(
                batch: availability,
                questionMutation: commands.questionMutation,
                questionWriteMutation: commands.questionWriteMutation,
                practiceSessionMutation: commands.practiceSessionMutation,
                recordAttempt: commands.recordAttempt))));
    await tester.pumpAndSettle();
    final review = find.byKey(const ValueKey('home-review-task'));
    expect(tester.widget<TodayTrainingActionCard>(review).enabled, isFalse);
    final trainingReads = training.reads;
    final planReads = selection.selections;

    // Only the unfinished session changes. Identity-change listeners cannot
    // supply the resume check at the end of this refresh.
    availability.unfinishedOrigin = PracticeOrigin.categoryReview(
            const CategoryKeyCodec().encodeString(homeA))
        .key;
    var refreshed = false;
    final refresh = tester
        .widget<RefreshIndicator>(find.byType(RefreshIndicator))
        .onRefresh;
    unawaited(refresh().then((_) {
      refreshed = true;
    }));
    await tester.pump();
    expect(refreshed, isTrue);
    expect(tester.widget<TodayTrainingActionCard>(review).enabled, isTrue);
    expect(training.reads, trainingReads + 1);
    expect(selection.selections, planReads + 1);
    expect(training.weeks, isZero);
  });

  testWidgets(
      'production category zero resumes old mode before preparation and other category cannot collide',
      (tester) async {
    final saved = await tester.runAsync(() => batch.openFormal(
        PracticeOrigin.categoryReview(
            const CategoryKeyCodec().encodeString(homeA)),
        bank: 'bank-Amath',
        select: () async => candidates));
    await useMode(tester, PracticeMode.immediate);
    final training = HomeTrainingFake(categories: 2, reviewCount: 0);
    await tester.pumpWidget(MaterialApp(
        theme: AppTheme.lightTheme,
        home: HomePage(
            homeTraining: training.ports,
            studyActivityQuery: training,
            practiceCommands: commands)));
    await _wait(
        tester,
        () =>
            find
                .byKey(const ValueKey('home-review-task'))
                .evaluate()
                .isNotEmpty &&
            tester
                    .widget<InkWell>(find.descendant(
                        of: find.byKey(const ValueKey('home-review-task')),
                        matching: find.byType(InkWell)))
                    .onTap !=
                null);
    await tap(tester, 'home-review-task');
    final page =
        tester.widget<BatchPracticePage>(find.byType(BatchPracticePage));
    expect(page.initialSession!.id, saved!.id);
    expect(page.initialSession!.mode, PracticeMode.batch);
    expect(training.starts, 0);
    await tester.pumpWidget(const SizedBox.shrink());
    training.selected = homeB;
    await tester.pumpWidget(MaterialApp(
        theme: AppTheme.lightTheme,
        home: HomePage(
            homeTraining: training.ports,
            studyActivityQuery: training,
            practiceCommands: commands)));
    await tester.pumpAndSettle();
    final action = find.byKey(const ValueKey('home-review-task'));
    expect(
        tester
            .widget<InkWell>(
                find.descendant(of: action, matching: find.byType(InkWell)))
            .onTap,
        isNull);
    expect(training.starts, 0);
  });

  testWidgets(
      'plan old-mode resume precedes empty admission and replacement cannot reuse old identity',
      (tester) async {
    final plan = ActiveStudyPlan(
        planId: 'plan-A',
        bankName: 'bank-Amath',
        adoptedAt: DateTime.utc(2026));
    final saved = await tester.runAsync(() => batch.openFormal(
        PracticeOrigin.plan(plan.bankName, plan.planId),
        bank: plan.bankName,
        select: () async => candidates));
    await useMode(tester, PracticeMode.immediate);
    final selection = _PlanSelection(plan, const [])..empty = true;
    final launcher = _PlanLauncher(const []);
    Future<void> openPlan() async {
      await tester.pumpWidget(MaterialApp(
          theme: AppTheme.lightTheme,
          home: HomePage(
              homeTraining: HomeTrainingFake(categories: 1).ports,
              studyPlanSelectionService: selection,
              studyPlanSessionLauncher: launcher,
              practiceCommands: commands)));
      await tester.pumpAndSettle();
      final entry = find.byKey(const ValueKey('home-view-plan'));
      await tester.ensureVisible(entry);
      await tester.tap(entry);
      await tester.pumpAndSettle();
    }

    await openPlan();
    final selectionsBeforeStart = selection.selections;
    await tap(tester, 'today-focused-start');
    final page =
        tester.widget<BatchPracticePage>(find.byType(BatchPracticePage));
    expect(page.initialSession!.id, saved!.id);
    expect(page.initialSession!.mode, PracticeMode.batch);
    expect(selection.selections, selectionsBeforeStart);
    expect(launcher.launches, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
    selection.plan = ActiveStudyPlan(
        planId: 'plan-B',
        bankName: plan.bankName,
        adoptedAt: DateTime.utc(2026));
    await openPlan();
    await tester.tap(find.byKey(const ValueKey('today-focused-start')));
    await _wait(tester, () => find.text('当前没有可练习的题目').evaluate().isNotEmpty);
    expect(find.byType(BatchPracticePage), findsNothing);
    expect(launcher.launches, isEmpty);
  });
}
