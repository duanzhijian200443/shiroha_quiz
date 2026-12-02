// Registered by the standing batch_practice_page_test suite. Synthetic only:
// the real Application/adapter/scope chain has an offline LLM boundary.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shiroha_quiz/application/ai_config/ai_config_service.dart';
import 'package:shiroha_quiz/application/answers/ai_answer_commit_command.dart';
import 'package:shiroha_quiz/application/answers/ai_answer_entry_guard.dart';
import 'package:shiroha_quiz/application/answers/ai_answer_generation.dart';
import 'package:shiroha_quiz/application/answers/ai_answer_provider.dart';
import 'package:shiroha_quiz/application/exam/exam_mutation_command.dart';
import 'package:shiroha_quiz/application/practice/immediate_practice.dart';
import 'package:shiroha_quiz/application/practice/practice_session_mutation_command.dart';
import 'package:shiroha_quiz/application/practice/practice_variant_preview.dart';
import 'package:shiroha_quiz/application/practice/record_answer_attempt_command.dart';
import 'package:shiroha_quiz/application/questions/question_mutation_command.dart';
import 'package:shiroha_quiz/application/questions/question_write_mutation_command.dart';
import 'package:shiroha_quiz/application/study_query/study_query_ports.dart';
import 'package:shiroha_quiz/core/review_engine_service.dart';
import 'package:shiroha_quiz/data/models/ai_engine_profile.dart';
import 'package:shiroha_quiz/data/models/persisted_question.dart';
import 'package:shiroha_quiz/data/models/practice_question_view.dart';
import 'package:shiroha_quiz/data/models/practice_variant_question_adapter.dart';
import 'package:shiroha_quiz/data/models/question.dart';
import 'package:shiroha_quiz/data/repositories/ai_engine_repository.dart';
import 'package:shiroha_quiz/domain/attempt/answer_attempt.dart';
import 'package:shiroha_quiz/domain/content/content_node.dart';
import 'package:shiroha_quiz/domain/content/rich_content.dart';
import 'package:shiroha_quiz/domain/question/question_draft_v2.dart';
import 'package:shiroha_quiz/services/ai_service.dart';
import 'package:shiroha_quiz/services/import_pipeline/import_pipeline_service.dart';
import 'package:shiroha_quiz/services/import_pipeline/import_task_coordinator.dart';
import 'package:shiroha_quiz/services/llm_api_client.dart';
import 'package:shiroha_quiz/services/llm_service.dart';
import 'package:shiroha_quiz/services/practice/llm_practice_variant_generator.dart';
import 'package:shiroha_quiz/ui/dependencies/ai_dependencies_scope.dart';
import 'package:shiroha_quiz/ui/dependencies/practice_command_dependencies.dart';
import 'package:shiroha_quiz/ui/pages/practice_page.dart';
import 'package:shiroha_quiz/ui/widgets/practice_question_actions.dart';

const variantPreview = Question(
  id: 'preview_new',
  type: 0,
  content: '生成的变种',
  options: '["A. One","B. Two"]',
  answer: 'A',
  createdAt: 3,
  bankName: '不应采纳的展示题库',
  explanation: '预览解析',
);

class OfflineVariantLlm extends Fake implements LLMService {
  final sources = <Question>[];
  Future<Question?> Function(Question)? respond;

  @override
  Future<Question?> generateVariantQuestion(Question source) async {
    sources.add(source);
    return respond == null ? variantPreview : await respond!(source);
  }
}

class _Engine extends Fake implements AiEngineRepository {
  @override
  Future<AiEngineProfile?> getActiveTextEngine() async => const AiEngineProfile(
      id: 'offline',
      engineType: AiEngineType.text,
      name: 'offline',
      apiKey: 'synthetic',
      baseUrl: 'https://invalid.example',
      modelName: 'offline',
      temperature: 0.1,
      reasoningEffort: '',
      isActive: true);
}

class _Ai extends Fake implements AiService {}

