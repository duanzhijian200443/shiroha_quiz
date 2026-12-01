import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shiroha_quiz/application/ai_config/ai_config_service.dart';
import 'package:shiroha_quiz/application/answers/ai_answer_commit_command.dart';
import 'package:shiroha_quiz/application/answers/ai_answer_entry_guard.dart';
import 'package:shiroha_quiz/application/answers/ai_answer_generation.dart';
import 'package:shiroha_quiz/application/answers/ai_answer_provider.dart';
import 'package:shiroha_quiz/application/exam/exam_mutation_command.dart';
import 'package:shiroha_quiz/application/file_library/file_library_ports.dart';
import 'package:shiroha_quiz/application/file_library/library_file_deletion.dart';
import 'package:shiroha_quiz/application/practice/immediate_practice.dart';
import 'package:shiroha_quiz/application/practice/photo_answer_judgement.dart';
import 'package:shiroha_quiz/application/practice/photo_answer_submission.dart';
import 'package:shiroha_quiz/application/practice/practice_session_mutation_command.dart';
import 'package:shiroha_quiz/application/practice/record_answer_attempt_command.dart';
import 'package:shiroha_quiz/application/questions/question_mutation_command.dart';
import 'package:shiroha_quiz/application/questions/question_write_mutation_command.dart';
import 'package:shiroha_quiz/application/study_query/study_query_ports.dart';
import 'package:shiroha_quiz/core/database/database_helper.dart';
import 'package:shiroha_quiz/core/review_engine_service.dart';
import 'package:shiroha_quiz/data/models/persisted_question.dart';
import 'package:shiroha_quiz/data/models/question.dart';
import 'package:shiroha_quiz/data/persistence/question_v2_persistence_mapper.dart';
import 'package:shiroha_quiz/data/repositories/ai_engine_repository.dart';
import 'package:shiroha_quiz/data/repositories/answer_attempt_repository.dart';
import 'package:shiroha_quiz/data/repositories/practice_confirmation_repository.dart';
import 'package:shiroha_quiz/data/repositories/question_repository.dart';
import 'package:shiroha_quiz/data/repositories/review_repository.dart';
import 'package:shiroha_quiz/domain/assets/asset_ref.dart';
import 'package:shiroha_quiz/domain/assets/library_file.dart';
import 'package:shiroha_quiz/domain/assets/sourced_asset_ref.dart';
import 'package:shiroha_quiz/domain/attempt/answer_attempt.dart';
import 'package:shiroha_quiz/domain/content/content_node.dart';
import 'package:shiroha_quiz/domain/content/rich_content.dart';
import 'package:shiroha_quiz/domain/question/question_draft_v2.dart';
import 'package:shiroha_quiz/domain/source/source_ref.dart';
import 'package:shiroha_quiz/services/ai_service.dart';
import 'package:shiroha_quiz/services/import_pipeline/import_pipeline_service.dart';
import 'package:shiroha_quiz/services/import_pipeline/import_task_coordinator.dart';
import 'package:shiroha_quiz/ui/dependencies/ai_dependencies_scope.dart';
import 'package:shiroha_quiz/ui/dependencies/practice_command_dependencies.dart';
import 'package:shiroha_quiz/ui/models/practice_question_view.dart';
import 'package:shiroha_quiz/ui/pages/practice_page.dart';
import 'package:shiroha_quiz/ui/widgets/markdown_extensions.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _SpyAiService extends Fake implements AiService {
  _SpyAiService({this.verdict = PracticeVerdict.correct, this.response});
  final Completer<PracticeJudgement>? response;
  final PracticeVerdict verdict;
  int practiceCalls = 0;
  @override
  Future<PracticeJudgement> judgePracticeText(
      String question, String standardAnswer, String userAnswer) async {
    practiceCalls++;
    if (response != null) return response!.future;
    return (verdict: verdict, feedback: 'Synthetic feedback');
  }

  int judgeAnswerCallCount = 0;
  @override
  Future<String> judgeAnswer(String stem, String standard, String user) async {
    judgeAnswerCallCount++;
    return 'Good answer';
  }
}

class _PhotoIngestion implements FileIngestionPort {
  @override
  Future<LibraryFile> ingest(
          {required String externalPath,
          required String displayName,
          String? mimeType}) async =>
      LibraryFile(
          fileId: 'evidence',
          displayName: displayName,
          mimeType: mimeType ?? 'image/png',
          sizeBytes: 1,
          sha256: 'a' * 64,
          storageKey: 'library/evidence',
          createdAt: DateTime.utc(2026));
}

class _PhotoDeletion implements LibraryFileDeletionPort {
  final deleted = <String>[];

  @override
  Future<LibraryFileDeletionResult> deleteLibraryFile(String fileId) async {
    deleted.add(fileId);
    return LibraryFileDeletionResult(
        fileId: fileId,
        projectReferenceCount: 0,
        conversationReferenceCount: 0,
        managedBytesCleanup: LibraryFileManagedBytesCleanup.deleted,
        parsedArtifactCleanup: LibraryFileParsedArtifactCleanup.notPresent);
  }
}

class _DelayedAttemptPort implements AnswerAttemptPersistencePort {
  final Completer<void> gate = Completer<void>();
  final List<AnswerAttempt> recorded = <AnswerAttempt>[];

  @override
  Future<void> recordAttempt(AnswerAttempt attempt) async {
    await gate.future;
    recorded.add(attempt);
  }
}

class _FakeEngineRepository extends Fake implements AiEngineRepository {}

class _FakeImportPipelineService extends Fake
    implements ImportPipelineService {}

class _FakeImportTaskCoordinator extends Fake
    implements ImportTaskCoordinator {}

class _FakeStudyQuestionQueryPort extends Fake
    implements StudyQuestionQueryPort {}

class _FakeAiAnswerProviderPort extends Fake implements AiAnswerProviderPort {}

class _FakeAiAnswerCommitPersistencePort extends Fake
    implements AiAnswerCommitPersistencePort {}

class _FakeExamMutationPersistence extends Fake
    implements ExamMutationPersistencePort {}

const _mapper = QuestionV2PersistenceMapper();
const _bankName = 'attempt_test_bank';
const _storageIdA = 'a3f9c2e4-5b6d-4e7f-8a9b-0c1d2e3f4a01';
const _storageIdB = 'a3f9c2e4-5b6d-4e7f-8a9b-0c1d2e3f4a02';

RichContent _text(String text) =>
    RichContent(nodes: <ContentNode>[TextNode(text)]);

QuestionDraftV2 _choiceDraft({
  required String questionId,
  required String correctOptionId,
}) {
  return QuestionDraftV2(
    questionId: questionId,
    kind: QuestionKind.singleChoice,
    stem: _text('Stem $questionId'),
    options: <QuestionOption>[
      QuestionOption(optionId: 'opt_a', label: 'A', content: _text('Option A')),
      QuestionOption(optionId: 'opt_b', label: 'B', content: _text('Option B')),
    ],
    answer: ChoiceAnswer(optionIds: <String>[correctOptionId]),
  );
}