class _Pipeline extends Fake implements ImportPipelineService {}

class _Coordinator extends Fake implements ImportTaskCoordinator {}

class _Query extends Fake implements StudyQuestionQueryPort {}

class _Provider extends Fake implements AiAnswerProviderPort {}

class _Commit extends Fake implements AiAnswerCommitPersistencePort {}

class _Exam extends Fake implements ExamMutationPersistencePort {}

Widget variantDependencies({required Widget child, LLMService? llm}) =>
    AiDependenciesScope(
      engineRepository: _Engine(),
      aiConfigService: const UnavailableAiConfigPresentationService(),
      aiService: _Ai(),
      importPipelineService: _Pipeline(),
      importTaskCoordinator: _Coordinator(),
      answerGenerationService: AiAnswerGenerationService(
          questionPort: _Query(),
          providerPort: _Provider(),
          idFactory: () => 'unused',
          clock: () => DateTime.utc(2026)),
      answerCommitCommand: AiAnswerCommitCommand(persistencePort: _Commit()),
      answerEntryGuard: AiAnswerEntryGuard(
          questionPort: _Query(), clock: () => DateTime.utc(2026)),
      examMutationCommand: ExamMutationCommand(_Exam()),
      practiceVariantPreview: llm == null
          ? null
          : PracticeVariantPreviewService(LlmPracticeVariantGenerator(llm)),
      child: child,
    );

class _Writes extends Fake
    implements
        QuestionMutationPersistencePort,
        QuestionWriteMutationPersistencePort,
        PracticeSessionMutationPersistencePort,
        AnswerAttemptPersistencePort {
  final saved = <Map<String, dynamic>>[];
  final attempts = <AnswerAttempt>[];
  ImmediatePracticeCommand? immediate;
  @override
  Future<void> savePreviewQuestion(Map<String, dynamic> question) async =>
      saved.add(Map.of(question));
  @override
  Future<void> recordAttempt(AnswerAttempt attempt) async =>
      attempts.add(attempt);

  PracticeCommandDependencies get commands => PracticeCommandDependencies(
      immediate: immediate,
      questionMutation: QuestionMutationCommand(this),
      questionWriteMutation: QuestionWriteMutationCommand(this),
      practiceSessionMutation: PracticeSessionMutationCommand(this),
      recordAttempt: RecordAnswerAttemptCommand(this));
}

class _FailingDraftStore extends Fake implements PracticeConfirmationStore {
  int saveAttempts = 0;
  @override
  Future<PracticePreferences> preferences() async =>
      (strategy: PracticeStrategy.self, manualRating: false);
  @override
  Future<PendingPracticeAnswer?> pending(String bank, int filterType) async =>
      null;
  @override
  Future<void> save(PendingPracticeAnswer answer) async {
    saveAttempts++;
    throw StateError('synthetic draft save failure');
  }
}

class _VariantTestRoute extends MaterialPageRoute<void> {
  _VariantTestRoute({required super.builder});
  @override
  Duration get reverseTransitionDuration => const Duration(seconds: 1);
}

TypedPersistedQuestion _typed({bool empty = false}) => TypedPersistedQuestion(
    storageId: 'typed-source',
    bankName: '实际来源题库',
    createdAt: 1,
    draft: QuestionDraftV2(
      questionId: 'draft-source',
      kind: QuestionKind.shortAnswer,
      stem: RichContent(nodes: empty ? [] : [TextNode('权威题干')]),
      answer: ContentAnswer(
          content: RichContent(nodes: empty ? [] : [TextNode('权威答案')])),
      explanation: RichContent(nodes: []),
    ));

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

class _OfflineApi extends LlmApiClient {
  final prompts = <Map<String, dynamic>>[];
  @override
  Future<String> callText(
      {required AiEngineProfile profile,
      required String prompt,
      String? systemPrompt,
      double? temperature,
      String? reasoningEffort,
      int maxTokens = 8192,
      bool jsonResponse = false,
      Duration timeout = const Duration(minutes: 5)}) async {
    prompts.add(jsonDecode(prompt) as Map<String, dynamic>);
    expect(jsonResponse, isTrue);
    expect(temperature, 0.5);
    expect(systemPrompt, contains('408'));
    return '{"content":"离线生成","options":["A.甲","B.乙"],"standard_answer":"A"}';
  }
}

void practiceVariantCases() {
  group('variant Application and production scope', () {
    tearDown(() => ReviewEngineService().initPreparedStudySession([]));

    test('real LLM operation retains seed, parser and preview ID behavior',
        () async {
      final api = _OfflineApi();
      final service = PracticeVariantPreviewService(LlmPracticeVariantGenerator(
          LLMService(engineRepository: _Engine(), apiClient: api)));
      final seed = PracticeQuestionViewAdapter.fromPersisted(_typed());
      final result = await service.generate(
          PracticeVariantQuestionAdapter.fromQuestion(
              seed.interactionQuestion!));
      expect(api.prompts, [
        {'content': '权威题干', 'options': [], 'answer': '权威答案'}
      ]);
      expect(result.id, startsWith('preview_'));
      expect(result.content, '离线生成');
      expect(result.bankName, '实际来源题库');
    });

    for (final empty in [false, true]) {
      testWidgets(
          'typed seed and explicit-empty=$empty use the injected service',
          (tester) async {
        final llm = OfflineVariantLlm();
        final view =
            PracticeQuestionViewAdapter.fromPersisted(_typed(empty: empty));
        late BuildContext entryContext;
        await tester.pumpWidget(variantDependencies(
            llm: llm,
            child: MaterialApp(home: Builder(builder: (context) {
              entryContext = context;
              return const SizedBox();
            }))));
        expect(llm.sources, isEmpty);
        final result = await generatePracticeVariant(entryContext, view);
        expect(llm.sources, hasLength(1));
        final source = llm.sources.single;
        expect(source.content, empty ? '' : '权威题干');
        expect(source.answer, empty ? '' : '权威答案');
        expect(source.options, '[]');
        expect(source.bankName, view.bankName);
        expect(result.bankName, view.bankName);
        expect(result.explanation, variantPreview.explanation);
      });
    }

    for (final save in [false, true]) {
      testWidgets(
          'legacy immediate explicit preview ${save ? 'save' : 'discard'}',
          (tester) async {
        final llm = OfflineVariantLlm();
        final writes = _Writes();
        final grades = <int>[];
        ReviewEngineService().initPreparedStudySession([_typed()]);
        await tester.pumpWidget(variantDependencies(
            llm: llm,
            child: MaterialApp(
                home: PracticePage(
              bankName: '混合训练展示名',
              usePreparedStudySession: true,
              practiceCommands: writes.commands,
              submitReviewOverride: (_, grade) async => grades.add(grade),
            ))));
        await tester.pumpAndSettle();
        expect(llm.sources, isEmpty);
        await _tap(tester, find.byTooltip('更多操作'));
        await _tap(tester, find.text('生成变种题'));
        expect(llm.sources, hasLength(1));
        expect(llm.sources.single.content, '权威题干');
        expect(writes.saved, isEmpty);
        expect(writes.attempts, isEmpty);
        expect(grades, isEmpty);
        expect(find.text('生成的变种'), findsNothing);
        await _tap(tester, find.text('查看答案并自评'));
        await _tap(tester, find.text('顺利'));
        expect(find.text('生成的变种'), findsOneWidget);
        expect(grades, [3]);
        await _tap(tester, find.text('One'));
        await _tap(tester, find.text('查看答案'));
        await _tap(tester, find.text(save ? '收入题库' : '丢弃'));
        expect(writes.saved, hasLength(save ? 1 : 0));
        if (save) expect(writes.saved.single['bank_name'], '实际来源题库');
        expect(writes.attempts, isEmpty);
        expect(grades, [3]);
        expect(llm.sources, hasLength(1));
        expect(tester.takeException(), isNull);
      });
    }

    for (final failure in ['null', 'non-preview', 'exception']) {
      testWidgets('legacy immediate $failure preserves the original queue',
          (tester) async {
        final llm = OfflineVariantLlm()
          ..respond = (_) async => switch (failure) {
                'null' => null,
                'non-preview' => variantPreview.copyWith(id: 'persisted'),
                _ => throw StateError('synthetic-private-provider-body'),
              };
        final writes = _Writes();
        final second = LegacyPersistedQuestion(
            question: variantPreview.copyWith(id: 'second'));
        ReviewEngineService().initPreparedStudySession([_typed(), second]);
        await tester.pumpWidget(variantDependencies(
            llm: llm,
            child: MaterialApp(
                home: PracticePage(
                    usePreparedStudySession: true,
                    practiceCommands: writes.commands))));
        await tester.pumpAndSettle();
        await _tap(tester, find.byTooltip('更多操作'));
        await _tap(tester, find.text('生成变种题'));
        expect(llm.sources, hasLength(1));
        expect(find.text('权威题干'), findsOneWidget);
        expect(find.textContaining('synthetic-private-provider-body'),
            findsNothing);
        expect(ReviewEngineService().popNextQuestion(), same(second));
        expect(ReviewEngineService().popNextQuestion(), isNull);
        expect(writes.saved, isEmpty);
        expect(writes.attempts, isEmpty);
        expect(tester.takeException(), isNull);
      });
    }

    for (final withScope in [false, true]) {
      testWidgets(
          'missing variant dependency with scope=$withScope fails closed',
          (tester) async {
        ReviewEngineService().initPreparedStudySession([_typed()]);
        final page = MaterialApp(
            home: const PracticePage(usePreparedStudySession: true));
        await tester
            .pumpWidget(withScope ? variantDependencies(child: page) : page);
        await tester.pumpAndSettle();
        final context = tester.element(find.byType(PracticePage));
        await expectLater(
            generatePracticeVariant(
                context, PracticeQuestionViewAdapter.fromPersisted(_typed())),
            throwsA(isA<PracticeVariantPreviewException>()));
        await _tap(tester, find.byTooltip('更多操作'));
        expect(
            tester
                .widget<PopupMenuItem<String>>(find.ancestor(
                    of: find.text('生成变种题'),
                    matching: find.byType(PopupMenuItem<String>)))
                .enabled,
            isFalse);
        expect(ReviewEngineService().popNextQuestion(), isNull);
        expect(tester.takeException(), isNull);
      });
    }

    for (final lifecycle in ['active', 'exiting', 'cancelled-exit']) {
      for (final succeeds in [true, false]) {
        testWidgets(
            'immediate variant route lifecycle $lifecycle ${succeeds ? 'success' : 'failure'}',
            (tester) async {
          final reply = Completer<Question?>();
          final llm = OfflineVariantLlm()..respond = (_) => reply.future;
          final draftStore = _FailingDraftStore();
          final writes = _Writes();
          if (lifecycle == 'cancelled-exit') {
            writes.immediate = ImmediatePracticeCommand(draftStore);
          }
          ReviewEngineService().initPreparedStudySession([_typed()]);
          late _VariantTestRoute route;
          await tester.pumpWidget(variantDependencies(
              llm: llm,
              child: MaterialApp(
                  home: Builder(
                      builder: (context) => Scaffold(
                          body: TextButton(
                              onPressed: () {
                                route = _VariantTestRoute(
                                    builder: (_) => PracticePage(
                                        bankName: '实际来源题库',
                                        bankImmediatePractice:
                                            lifecycle == 'cancelled-exit',
                                        usePreparedStudySession: true,
                                        practiceCommands: writes.commands));
                                Navigator.of(context).push(route);
                              },
                              child: const Text('打开旧即时练习')))))));
          await _tap(tester, find.text('打开旧即时练习'));
          final state = tester.state(find.byType(PracticePage));
          expect(route.isActive, isTrue);
          await _tap(tester, find.byTooltip('更多操作'));
          await tester.tap(find.text('生成变种题'));
          await tester.pump(const Duration(milliseconds: 400));
          expect(llm.sources, hasLength(1));

          if (lifecycle == 'cancelled-exit') {
            await tester.enterText(find.byType(TextField), '未保存的作答');
            await tester.pump();
          }
          if (lifecycle != 'active') {
            await tester.tap(find.byTooltip('退出练习'));
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 50));
            if (lifecycle == 'cancelled-exit') {
              expect(find.text('本次修改尚未保存'), findsOneWidget);
              await tester.tap(find.text('返回重试'));
              await tester.pump();
              await tester.pump(const Duration(milliseconds: 400));
              expect(draftStore.saveAttempts, 2);
            }
          }
          // A real accepted pop has begun its reverse animation, but dispose
          // has not happened. Replacing the widget tree cannot prove this case.
          expect(state.mounted, isTrue);
          expect(route.isActive, lifecycle != 'exiting');
          if (succeeds) {
            reply.complete(variantPreview);
          } else {
            reply.completeError(StateError('synthetic provider failure'));
          }
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 20));
          expect(state.mounted, isTrue);
          final queued = ReviewEngineService().popNextQuestion();
          final snacks = find.byType(SnackBar, skipOffstage: false);
          if (lifecycle == 'exiting') {
            expect(queued, isNull);
            expect(snacks, findsNothing);
          } else {
            expect(queued?.storageId, succeeds ? 'preview_new' : null);
            expect(find.byType(SnackBar), findsOneWidget);
            expect(find.textContaining(succeeds ? '变种题生成成功' : 'AI 调用失败'),
                findsOneWidget);
          }
          expect(ReviewEngineService().popNextQuestion(), isNull);
          expect(writes.saved, isEmpty);
          expect(writes.attempts, isEmpty);
          expect(llm.sources, hasLength(1));
          await tester.pumpAndSettle();
          if (lifecycle == 'exiting') {
            expect(state.mounted, isFalse);
            expect(find.text('打开旧即时练习'), findsOneWidget);
            expect(find.byType(PracticePage), findsNothing);
            expect(snacks, findsNothing);
          } else {
            expect(route.isCurrent, isTrue);
          }
          expect(tester.takeException(), isNull);
        });
      }
    }

    testWidgets('pending immediate request is unique and ignored after close',
        (tester) async {
      final reply = Completer<Question?>();
      final llm = OfflineVariantLlm()..respond = (_) => reply.future;
      final writes = _Writes();
      ReviewEngineService().initPreparedStudySession([_typed()]);
      await tester.pumpWidget(variantDependencies(
          llm: llm,
          child: MaterialApp(
              home: PracticePage(
                  usePreparedStudySession: true,
                  practiceCommands: writes.commands))));
      await tester.pumpAndSettle();
      await _tap(tester, find.byTooltip('更多操作'));
      await tester.tap(find.text('生成变种题'));
      await tester.pump(const Duration(seconds: 1));
      expect(llm.sources, hasLength(1));
      await tester.tap(find.byTooltip('更多操作'));
      await tester.pump(const Duration(seconds: 1));
      expect(
          tester
              .widget<PopupMenuItem<String>>(find.ancestor(
                  of: find.text('生成变种题'),
                  matching: find.byType(PopupMenuItem<String>)))
              .enabled,
          isFalse);
      await tester.pumpWidget(const MaterialApp(home: Text('closed')));
      reply.complete(variantPreview);
      await tester.pumpAndSettle();
      expect(find.text('closed'), findsOneWidget);
      expect(ReviewEngineService().popNextQuestion(), isNull);
      expect(writes.saved, isEmpty);
      expect(writes.attempts, isEmpty);
      expect(tester.takeException(), isNull);
    });
  });
}