Future<void> _insertTyped(
  Database db,
  QuestionDraftV2 draft, {
  required String storageId,
  String bank = _bankName,
}) async {
  final frozen = _mapper.freezeForWrite(
    storageId: storageId,
    bankName: bank,
    createdAt: 1000,
    draft: draft,
  );
  await db.insert('questions', frozen.questionRow);
  await db.insert('question_v2_payloads', frozen.payloadRow);
  await db.insert('review_states', <String, Object?>{
    'question_id': storageId,
    'state': 0,
    'difficulty': 5.0,
    'stability': 0.0,
    'last_review_time': 0,
    'next_review_time': 0,
    'reps': 0,
    'lapses': 0,
    'last_lapse_time': 0,
  });
}

/// Mirrors the composition-root wiring with the real test-database
/// repositories, replacing the page's former self-assembly fallback.
PracticeCommandDependencies _practiceCommands({
  RecordAnswerAttemptCommand? recordAttempt,
}) {
  return PracticeCommandDependencies(
    immediate: ImmediatePracticeCommand(
        PracticeConfirmationRepository(DatabaseHelper.instance.database)),
    questionMutation: QuestionMutationCommand(QuestionRepository.instance),
    practiceSessionMutation:
        PracticeSessionMutationCommand(QuestionRepository.instance),
    questionWriteMutation:
        QuestionWriteMutationCommand(QuestionRepository.instance),
    recordAttempt: recordAttempt ??
        RecordAnswerAttemptCommand(AnswerAttemptRepository.instance),
  );
}

Future<void> pumpUntilLoaded(
  WidgetTester tester, {
  String? bankName,
  bool usePrepared = false,
  bool immediate = false,
  AiService? ai,
  ThemeData? theme,
  PhotoAnswerCaptureLauncher? capture,
  PhotoAnswerSubmissionCommand? photoSubmission,
  List<Question>? initialQuestions,
}) async {
  final app = MaterialApp(
      theme: theme,
      home: PracticePage(
          bankName: bankName,
          bankImmediatePractice: immediate,
          usePreparedStudySession: usePrepared,
          photoAnswerCaptureLauncher: capture,
          initialQuestions: initialQuestions,
          practiceCommands: _practiceCommands()));
  await tester.pumpWidget(ai == null
      ? app
      : AiDependenciesScope(
          engineRepository: _FakeEngineRepository(),
          aiConfigService: const UnavailableAiConfigPresentationService(),
          aiService: ai,
          photoAnswerSubmission: photoSubmission,
          importPipelineService: _FakeImportPipelineService(),
          importTaskCoordinator: _FakeImportTaskCoordinator(),
          answerGenerationService: AiAnswerGenerationService(
            questionPort: _FakeStudyQuestionQueryPort(),
            providerPort: _FakeAiAnswerProviderPort(),
            idFactory: () => 'id',
            clock: () => DateTime.now(),
          ),
          answerCommitCommand: AiAnswerCommitCommand(
            persistencePort: _FakeAiAnswerCommitPersistencePort(),
          ),
          answerEntryGuard: AiAnswerEntryGuard(
            questionPort: _FakeStudyQuestionQueryPort(),
            clock: () => DateTime.now(),
          ),
          examMutationCommand:
              ExamMutationCommand(_FakeExamMutationPersistence()),
          child: app));
  for (var frame = 0; frame < 60; frame++) {
    await tester.pump();
    if (find
            .byKey(const ValueKey('practice-question-card'))
            .evaluate()
            .isNotEmpty ||
        find.byType(CircularProgressIndicator).evaluate().isEmpty) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump();
      return;
    }
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 25)),
    );
  }
  fail('PracticePage did not finish loading.');
}

Future<void> settle(WidgetTester tester) async {
  for (var frame = 0; frame < 20; frame++) {
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    await DatabaseHelper.deleteDatabaseFile();
    await DatabaseHelper.instance.database;
  });

  tearDown(() async {
    await DatabaseHelper.deleteDatabaseFile();
  });

  for (final profile in [
    (
      name: 'phone',
      size: const Size(390, 844),
      scale: 1.0,
      dark: false,
      keyboard: 280.0,
      manual: false
    ),
    (
      name: 'narrow large text',
      size: const Size(360, 720),
      scale: 1.6,
      dark: false,
      keyboard: 240.0,
      manual: false
    ),
    (
      name: 'dark large text with manual grades',
      size: const Size(360, 720),
      scale: 1.6,
      dark: true,
      keyboard: 240.0,
      manual: true
    ),
    (
      name: 'desktop',
      size: const Size(1024, 768),
      scale: 1.0,
      dark: false,
      keyboard: 0.0,
      manual: false
    ),
  ]) {
    testWidgets('P1 self-review controls stay reachable: ${profile.name}',
        (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = profile.size;
      tester.platformDispatcher.textScaleFactorTestValue = profile.scale;
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      addTearDown(tester.view.resetViewInsets);

      final spy = _SpyAiService();
      await tester.runAsync(() async {
        final db = await DatabaseHelper.instance.database;
        await _practiceCommands().immediate!.setPreferences(
            (strategy: PracticeStrategy.self, manualRating: false));
        await _insertTyped(
            db,
            QuestionDraftV2(
                questionId: 'layout',
                kind: QuestionKind.shortAnswer,
                stem: _text('Explain the result.'),
                answer: ContentAnswer(content: _text('Reference answer'))),
            storageId: _storageIdA);
      });
      await pumpUntilLoaded(tester,
          bankName: _bankName,
          immediate: true,
          ai: spy,
          theme: profile.dark ? ThemeData.dark() : ThemeData.light());
      if (profile.manual) {
        await tester.tap(find.byTooltip('练习设置'));
        await tester.pumpAndSettle();
        await tester.tap(find.byType(SwitchListTile));
        await tester.tap(find.text('保存'));
        await settle(tester);
      }

      final field = find.byType(TextField);
      await tester.ensureVisible(field);
      await tester.enterText(field, 'My answer');
      tester.view.viewInsets = FakeViewPadding(bottom: profile.keyboard);
      await settle(tester);

      // The simulated keyboard reserves pixels without painting a hit-test target.
      final visible = Rect.fromLTWH(
          0, 0, profile.size.width, profile.size.height - profile.keyboard);
      void expectReachable(Finder control) {
        expect(control.hitTestable(), findsOneWidget);
        final bounds = tester.getRect(control);
        expect(bounds.intersect(visible), bounds);
      }

      final reveal = find.widgetWithText(FilledButton, '核对答案');
      expectReachable(reveal);
      await tester.tap(reveal);
      await settle(tester);
      expect(tester.takeException(), isNull);
      final correct = find.widgetWithText(ChoiceChip, '正确');
      final incorrect = find.widgetWithText(ChoiceChip, '错误');
      final next = find.widgetWithText(FilledButton, '下一题');
      const labels = ['重来', '困难', '顺利', '极易'];
      if (profile.manual) {
        expect(next, findsNothing);
        for (final label in labels) {
          final grade = find.widgetWithText(TextButton, label);
          expect(tester.widget<TextButton>(grade).onPressed, isNull);
        }
      } else {
        expect(tester.widget<FilledButton>(next).onPressed, isNull);
      }
      expectReachable(incorrect);
      await tester.tap(incorrect);
      await settle(tester);
      expect(tester.widget<ChoiceChip>(incorrect).selected, isTrue);
      expectReachable(correct);
      await tester.tap(correct);
      await settle(tester);
      expect(tester.widget<ChoiceChip>(correct).selected, isTrue);
      if (profile.manual) {
        for (final label in labels) {
          final grade = find.widgetWithText(TextButton, label);
          expectReachable(grade);
          expect(tester.widget<TextButton>(grade).onPressed, isNotNull);
        }
        await tester.tap(find.widgetWithText(TextButton, '困难'));
      } else {
        expectReachable(next);
        await tester.tap(next);
      }
      await settle(tester);
      expect(tester.takeException(), isNull);
      expect(spy.practiceCalls, 0);
      expect(spy.judgeAnswerCallCount, 0);
      await tester.runAsync(() async {
        final db = await DatabaseHelper.instance.database;
        expect((await db.query('answer_attempts')).single['correctness'], 1);
        expect((await db.query('review_logs')).single['grade'],
            profile.manual ? 2 : 3);
      });
    });
  }

  testWidgets(
      'P1 fill: resume typed input and reveal, correct the local verdict, then record Good once',
      (tester) async {
    await tester.runAsync(() async {
      final db = await DatabaseHelper.instance.database;
      await _insertTyped(
          db,
          QuestionDraftV2(
              questionId: 'equivalent',
              kind: QuestionKind.fillBlank,
              stem: _text('One half'),
              options: const [],
              answer: ContentAnswer(content: _text('1/2'))),
          storageId: _storageIdA);
    });
    Future<void> reopen() async {
      await tester.pumpWidget(const SizedBox());
      await pumpUntilLoaded(tester, bankName: _bankName, immediate: true);
    }

    await reopen();
    await tester.enterText(find.byType(TextField), '0.5');
    await settle(tester);
    await reopen();
    expect(tester.widget<TextField>(find.byType(TextField)).controller!.text,
        '0.5');
    await tester.tap(find.text('核对答案'));
    await settle(tester);
    await reopen();
    expect(find.text('原判：错误'), findsOneWidget);
    await tester.tap(find.widgetWithText(ChoiceChip, '正确'));
    await settle(tester);
    await tester.runAsync(() async {
      final db = await DatabaseHelper.instance.database;
      expect(await db.query('answer_attempts'), isEmpty);
      expect(await db.query('review_logs'), isEmpty);
    });
    await tester.tap(find.text('下一题'));
    await settle(tester);
    await tester.runAsync(() async {
      final db = await DatabaseHelper.instance.database;
      expect((await db.query('answer_attempts')).single['correctness'], 1);
      expect((await db.query('review_logs')).single['grade'], 3);
      expect((await db.query('review_states')).single['reps'], 1);
      expect((await db.query('practice_confirmations')).single['original'],
          'incorrect');
      expect(await db.query('practice_pending'), isEmpty);
      expect(await QuestionRepository.instance.getPersistedWrongQuestions(),
          isEmpty);
    });
  });

  for (final legacy in [false, true]) {
    testWidgets(
        'P1 ${legacy ? 'legacy multiple' : 'typed single'} choice and optional manual grade',
        (tester) async {
      final spy = _SpyAiService();
      await tester.runAsync(() async {
        final db = await DatabaseHelper.instance.database;
        if (legacy) {
          await db.insert('questions', {
            'id': _storageIdA,
            'bank_name': _bankName,
            'type': 1,
            'content': 'Synthetic multi',
            'options': '["A. One","B. Two","C. Three"]',
            'standard_answer': '答案：A、C',
            'created_at': 100
          });
          await db.insert('review_states', {'question_id': _storageIdA});
        } else {
          await _insertTyped(db,
              _choiceDraft(questionId: 'typed-only', correctOptionId: 'opt_b'),
              storageId: _storageIdA);
          // The compatibility row deliberately disagrees with authoritative option IDs.
          await db.update('questions', {'standard_answer': 'A'},
              where: 'id=?', whereArgs: [_storageIdA]);
        }
      });
      await pumpUntilLoaded(tester,
          bankName: _bankName, immediate: true, ai: spy);
      await tester.tap(find.byTooltip('练习设置'));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(SwitchListTile));
      await tester.tap(find.text('保存'));
      await settle(tester);
      for (final index in legacy ? [0, 2] : [1]) {
        final option = find.byKey(ValueKey('practice-option-$index'));
        await tester.ensureVisible(option);
        await tester.tap(option);
        await settle(tester);
      }
      await tester.tap(find.text('核对答案'));
      await settle(tester);
      expect(find.text('原判：正确'), findsOneWidget);
      expect(find.text('下一题'), findsNothing);
      await tester.tap(find.text('困难'));
      await settle(tester);
      expect(spy.practiceCalls, 0);
      await tester.runAsync(() async {
        final db = await DatabaseHelper.instance.database;
        final attempt = (await db.query('answer_attempts')).single;
        expect(attempt['correctness'], 1);
        expect(
            attempt['answer_payload_json'],
            legacy
                ? AnswerAttemptPayload.legacyChoice(labels: ['A', 'C'])
                : AnswerAttemptPayload.choice(optionIds: ['opt_b']));
        expect((await db.query('review_logs')).single['grade'], 2);
      });
    });
  }
  for (final (strategy, verdict) in [
    for (final strategy in PracticeStrategy.values)
      (strategy, PracticeVerdict.correct),
    (PracticeStrategy.smart, PracticeVerdict.partial),
    (PracticeStrategy.smart, PracticeVerdict.failed),
  ]) {
    testWidgets(
        'P1 short answer ${strategy.name}/${verdict.name}: explicit correction, automatic Again and blank skip',
        (tester) async {
      final spy = _SpyAiService(verdict: verdict);
      await tester.runAsync(() async {
        final db = await DatabaseHelper.instance.database;
        await _practiceCommands()
            .immediate!
            .setPreferences((strategy: strategy, manualRating: false));
        await _insertTyped(
            db,
            QuestionDraftV2(
                questionId: 'short',
                kind: QuestionKind.shortAnswer,
                stem: _text('Synthetic question'),
                options: const [],
                answer: ContentAnswer(content: _text('reference'))),
            storageId: _storageIdA);
      });
      await pumpUntilLoaded(tester,
          bankName: _bankName, immediate: true, ai: spy);
      await tester.enterText(find.byType(TextField), 'Synthetic answer');
      await settle(tester);
      await tester.tap(
          find.text(strategy == PracticeStrategy.smart ? '提交给 AI 判题' : '核对答案'));
      await settle(tester);
      expect(spy.practiceCalls, strategy == PracticeStrategy.smart ? 1 : 0);
      expect(spy.judgeAnswerCallCount, 0);
      if (verdict != PracticeVerdict.correct ||
          strategy != PracticeStrategy.smart) {
        expect(
            tester
                .widget<FilledButton>(find.widgetWithText(FilledButton, '下一题'))
                .onPressed,
            isNull);
        await tester.runAsync(() async {
          final db = await DatabaseHelper.instance.database;
          expect(await db.query('answer_attempts'), isEmpty);
          expect(await db.query('review_logs'), isEmpty);
        });
      }
      await tester.tap(find.widgetWithText(ChoiceChip, '错误'));
      await settle(tester);
      await tester.tap(find.text('下一题'));
      await settle(tester);
      expect(tester.widget<TextField>(find.byType(TextField)).controller!.text,
          isEmpty);
      await tester.tap(find.text('跳过'));
      await settle(tester);
      await tester.runAsync(() async {
        final db = await DatabaseHelper.instance.database;
        expect((await db.query('answer_attempts')).single['correctness'], 0);
        expect((await db.query('review_logs')).single['grade'], 1);
        expect((await db.query('review_states')).single['lapses'], 1);
        expect(
            (await QuestionRepository.instance.getPersistedWrongQuestions())
                .single
                .storageId,
            _storageIdA);
      });
    });
  }
  testWidgets(
      'repair: bank variants expose discard and save without any formal records',
      (tester) async {
    final previews = [
      for (final id in ['preview_discard', 'preview_keep'])
        LegacyPersistedQuestion(
            question: Question(
                id: id,
                type: 0,
                content: id,
                options: '["A. One","B. Two"]',
                answer: 'A',
                createdAt: 1,
                bankName: _bankName)),
    ];
    // Enter the same queue-consumption path as variants appended by the generator.
    ReviewEngineService().initPreparedStudySession(previews);
    await pumpUntilLoaded(tester,
        bankName: _bankName, immediate: true, usePrepared: true);
    for (final action in ['丢弃', '收入题库']) {
      await tester.tap(find.byKey(const ValueKey('practice-option-0')));
      await tester.pump();
      await tester.tap(find.text('查看答案'));
      await tester.pump();
      expect(find.text('下一题'), findsNothing);
      await tester.tap(find.text(action));
      await settle(tester);
    }
    await tester.runAsync(() async {
      final db = await DatabaseHelper.instance.database;
      expect((await db.query('questions')).single['id'], 'keep');
      for (final table in [
        'answer_attempts',
        'practice_pending',
        'review_logs'
      ]) {
        expect(await db.query(table), isEmpty, reason: table);
      }
      expect((await db.query('review_states')).single['reps'], 0);
    });
  });

  for (final resolvable in [true, false]) {
    testWidgets('repair: typed multi-option key resolvable=$resolvable',
        (tester) async {
      final options =
          _choiceDraft(questionId: 'multi', correctOptionId: 'opt_a').options;
      await tester.runAsync(() async {
        final db = await DatabaseHelper.instance.database;
        await _insertTyped(
            db,
            QuestionDraftV2(
                questionId: 'multi',
                kind: QuestionKind.singleChoice,
                stem: _text('Select all'),
                options: options,
                answer: ChoiceAnswer(
                    optionIds: ['opt_a', resolvable ? 'opt_b' : 'unknown'])),
            storageId: _storageIdA);
      });
      await pumpUntilLoaded(tester, bankName: _bankName, immediate: true);
      for (final index in [0, 1]) {
        final tile = find.byKey(ValueKey('practice-option-$index'));
        await tester.ensureVisible(tile);
        await tester.tap(tile);
        await settle(tester);
      }
      await tester.tap(find.text('核对答案'));
      await settle(tester);
      expect(find.text(resolvable ? '原判：正确' : '请对照标准答案自评'), findsOneWidget);
      if (!resolvable) {
        expect(
            tester
                .widget<FilledButton>(find.widgetWithText(FilledButton, '下一题'))
                .onPressed,
            isNull);
        await tester.tap(find.widgetWithText(ChoiceChip, '正确'));
        await settle(tester);
      }
      await tester.tap(find.text('下一题'));
      await settle(tester);
      await tester.runAsync(() async {
        final db = await DatabaseHelper.instance.database;
        final attempt = (await db.query('answer_attempts')).single;
        expect(attempt['answer_payload_json'],
            AnswerAttemptPayload.choice(optionIds: ['opt_a', 'opt_b']));
        expect(attempt['correctness'], 1);
      });
    });
  }

  test(
      'legacy multiple-choice accepts stored labels and rejects ambiguous keys',
      () {
    Set<String> keyFor(String answer) =>
        PracticeQuestionViewAdapter.fromLegacyQuestion(Question(
                type: 1,
                options: '["A. one","B. two","C. three","D. four"]',
                content: 'Synthetic choice',
                answer: answer,
                createdAt: 0,
                bankName: _bankName))
            .choiceKey;
    for (final answer in ['答案：A、C', 'A C', 'CA']) {
      expect(keyFor(answer), {'A', 'C'});
    }
    for (final answer in ['A、A', 'A E', 'bad']) {
      expect(keyFor(answer), isEmpty);
    }
  });

  test('legacy text judgement preserves formulas and textual tables', () {
    PracticeQuestionView legacy(String stem, String answer) =>
        PracticeQuestionViewAdapter.fromLegacyQuestion(Question(
            type: 3,
            content: stem,
            answer: answer,
            createdAt: 0,
            bankName: _bankName));
    const math = r'\(x^2\)';
    const table = '|a|b|\n|1|2|';
    expect(legacy(math, table).canJudgeShortAnswerAsText, isTrue);
    expect(legacy(table, math).comparableAnswer, math);
    for (final missing in [
      '见[图片]',
      '[表格]',
      '见 ![图](sandbox://practice/ref.png)'
    ]) {
      expect(legacy(missing, math).canJudgeShortAnswerAsText, isFalse);
      expect(legacy(math, missing).comparableAnswer, isNull);
    }
    final typed = PracticeQuestionViewAdapter.fromPersisted(
        TypedPersistedQuestion(
            storageId: 'typed-literal',
            bankName: _bankName,
            createdAt: 0,
            draft: QuestionDraftV2(
                questionId: 'typed-literal',
                kind: QuestionKind.shortAnswer,
                stem: _text('[图片]'),
                answer: ContentAnswer(content: _text('[图片]')))));
    expect(typed.canJudgeShortAnswerAsText, isTrue);
    expect(typed.comparableAnswer, '[图片]');
  });

  for (final type in [2, 3]) {
    testWidgets(
        'legacy image in ${type == 2 ? 'fill reference' : 'short-answer stem'} requires manual judgement',
        (tester) async {
      const diagram = '![图示](sandbox://practice/ref.png)';
      final stub = _SpyAiService();
      await tester.runAsync(() async {
        final db = await DatabaseHelper.instance.database;
        await db.insert('questions', {
          'id': _storageIdA,
          'bank_name': _bankName,
          'type': type,
          'content': type == 3 ? '按图作答 $diagram' : '给出结果',
          'standard_answer': type == 2 ? diagram : '参考说明',
          'created_at': 100
        });
        await db.insert('review_states', {'question_id': _storageIdA});
      });
      await pumpUntilLoaded(tester,
          bankName: _bankName, immediate: true, ai: stub);
      await tester.enterText(find.byType(TextField), '用户解答');
      await settle(tester);
      expect(find.text('提交给 AI 判题'), findsNothing);
      await tester.tap(find.text('核对答案'));
      await settle(tester);
      expect(stub.practiceCalls, 0);
      expect(stub.judgeAnswerCallCount, 0);
      expect(find.text('请对照标准答案自评'), findsOneWidget);
      expect(
          find.byWidgetPredicate((widget) =>
              widget is SandboxImageWidget &&
              widget.uri.toString() == 'sandbox://practice/ref.png'),
          findsOneWidget);
      expect(
          tester
              .widget<FilledButton>(find.widgetWithText(FilledButton, '下一题'))
              .onPressed,
          isNull);
      await tester.tap(find.widgetWithText(ChoiceChip, '正确'));
      await settle(tester);
      await tester.tap(find.text('下一题'));
      await settle(tester);
      await tester.runAsync(() async {
        final db = await DatabaseHelper.instance.database;
        expect((await db.query('answer_attempts')).single['correctness'], 1);
        expect((await db.query('review_logs')).single['grade'], 3);
        expect((await db.query('practice_confirmations')).single['original'],
            'none');
      });
    });
  }

  test('repair: automated judgement requires a complete readable reference',
      () {
    final missing = PracticeQuestionViewAdapter.fromLegacyQuestion(
        const Question(
            type: 2,
            content: 'Synthetic fill',
            answer: '暂无答案',
            createdAt: 0,
            bankName: _bankName));
    expect(missing.comparableAnswer, isNull);
    final image =
        RichContent(nodes: [ImageNode(sourceId: 's', localAssetId: 'img')]);
    final q = QuestionDraftV2(
        questionId: 'image-key',
        kind: QuestionKind.shortAnswer,
        stem: _text('Explain'),
        answer: ContentAnswer(content: image),
        sourceRefs: [
          SourceRef.document(sourceId: 's')
        ],
        assetRefs: [
          SourcedAssetRef(
              sourceId: 's',
              asset: AssetRef(assetId: 'img', kind: AssetKind.image))
        ]);
    final view = PracticeQuestionViewAdapter.fromPersisted(
        TypedPersistedQuestion(
            storageId: 'q', bankName: _bankName, createdAt: 0, draft: q));
    expect(view.canJudgeShortAnswerAsText, isFalse);
    expect(view.typedAnswer, image);
  });

  testWidgets(
      'repair: legacy wrong-book item without FSRS resumes and creates its first state on confirmation',
      (tester) async {
    await tester.runAsync(() async {
      final db = await DatabaseHelper.instance.database;
      await _insertTyped(db,
          _choiceDraft(questionId: 'orphan-state', correctOptionId: 'opt_b'),
          storageId: _storageIdA);
      await db.delete('review_states');
      await AnswerAttemptRepository.instance.recordAttempt(AnswerAttempt(
          attemptId: 'old',
          questionId: _storageIdA,
          sessionKind: AnswerAttemptSessionKind.normal,
          modality: AnswerAttemptModality.choice,
          answerPayloadJson: AnswerAttemptPayload.choice(optionIds: ['opt_a']),
          correctness: false,
          answeredAt: 10));
    });
    const bank = '🔥 全局错题本';
    await pumpUntilLoaded(tester, bankName: bank, immediate: true);
    await tester.tap(find.byKey(const ValueKey('practice-option-1')));
    await settle(tester);
    await tester.tap(find.text('核对答案'));
    await settle(tester);
    await tester.pumpWidget(const SizedBox());
    await pumpUntilLoaded(tester, bankName: bank, immediate: true);
    expect(find.text('原判：正确'), findsOneWidget);
    await tester.runAsync(() async => expect(
        await (await DatabaseHelper.instance.database).query('review_states'),
        isEmpty));
    await tester.tap(find.text('下一题'));
    await settle(tester);
    await tester.runAsync(() async {
      final db = await DatabaseHelper.instance.database;
      expect((await db.query('review_states')).single['reps'], 1);
      expect((await db.query('review_logs')).single['grade'], 3);
      expect(await db.query('answer_attempts'), hasLength(2));
      expect(
          (await QuestionRepository.instance.getPersistedWrongQuestions())
              .single
              .storageId,
          _storageIdA);
    });
  });

  testWidgets(
      'repair: replay from an older page does not consume a queue or enqueue a second Again',
      (tester) async {
    await tester.runAsync(() async {
      final db = await DatabaseHelper.instance.database;
      for (final id in [_storageIdA, _storageIdB]) {
        await _insertTyped(
            db, _choiceDraft(questionId: id, correctOptionId: 'opt_b'),
            storageId: id);
      }
    });
    await pumpUntilLoaded(tester, bankName: _bankName, immediate: true);
    await tester.tap(find.byKey(const ValueKey('practice-option-0')));
    await settle(tester);
    await tester.tap(find.text('核对答案'));
    await settle(tester);
    final page = tester.element(find.byType(PracticePage));
    unawaited(Navigator.of(page).push<void>(MaterialPageRoute(
        builder: (_) => PracticePage(
            bankName: _bankName,
            bankImmediatePractice: true,
            practiceCommands: _practiceCommands()))));
    await settle(tester);
    await tester.pumpAndSettle();
    expect(find.text('原判：错误'), findsOneWidget);
    await tester.tap(find.text('下一题'));
    await settle(tester);
    expect(find.text('核对答案'), findsOneWidget);
    await tester.tap(find.byTooltip('退出练习'));
    await tester.pumpAndSettle();
    expect(find.text('原判：错误'), findsOneWidget);
    await tester.tap(find.text('下一题'));
    await settle(tester);
    expect(find.textContaining('本题已在其他练习中确认'), findsOneWidget);
    await tester.runAsync(() async {
      final db = await DatabaseHelper.instance.database;
      expect(await db.query('answer_attempts'), hasLength(1));
      expect((await db.query('review_logs')).single['grade'], 1);
    });
  });

  testWidgets(
      'repair: a late AI verdict never settles a different editor value',
      (tester) async {
    final response = Completer<PracticeJudgement>();
    final spy = _SpyAiService(response: response);
    await tester.runAsync(() async {
      final db = await DatabaseHelper.instance.database;
      await _insertTyped(
          db,
          QuestionDraftV2(
              questionId: 'short',
              kind: QuestionKind.shortAnswer,
              stem: _text('Explain'),
              answer: ContentAnswer(content: _text('Reference'))),
          storageId: _storageIdA);
    });
    await pumpUntilLoaded(tester,
        bankName: _bankName, immediate: true, ai: spy);
    await tester.enterText(find.byType(TextField), 'first');
    await settle(tester);
    await tester.tap(find.text('提交给 AI 判题'));
    await tester.pump();
    final field = tester.widget<TextField>(find.byType(TextField));
    expect(field.readOnly, isTrue);
    // Model an already-dispatched editing update preceding the read-only rebuild.
    field.controller!.text = 'newer';
    field.onChanged!('newer');
    response
        .complete((verdict: PracticeVerdict.correct, feedback: 'for first'));
    await settle(tester);
    expect(spy.practiceCalls, 1);
    expect(find.text('原判：正确'), findsNothing);
    expect(find.text('提交给 AI 判题'), findsOneWidget);
    await tester.runAsync(() async {
      final draft =
          await _practiceCommands().immediate!.pending(_bankName, null);
      expect(draft!.payload, AnswerAttemptPayload.text(text: 'newer'));
      expect(draft.revealed, isFalse);
      expect(draft.finalCorrect, isNull);
    });
  });

  testWidgets(
      'repair: resuming smart judgement preserves the global self strategy for the next question',
      (tester) async {
    final spy = _SpyAiService();
    await tester.runAsync(() async {
      final db = await DatabaseHelper.instance.database;
      for (final id in [_storageIdA, _storageIdB]) {
        await _insertTyped(
            db,
            QuestionDraftV2(
                questionId: id,
                kind: QuestionKind.shortAnswer,
                stem: _text(id),
                answer: ContentAnswer(content: _text('Reference'))),
            storageId: id);
      }
    });
    await pumpUntilLoaded(tester,
        bankName: _bankName, immediate: true, ai: spy);
    await tester.enterText(find.byType(TextField), 'Saved input');
    await settle(tester);
    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(() => _practiceCommands().immediate!.setPreferences(
        (strategy: PracticeStrategy.self, manualRating: false)));
    await pumpUntilLoaded(tester,
        bankName: _bankName, immediate: true, ai: spy);
    await tester.tap(find.text('提交给 AI 判题'));
    await settle(tester);
    await tester.tap(find.text('下一题'));
    await settle(tester);
    await tester.enterText(find.byType(TextField), 'Next input');
    await settle(tester);
    await tester.tap(find.text('核对答案'));
    await settle(tester);
    expect(find.text('请对照标准答案自评'), findsOneWidget);
    expect(spy.practiceCalls, 1);
  });

  testWidgets(
      'repair: cancelled or failed photo submission preserves the text draft until a successful retry',
      (tester) async {
    final spy = _SpyAiService();
    final deletion = _PhotoDeletion();
    late final PhotoAnswerSubmissionCommand submission;
    await tester.runAsync(() async {
      final db = await DatabaseHelper.instance.database;
      await _insertTyped(
          db,
          QuestionDraftV2(
              questionId: 'short',
              kind: QuestionKind.shortAnswer,
              stem: _text('Explain'),
              answer: ContentAnswer(content: _text('Reference'))),
          storageId: _storageIdA);
      await _practiceCommands().immediate!.setPreferences(
          (strategy: PracticeStrategy.self, manualRating: false));
      submission = PhotoAnswerSubmissionCommand(
          ingestion: _PhotoIngestion(),
          attempts:
              RecordAnswerAttemptCommand(AnswerAttemptRepository.instance),
          deletion: deletion,
          diagnostic: (_) {});
    });
    var accept = false;
    Future<void> open() => pumpUntilLoaded(tester,
        bankName: _bankName,
        immediate: true,
        ai: spy,
        photoSubmission: submission,
        capture: (_, __, view) async => accept
            ? ConfirmedPhotoAnswer(
                request: PhotoAnswerJudgementRequest(
                    imagePath: 'synthetic',
                    imageName: 'sample.png',
                    kind: PhotoAnswerQuestionKind.shortAnswer,
                    question: view.photoAnswerQuestion!,
                    standardAnswer: view.photoAnswerStandardAnswer!),
                result: const PhotoAnswerJudgementResult(
                    decision: PhotoAnswerDecision.correct,
                    transcription: 'Image',
                    feedback: 'Synthetic'))
            : null);
    await open();
    await tester.enterText(find.byType(TextField), 'Saved text');
    await settle(tester);
    final photo = find.byKey(const ValueKey('subjective-answer-photo-action'));
    await tester.ensureVisible(photo);
    await tester.tap(photo);
    await settle(tester);
    await tester.pumpWidget(const SizedBox());
    await open();
    expect(tester.widget<TextField>(find.byType(TextField)).controller!.text,
        'Saved text');
    accept = true;
    await tester.runAsync(() async {
      final db = await DatabaseHelper.instance.database;
      await db.execute('''CREATE TEMP TRIGGER fail_remove_draft
          BEFORE DELETE ON practice_pending BEGIN SELECT RAISE(ABORT, 'test'); END''');
    });
    await tester.ensureVisible(photo);
    await tester.tap(photo);
    await settle(tester);
    expect(deletion.deleted, ['evidence']);
    await tester.runAsync(() async {
      final db = await DatabaseHelper.instance.database;
      expect(await db.query('answer_attempts'), isEmpty);
      expect((await db.query('practice_pending')).single['payload'],
          AnswerAttemptPayload.text(text: 'Saved text'));
      await db.execute('DROP TRIGGER fail_remove_draft');
    });
    await tester.ensureVisible(photo);
    await tester.tap(photo);
    await settle(tester);
    expect(find.byKey(const ValueKey('practice-grade-bar')), findsOneWidget);
    expect(spy.practiceCalls, 0);
    await tester.runAsync(() async {
      final db = await DatabaseHelper.instance.database;
      expect((await db.query('answer_attempts')).single['modality'], 'image');
      expect(await db.query('practice_pending'), isEmpty);
      expect(await db.query('review_logs'), isEmpty);
    });
  });

  testWidgets(
      'Scenario A: User answers incorrectly -> reveals answer -> exits without FSRS rating -> AnswerAttempt is durable and question appears in wrong stats',
      (tester) async {
    await tester.runAsync(() async {
      final db = await DatabaseHelper.instance.database;
      await _insertTyped(
        db,
        _choiceDraft(questionId: 'q-a', correctOptionId: 'opt_a'),
        storageId: _storageIdA,
      );

      final reviewRepo = ReviewRepository.instance;
      var dashboard = await reviewRepo.getDashboardData(1000, 0);
      expect(dashboard['wrongCount'], 0);
    });

    await pumpUntilLoaded(tester, bankName: _bankName);

    // Select Option B (which is incorrect)
    await tester.tap(find.byKey(const ValueKey<String>('practice-option-1')));
    await settle(tester);

    // Click "查看答案"
    await tester
        .tap(find.byKey(const ValueKey<String>('practice-reveal-answer')));
    await settle(tester);

    // Verify answer is revealed
    expect(find.byKey(const ValueKey<String>('practice-grade-bar')),
        findsOneWidget);

    await tester.runAsync(() async {
      // Verify the database BEFORE submitting any FSRS grade
      final attemptRepo = AnswerAttemptRepository.instance;
      final attempts = await attemptRepo.getAttemptsForQuestion(_storageIdA);
      expect(attempts, hasLength(1));
      expect(attempts.first.correctness, false);
      expect(attempts.first.sessionKind, AnswerAttemptSessionKind.normal);
      expect(attempts.first.modality, AnswerAttemptModality.choice);

      // Verify ReviewState is still unreviewed (state = 0, reps = 0, lapses = 0)
      final db = await DatabaseHelper.instance.database;
      final reviewStateRows = await db.query(
        'review_states',
        where: 'question_id = ?',
        whereArgs: <Object?>[_storageIdA],
      );
      expect(reviewStateRows.first['state'], 0);
      expect(reviewStateRows.first['reps'], 0);
      expect(reviewStateRows.first['lapses'], 0);

      // Crucial check: dashboard wrongCount and wrong-book queries include this question!
      final reviewRepo = ReviewRepository.instance;
      final dashboard = await reviewRepo.getDashboardData(1000, 0);
      expect(dashboard['wrongCount'], 1);

      final wrongQuestions =
          await QuestionRepository.instance.getPersistedWrongQuestions();
      expect(wrongQuestions, hasLength(1));
      expect(wrongQuestions.first.storageId, _storageIdA);

      final wrongBankStats = await reviewRepo.getBankStats('🔥 全局错题本', 1000);
      expect(wrongBankStats['total'], 1);
    });
  });

  test('Scenario B: First Again on new question increments lapses from 0 to 1',
      () async {
    final db = await DatabaseHelper.instance.database;
    await _insertTyped(
      db,
      _choiceDraft(questionId: 'q-b', correctOptionId: 'opt_a'),
      storageId: _storageIdB,
    );

    // Verify initial lapses = 0, reps = 0
    var rows = await db.query(
      'review_states',
      where: 'question_id = ?',
      whereArgs: <Object?>[_storageIdB],
    );
    expect(rows.first['lapses'], 0);
    expect(rows.first['reps'], 0);

    // Submit review with grade = 1 (Again)
    await ReviewEngineService().submitReview(_storageIdB, 1);

    rows = await db.query(
      'review_states',
      where: 'question_id = ?',
      whereArgs: <Object?>[_storageIdB],
    );
    expect(rows.first['lapses'], 1);
    expect(rows.first['reps'], 1);
    expect(rows.first['state'], 1);
    expect((rows.first['last_lapse_time'] as num) > 0, isTrue);
  });

  testWidgets(
      'Scenario C & D: Double reveal prevented, and requeue allows new attempt on same question',
      (tester) async {
    await tester.runAsync(() async {
      final db = await DatabaseHelper.instance.database;
      await _insertTyped(
        db,
        _choiceDraft(questionId: 'q-cd', correctOptionId: 'opt_a'),
        storageId: _storageIdA,
      );
    });

    await pumpUntilLoaded(tester, bankName: _bankName);

    // Select Option B (incorrect)
    await tester.tap(find.byKey(const ValueKey<String>('practice-option-1')));
    await settle(tester);

    // Click "查看答案"
    await tester
        .tap(find.byKey(const ValueKey<String>('practice-reveal-answer')));
    await settle(tester);

    await tester.runAsync(() async {
      final attemptRepo = AnswerAttemptRepository.instance;
      final attempts = await attemptRepo.getAttemptsForQuestion(_storageIdA);
      expect(attempts, hasLength(1));
    });

    // Submit grade "重来" (1) -> triggers requeue
    await tester.tap(find.text('重来'));
    await settle(tester);

    // Question re-appears in practice queue!
    expect(find.byKey(const ValueKey<String>('practice-reveal-answer')),
        findsOneWidget);

    // Select Option A (correct this time)
    await tester.tap(find.byKey(const ValueKey<String>('practice-option-0')));
    await settle(tester);

    // Reveal answer again
    await tester
        .tap(find.byKey(const ValueKey<String>('practice-reveal-answer')));
    await settle(tester);

    await tester.runAsync(() async {
      // Verify 2nd attempt was recorded append-only
      final attemptRepo = AnswerAttemptRepository.instance;
      final attempts = await attemptRepo.getAttemptsForQuestion(_storageIdA);
      expect(attempts, hasLength(2));
      expect(attempts[0].correctness, false);
      expect(attempts[1].correctness, true);
    });
  });

  testWidgets(
      'Scenario G: Preview mode creates zero AnswerAttempt and zero ReviewState writes',
      (tester) async {
    final previewQ = Question(
      id: 'preview_1',
      type: 0,
      content: 'Preview Question',
      options: '["A. Yes", "B. No"]',
      answer: 'A',
      createdAt: 1000,
      bankName: 'Preview Bank',
    );

    await pumpUntilLoaded(tester, initialQuestions: <Question>[previewQ]);

    // Select Option A
    await tester.tap(find.byKey(const ValueKey<String>('practice-option-0')));
    await settle(tester);

    // Click "查看答案"
    await tester
        .tap(find.byKey(const ValueKey<String>('practice-reveal-answer')));
    await settle(tester);

    await tester.runAsync(() async {
      // Verify zero AnswerAttempt in database
      final attemptRepo = AnswerAttemptRepository.instance;
      final attempts = await attemptRepo.getAttemptsForQuestion('preview_1');
      expect(attempts, isEmpty);
    });
  });

  testWidgets(
      'Scenario H: Focused practice session records sessionKind=focused',
      (tester) async {
    await tester.runAsync(() async {
      final db = await DatabaseHelper.instance.database;
      await _insertTyped(
        db,
        _choiceDraft(questionId: 'q-focused', correctOptionId: 'opt_a'),
        storageId: _storageIdA,
      );

      ReviewEngineService().initPreparedStudySession(
        <PersistedQuestion>[
          TypedPersistedQuestion(
            storageId: _storageIdA,
            draft:
                _choiceDraft(questionId: 'q-focused', correctOptionId: 'opt_a'),
            bankName: _bankName,
            createdAt: 1000,
          ),
        ],
      );
    });

    await pumpUntilLoaded(tester, usePrepared: true);

    // Select Option A (correct)
    await tester.tap(find.byKey(const ValueKey<String>('practice-option-0')));
    await settle(tester);

    // Click "查看答案"
    await tester
        .tap(find.byKey(const ValueKey<String>('practice-reveal-answer')));
    await settle(tester);

    await tester.runAsync(() async {
      final attemptRepo = AnswerAttemptRepository.instance;
      final attempts = await attemptRepo.getAttemptsForQuestion(_storageIdA);
      expect(attempts, hasLength(1));
      expect(attempts.first.sessionKind, AnswerAttemptSessionKind.focused);
      expect(attempts.first.correctness, true);
    });
  });

  testWidgets(
      'Scenario E & F: Subjective text attempts: non-empty writes attempt (correctness null), empty text direct reveal writes zero attempt',
      (tester) async {
    await tester.runAsync(() async {
      final db = await DatabaseHelper.instance.database;
      // Insert subjective question (options empty)
      await _insertTyped(
        db,
        QuestionDraftV2(
          questionId: 'q-subj-1',
          kind: QuestionKind.shortAnswer,
          stem: _text('Subjective Question 1'),
          options: const <QuestionOption>[],
          answer: ContentAnswer(content: _text('Standard Answer')),
        ),
        storageId: _storageIdA,
      );
      await _insertTyped(
        db,
        QuestionDraftV2(
          questionId: 'q-subj-2',
          kind: QuestionKind.shortAnswer,
          stem: _text('Subjective Question 2'),
          options: const <QuestionOption>[],
          answer: ContentAnswer(content: _text('Standard Answer 2')),
        ),
        storageId: _storageIdB,
      );
    });

    await pumpUntilLoaded(tester, bankName: _bankName);

    // Question 1: Enter non-empty text, then "查看答案并自评"
    await tester.enterText(find.byType(TextField), 'My subjective answer text');
    await settle(tester);

    await tester.tap(find.text('查看答案并自评'));
    await settle(tester);

    await tester.runAsync(() async {
      final attemptRepo = AnswerAttemptRepository.instance;
      final attempts = await attemptRepo.getAttemptsForQuestion(_storageIdA);
      expect(attempts, hasLength(1));
      expect(attempts.first.modality, AnswerAttemptModality.text);
      expect(attempts.first.correctness, isNull);
      expect(attempts.first.answerPayloadJson,
          contains('My subjective answer text'));
    });

    // Rate Good (3) to advance to Question 2
    await tester.tap(find.text('顺利'));
    await settle(tester);

    // Question 2: Leave text empty, click "查看答案并自评"
    await tester.tap(find.text('查看答案并自评'));
    await settle(tester);

    await tester.runAsync(() async {
      final attemptRepo = AnswerAttemptRepository.instance;
      final attempts2 = await attemptRepo.getAttemptsForQuestion(_storageIdB);
      // Empty text direct reveal must NOT create fake attempt!
      expect(attempts2, isEmpty);
    });
  });

  testWidgets(
      'Subjective AI evaluation path: popping page while attempt persistence is pending cancels AI call and prevents setState on unmounted widget',
      (tester) async {
    final spyAi = _SpyAiService();
    final delayedPort = _DelayedAttemptPort();
    final command = RecordAnswerAttemptCommand(delayedPort);

    await tester.runAsync(() async {
      final db = await DatabaseHelper.instance.database;
      await _insertTyped(
        db,
        QuestionDraftV2(
          questionId: 'q-subj-race',
          kind: QuestionKind.shortAnswer,
          stem: _text('Subjective Race Question'),
          options: const <QuestionOption>[],
          answer: ContentAnswer(content: _text('Standard Answer')),
        ),
        storageId: _storageIdA,
      );
    });

    final navigatorKey = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      AiDependenciesScope(
        engineRepository: _FakeEngineRepository(),
        aiConfigService: const UnavailableAiConfigPresentationService(),
        aiService: spyAi,
        importPipelineService: _FakeImportPipelineService(),
        importTaskCoordinator: _FakeImportTaskCoordinator(),
        answerGenerationService: AiAnswerGenerationService(
          questionPort: _FakeStudyQuestionQueryPort(),
          providerPort: _FakeAiAnswerProviderPort(),
          idFactory: () => 'id',
          clock: () => DateTime.now(),
        ),
        answerCommitCommand: AiAnswerCommitCommand(
          persistencePort: _FakeAiAnswerCommitPersistencePort(),
        ),
        answerEntryGuard: AiAnswerEntryGuard(
          questionPort: _FakeStudyQuestionQueryPort(),
          clock: () => DateTime.now(),
        ),
        examMutationCommand:
            ExamMutationCommand(_FakeExamMutationPersistence()),
        child: MaterialApp(
          navigatorKey: navigatorKey,
          home: Builder(
            builder: (context) => ElevatedButton(
              onPressed: () {
                Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => PracticePage(
                      bankName: _bankName,
                      practiceCommands:
                          _practiceCommands(recordAttempt: command),
                    ),
                  ),
                );
              },
              child: const Text('Open Practice'),
            ),
          ),
        ),
      ),
    );

    // Open PracticePage
    await tester.tap(find.text('Open Practice'));
    for (var frame = 0; frame < 60; frame++) {
      await tester.pump();
      if (find.byType(CircularProgressIndicator).evaluate().isEmpty &&
          find.byType(TextField).evaluate().isNotEmpty) {
        break;
      }
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
    }

    expect(find.byType(TextField), findsOneWidget);

    // Enter answer text
    await tester.enterText(find.byType(TextField), 'My subjective race answer');
    await settle(tester);

    // Tap "呼叫 AI 助教判卷"
    await tester.tap(find.text('呼叫 AI 助教判卷'));
    await tester.pump(); // Start execution until await delayedPort.gate.future

    // Pop the PracticePage while persistence is in-flight
    navigatorKey.currentState!.pop();
    await settle(tester);

    // Release delayed persistence
    delayedPort.gate.complete();
    await settle(tester);

    // Assert: No unhandled Flutter exception occurred, AI was NOT called, attempt was recorded
    expect(tester.takeException(), isNull);
    expect(spyAi.judgeAnswerCallCount, 0);
    expect(delayedPort.recorded, hasLength(1));
    expect(delayedPort.recorded.first.questionId, _storageIdA);
  });

  testWidgets(
      'Grade submission path: popping page while FSRS grade persistence is pending completes durable write but prevents requeue and post-dispose setState',
      (tester) async {
    final gradeGate = Completer<void>();

    await tester.runAsync(() async {
      final db = await DatabaseHelper.instance.database;
      await _insertTyped(
        db,
        _choiceDraft(questionId: 'q-grade-race', correctOptionId: 'opt_a'),
        storageId: _storageIdA,
      );
    });

    final navigatorKey = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: navigatorKey,
        home: Builder(
          builder: (context) => ElevatedButton(
            onPressed: () {
              Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => PracticePage(
                    bankName: _bankName,
                    practiceCommands: _practiceCommands(),
                    submitReviewOverride: (questionId, grade) async {
                      await gradeGate.future;
                      await ReviewEngineService()
                          .submitReview(questionId, grade);
                    },
                  ),
                ),
              );
            },
            child: const Text('Open Practice'),
          ),
        ),
      ),
    );

    // Open PracticePage
    await tester.tap(find.text('Open Practice'));
    for (var frame = 0; frame < 60; frame++) {
      await tester.pump();
      if (find.byType(CircularProgressIndicator).evaluate().isEmpty &&
          find
              .byKey(const ValueKey<String>('practice-option-0'))
              .evaluate()
              .isNotEmpty) {
        break;
      }
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
    }

    expect(find.byKey(const ValueKey<String>('practice-option-0')),
        findsOneWidget);

    // Select Option A
    await tester.tap(find.byKey(const ValueKey<String>('practice-option-0')));
    await settle(tester);

    // Click "查看答案"
    await tester
        .tap(find.byKey(const ValueKey<String>('practice-reveal-answer')));
    await settle(tester);

    expect(find.text('重来'), findsOneWidget);

    // Tap "重来" (Grade 1 / Again) -> starts submitReviewOverride and awaits gradeGate.future
    await tester.tap(find.text('重来'));
    await tester.pump();

    // Pop the PracticePage while persistence is in-flight
    navigatorKey.currentState!.pop();
    await settle(tester);

    // Confirm PracticePage is no longer in widget tree (disposed)
    expect(find.byType(PracticePage), findsNothing);

    // Release delayed review persistence and let async continuation settle
    await tester.runAsync(() async {
      gradeGate.complete();
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await settle(tester);

    // Assert 1: Zero unhandled Flutter exceptions (no setState on disposed widget)
    expect(tester.takeException(), isNull);

    // Assert 2: Durable ReviewState mutation completed in database
    await tester.runAsync(() async {
      final db = await DatabaseHelper.instance.database;
      final rows = await db.query(
        'review_states',
        where: 'question_id = ?',
        whereArgs: <Object?>[_storageIdA],
      );
      expect(rows, isNotEmpty);
      expect(rows.first['lapses'], 1);
      expect(rows.first['reps'], 1);
      expect(rows.first['state'], 1);
      expect((rows.first['last_lapse_time'] as num) > 0, isTrue);

      final logs = await db.query(
        'review_logs',
        where: 'question_id = ?',
        whereArgs: <Object?>[_storageIdA],
      );
      expect(logs, hasLength(1));
      expect(logs.first['grade'], 1);
    });

    // Assert 3: Abandoned queue was NOT mutated with a requeued question
    expect(ReviewEngineService().popNextQuestion(), isNull);

    // Assert 4: Zero post-dispose completion dialog was presented
    expect(find.text('🎉 任务完成'), findsNothing);
  });
}
