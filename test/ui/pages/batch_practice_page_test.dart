import 'dart:async';

import 'package:uuid/uuid.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shiroha_quiz/application/practice/batch_practice.dart';
import 'package:shiroha_quiz/application/practice/immediate_practice.dart';
import 'package:shiroha_quiz/application/practice/practice_origin.dart';
import 'package:shiroha_quiz/application/practice/practice_session_mutation_command.dart';
import 'package:shiroha_quiz/application/practice/record_answer_attempt_command.dart';
import 'package:shiroha_quiz/application/questions/question_mutation_command.dart';
import 'package:shiroha_quiz/application/questions/question_write_mutation_command.dart';
import 'package:shiroha_quiz/core/database/database_helper.dart';
import 'package:shiroha_quiz/data/models/persisted_question.dart';
import 'package:shiroha_quiz/data/models/question.dart';
import 'package:shiroha_quiz/data/repositories/batch_practice_repository.dart';
import 'package:shiroha_quiz/domain/attempt/answer_attempt.dart';
import 'package:shiroha_quiz/ui/dependencies/practice_command_dependencies.dart';
import 'package:shiroha_quiz/ui/pages/bank_detail_screen.dart';
import 'package:shiroha_quiz/ui/pages/batch_practice_page.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../support/practice_variant_cases.dart';

class _OtherPracticePorts extends Fake
    implements
        QuestionMutationPersistencePort,
        QuestionWriteMutationPersistencePort,
        PracticeSessionMutationPersistencePort,
        AnswerAttemptPersistencePort {}

class _ActionPracticePorts extends _OtherPracticePorts {
  _ActionPracticePorts(this.database);
  final Database database;
  final deleted = <String>[];
  final savedPreviews = <Map<String, dynamic>>[];
  @override
  Future<void> deleteQuestion(String id) async {
    deleted.add(id);
    await database.delete('questions', where: 'id=?', whereArgs: [id]);
  }

  @override
  Future<void> savePreviewQuestion(Map<String, dynamic> question) async {
    savedPreviews.add(Map.of(question));
  }
}

class _ObservedBatchCommand extends BatchPracticeCommand {
  _ObservedBatchCommand({
    required super.store,
    required super.selectQuestions,
    required super.preferences,
    required super.ticketFactory,
    required super.judgeBatch,
    super.globalPreferences,
    super.judgeText,
  });

  Future<List<BatchPracticeSummary>>? nextSummary;
  @override
  Future<List<BatchPracticeSummary>> listUnfinished(String bank) {
    final response = nextSummary;
    nextSummary = null;
    return response ?? super.listUnfinished(bank);
  }

  int editCount = 0;
  Future<BatchPracticeSession>? nextEditResponse;

  @override
  Future<BatchPracticeSession> edit(
      BatchPracticeSession session, String itemId, String? payload) {
    editCount++;
    final response = nextEditResponse;
    nextEditResponse = null;
    return response ?? super.edit(session, itemId, payload);
  }
}

const _bank = '本地练习题库';
const _questions = [
  Question(
      id: 'q1',
      bankName: _bank,
      type: 3,
      content: '题目甲',
      answer: '参考甲',
      explanation: '解析甲',
      createdAt: 1),
  Question(
      id: 'q2',
      bankName: _bank,
      type: 3,
      content: '题目乙',
      answer: '参考乙',
      createdAt: 2),
];

Future<void> _wait(WidgetTester tester, bool Function() ready) async {
  for (var i = 0; i < 100; i++) {
    await tester.pump(const Duration(milliseconds: 32));
    if (ready()) return;
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
  }
  fail('The expected practice state did not become ready');
}

Future<void> _tap(WidgetTester tester, Finder target) async {
  await tester.ensureVisible(target);
  await tester.tap(target);
  await tester.pump();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  practiceVariantCases();
  late Database db;
  late _ObservedBatchCommand command;
  final filters = <int?>[];
  final sends = <List<String>>[];
  var strategy = PracticeStrategy.self;
  var mode = PracticeMode.batch;
  var manualRating = false;
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfiNoIsolate;
  });
  setUp(() async {
    filters.clear();
    sends.clear();
    strategy = PracticeStrategy.self;
    mode = PracticeMode.batch;
    manualRating = false;
    db = await DatabaseHelper.instance.openPathForTesting(inMemoryDatabasePath);
    for (final question in _questions) {
      await db.insert('questions', question.toMap());
      await db.insert('review_states', {'question_id': question.id});
    }
    command = _ObservedBatchCommand(
      ticketFactory: const Uuid().v4,
      store: BatchPracticeRepository(Future.value(db)),
      selectQuestions: (bank, filter) async {
        expect(bank, _bank);
        filters.add(filter);
        return batchPracticeCandidates([
          for (final row in await db.query('questions', orderBy: 'created_at'))
            if (filter == null ||
                row['type'] == filter ||
                (filter == 0 && row['type'] == 1))
              LegacyPersistedQuestion(question: Question.fromMap(row))
        ]);
      },
      preferences: () async => (strategy: strategy, manualRating: false),
      globalPreferences: () async =>
          (mode: mode, strategy: strategy, manualRating: manualRating),
      judgeText: (question, standard, input) async {
        sends.add([input]);
        return (verdict: PracticeVerdict.correct, feedback: '单题 AI 反馈');
      },
      judgeBatch: (items) async {
        sends.add([for (final i in items) i.answer]);
        // Preserve the successful reply; the second item needs explicit retry.
        return {
          items.first.itemId: (
            verdict: PracticeVerdict.correct,
            feedback: '已核对'
          )
        };
      },
    );
  });
  tearDown(() => db.close());

  Future<void> renderPage(WidgetTester tester) async {
    await tester.pumpWidget(MaterialApp(
        home: BatchPracticePage(bankName: _bank, command: command)));
    await _wait(
        tester,
        () =>
            find.byTooltip('答题卡').evaluate().isNotEmpty ||
            find.text('本次练习已结算').evaluate().isNotEmpty);
  }

  Future<void> renderBank(WidgetTester tester,
      {String bank = _bank, double scale = 1, bool dark = false}) async {
    final ports = _OtherPracticePorts();
    await tester.pumpWidget(MaterialApp(
        theme: dark ? ThemeData.dark() : ThemeData.light(),
        builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(scale)),
            child: child!),
        home: BankDetailScreen(
            bankName: bank,
            practiceCommands: PracticeCommandDependencies(
                batch: command,
                questionMutation: QuestionMutationCommand(ports),
                questionWriteMutation: QuestionWriteMutationCommand(ports),
                practiceSessionMutation: PracticeSessionMutationCommand(ports),
                recordAttempt: RecordAnswerAttemptCommand(ports)))));
  }

  PracticeCommandDependencies actionCommands(_ActionPracticePorts ports) =>
      PracticeCommandDependencies(
          batch: command,
          questionMutation: QuestionMutationCommand(ports),
          questionWriteMutation: QuestionWriteMutationCommand(ports),
          practiceSessionMutation: PracticeSessionMutationCommand(ports),
          recordAttempt: RecordAnswerAttemptCommand(ports));

  final compare = find.text('核对已保存进度');
  final reapply = find.text('将本地作答重新应用到此题');
  final discard = find.text('放弃本地修改，载入已保存进度');
  String answer(String text) => AnswerAttemptPayload.text(text: text);

  Future<BatchPracticeSession> settleTwo() async {
    strategy = PracticeStrategy.smart;
    var session = await command.open(_bank, null);
    final first = session.items.first.id;
    final second = session.items.last.id;
    session = await command.edit(session, first, answer('本轮甲答'));
    session = await command.edit(session, second, answer('本轮乙答'));
    session = await command.freeze(session);
    final repo = BatchPracticeRepository(Future.value(db));
    final ticket = const Uuid().v4();
    session = await repo.claim(session, [first], ticket, retry: false);
    session = await repo.finish(session.id, ticket,
        {first: (verdict: PracticeVerdict.partial, feedback: '原评反馈')});
    session = await command.decide(session, first, true);
    session = await command.decide(session, second, false);
    return command.confirm(session);
  }

  Future<int> writes() async =>
      (await db.rawQuery('SELECT total_changes() AS n')).single['n'] as int;

  Future<void> openRecap(WidgetTester tester) async {
    final button = find.widgetWithText(FilledButton, '查看本轮复盘');
    await _wait(
        tester,
        () =>
            button.evaluate().isNotEmpty &&
            tester.widget<FilledButton>(button).onPressed != null);
    await _tap(tester, button);
    await _wait(tester, () => find.text('只看错题').evaluate().isNotEmpty);
    await tester.pumpAndSettle();
  }

  for (final practiceMode in PracticeMode.values) {
    for (final launch in [
      (
        name: 'zero-weight first bank',
        label: '未入选的首个题库',
        origin:
            PracticeOrigin.trainingNew('["uncategorized"]', 'mixed-content'),
      ),
      (
        name: 'category review without current training content',
        label: '分类复习',
        origin: PracticeOrigin.categoryReview('["uncategorized"]'),
      ),
      (
        name: 'virtual wrong book',
        label: '🔥 全局错题本',
        origin: PracticeOrigin.bank('🔥 全局错题本', null),
      ),
    ]) {
      testWidgets(
          '${practiceMode.name} title follows the current source bank for ${launch.name}',
          (tester) async {
        mode = practiceMode;
        late BatchPracticeSession initial;
        await tester.runAsync(() async {
          await db.update('questions', {'bank_name': '实际题库甲'},
              where: 'id=?', whereArgs: ['q1']);
          await db.update('questions', {'bank_name': '实际题库乙'},
              where: 'id=?', whereArgs: ['q2']);
          initial = await command.openFormal(launch.origin,
              bank: launch.label,
              select: () async => batchPracticeCandidates([
                    for (final row
                        in await db.query('questions', orderBy: 'created_at'))
                      LegacyPersistedQuestion(question: Question.fromMap(row))
                  ]));
        });
        await tester.pumpWidget(MaterialApp(
            home: BatchPracticePage(
                bankName: launch.label,
                initialSession: initial,
                command: command)));
        await _wait(tester, () => find.text('题目甲').evaluate().isNotEmpty);
        expect(find.text('实际题库甲'), findsOneWidget);
        expect(find.text(launch.label), findsNothing);
        await _tap(tester, find.text('下一题'));
        await _wait(tester, () => find.text('题目乙').evaluate().isNotEmpty);
        expect(find.text('实际题库乙'), findsOneWidget);
        expect(find.text('实际题库甲'), findsNothing);
        if (practiceMode == PracticeMode.batch) {
          expect(find.byKey(const ValueKey('immediate-practice-actions')),
              findsNothing);
          expect(find.text('统一提交'), findsOneWidget);
        }
        expect(sends, isEmpty);
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets('${practiceMode.name} unavailable source has no invented bank',
        (tester) async {
      mode = practiceMode;
      late BatchPracticeSession initial;
      await tester.runAsync(() async {
        initial = await command.openFormal(PracticeOrigin.bank(_bank, null),
            bank: _bank);
        await db.delete('questions', where: 'id=?', whereArgs: ['q1']);
        initial = (await command.loadExisting(initial))!;
      });
      await tester.pumpWidget(MaterialApp(
          home: BatchPracticePage(
              bankName: '不能充当来源的启动名称',
              initialSession: initial,
              command: command)));
      await _wait(
          tester, () => find.text('题目已变更或删除，本题跳过结算。').evaluate().isNotEmpty);
      expect(find.text('不能充当来源的启动名称'), findsNothing);
      expect(find.text(_bank), findsNothing);
      expect(tester.takeException(), isNull);
    });
  }

  for (final layout in [
    (size: const Size(390, 844), scale: 1.0, keyboard: 0.0),
    (size: const Size(360, 640), scale: 2.0, keyboard: 280.0),
    (size: const Size(1024, 768), scale: 1.0, keyboard: 0.0),
  ]) {
    testWidgets(
        'immediate actions stay separate from long content at ${layout.size} scale ${layout.scale}',
        (tester) async {
      mode = PracticeMode.immediate;
      manualRating = true;
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = layout.size;
      tester.view.viewInsets = FakeViewPadding(bottom: layout.keyboard);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetViewInsets);
      late BatchPracticeSession initial;
      await tester.runAsync(() async {
        await db.update(
            'questions',
            {
              'content': List.filled(40, '长题干必须独立滚动').join('\n'),
              'explanation': List.filled(40, '长解析必须完整保留').join('\n'),
            },
            where: 'id=?',
            whereArgs: ['q1']);
        initial = await command.openFormal(PracticeOrigin.bank(_bank, null),
            bank: _bank);
        initial =
            await command.edit(initial, initial.items.first.id, answer('作答'));
      });
      await tester.pumpWidget(MaterialApp(
          builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context)
                  .copyWith(textScaler: TextScaler.linear(layout.scale)),
              child: child!),
          home: BatchPracticePage(
              bankName: _bank, initialSession: initial, command: command)));
      await _wait(tester, () => find.byTooltip('答题卡').evaluate().isNotEmpty);
      final reveal = find.widgetWithText(FilledButton, '查看答案并判定');
      // This must be reachable without first traversing the long question.
      expect(reveal, findsOneWidget);
      final reading = find.byKey(const ValueKey('immediate-practice-reading'));
      final actions = find.byKey(const ValueKey('immediate-practice-actions'));
      final readingScroll =
          find.descendant(of: reading, matching: find.byType(Scrollable)).first;
      final actionScroll =
          find.descendant(of: actions, matching: find.byType(Scrollable)).first;
      ScrollPosition readingPosition() =>
          tester.state<ScrollableState>(readingScroll).position;
      final actionBounds = tester.getRect(actions);
      expect(actionBounds.width, lessThanOrEqualTo(640));
      expect(actionBounds.bottom,
          closeTo(layout.size.height - layout.keyboard, 1));
      expect(
          tester.getRect(reading).bottom, lessThanOrEqualTo(actionBounds.top));
      expect(tester.getSize(reading).height, greaterThan(0));
      await tester.drag(reading, const Offset(0, -200));
      await tester.pumpAndSettle();
      expect(readingPosition().pixels, greaterThan(0));
      expect(tester.getRect(actions), actionBounds);
      await tester.scrollUntilVisible(find.byType(TextFormField), 400,
          scrollable: readingScroll);
      await tester.enterText(find.byType(TextFormField), '键盘输入的作答');
      await tester.pumpAndSettle();
      expect(tester.testTextInput.isVisible, isTrue);
      expect(tester.getRect(actions), actionBounds);
      final beforeReveal = readingPosition().pixels;
      await tester.ensureVisible(reveal);
      await tester.pumpAndSettle();
      expect(reveal.hitTestable(), findsOneWidget);
      expect(readingPosition().pixels, beforeReveal);
      await tester.tap(reveal);
      await _wait(tester,
          () => find.widgetWithText(ChoiceChip, '正确').evaluate().isNotEmpty);
      final correct = find.widgetWithText(ChoiceChip, '正确');
      await _tap(tester, correct);
      await _wait(tester, () => tester.widget<ChoiceChip>(correct).selected);
      final grade = find.widgetWithText(ChoiceChip, '顺利');
      await _tap(tester, grade);
      await _wait(tester, () => tester.widget<ChoiceChip>(grade).selected);
      // The full reference remains in the reading area; scrolling it must not
      // move the judgement/rating/confirmation area.
      final reviewBounds = tester.getRect(actions);
      readingPosition().jumpTo(0);
      await tester.pump();
      await tester.scrollUntilVisible(
          find.text('解析'), tester.getSize(reading).height / 2,
          maxScrolls: 100, scrollable: readingScroll);
      await tester.pumpAndSettle();
      expect(find.textContaining('长解析必须完整保留'), findsNWidgets(40));
      expect(tester.getRect(actions), reviewBounds);
      final beforeConfirm = readingPosition().pixels;
      final confirm = find.widgetWithText(FilledButton, '确认本题结果并继续');
      await tester.ensureVisible(confirm);
      await tester.pumpAndSettle();
      expect(confirm.hitTestable(), findsOneWidget);
      expect(readingPosition().pixels, beforeConfirm);
      if (layout.keyboard > 0) {
        expect(
            tester
                .state<ScrollableState>(actionScroll)
                .position
                .maxScrollExtent,
            greaterThan(0));
      }
      expect(tester.takeException(), isNull);
      await tester.tap(confirm);
      await _wait(
          tester, () => find.text('第 2 / 2 题 · 未答').evaluate().isNotEmpty);
      await tester.scrollUntilVisible(find.text('题目乙'), 100,
          scrollable: readingScroll);
      expect(find.text('题目乙').hitTestable(), findsOneWidget);
      final skip = find.widgetWithText(TextButton, '跳过本题');
      await tester.ensureVisible(skip);
      await tester.pumpAndSettle();
      expect(skip.hitTestable(), findsOneWidget);
      expect(tester.getRect(skip).bottom,
          lessThanOrEqualTo(layout.size.height - layout.keyboard));
      await tester.tap(skip);
      await _wait(tester, () => find.text('本次练习已结算').evaluate().isNotEmpty);
      await tester.runAsync(() async {
        final attempts = await db.query('answer_attempts');
        expect(attempts, hasLength(1));
        expect(attempts.single['answer_payload_json'], answer('键盘输入的作答'));
        expect((await db.query('review_logs')).single['grade'], 3);
      });
      expect(sends, isEmpty);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets(
      'prepared round opens at its saved position without selecting again',
      (tester) async {
    late BatchPracticeSession prepared;
    await tester.runAsync(() async {
      prepared = await command.open(_bank, null);
      prepared = await command.move(prepared, 1);
      prepared = await command.edit(
          prepared, prepared.items.last.id, answer('已准备的作答'));
    });
    filters.clear();
    await tester.pumpWidget(MaterialApp(
        home: BatchPracticePage(
            bankName: _bank, initialSession: prepared, command: command)));
    await _wait(
        tester, () => find.text('第 2 / 2 题 · 已答').evaluate().isNotEmpty);
    expect(
        tester.widget<EditableText>(find.byType(EditableText)).controller.text,
        '已准备的作答');
    expect(filters, isEmpty);
    expect(sends, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'immediate card saves input and keeps confirmed positions read-only',
      (tester) async {
    mode = PracticeMode.immediate;
    late BatchPracticeSession initial;
    await tester.runAsync(() async {
      initial = await command.openFormal(PracticeOrigin.bank(_bank, null),
          bank: _bank);
    });
    await tester.pumpWidget(MaterialApp(
        home: BatchPracticePage(
            bankName: _bank, initialSession: initial, command: command)));
    await _wait(tester, () => find.byType(TextFormField).evaluate().isNotEmpty);
    await tester.enterText(find.byType(TextFormField), '即时第一题作答');
    await _tap(tester, find.byTooltip('答题卡'));
    await tester.pumpAndSettle();
    await _tap(tester, find.text('2 · 未答'));
    await _wait(
        tester, () => find.text('第 2 / 2 题 · 未答').evaluate().isNotEmpty);
    await _tap(tester, find.text('上一题'));
    await _wait(
        tester, () => find.text('第 1 / 2 题 · 已答').evaluate().isNotEmpty);
    expect(
        tester.widget<EditableText>(find.byType(EditableText)).controller.text,
        '即时第一题作答');
    await _tap(tester, find.text('查看答案并判定'));
    await _wait(tester, () => find.text('标准答案').evaluate().isNotEmpty);
    await _tap(tester, find.widgetWithText(ChoiceChip, '正确'));
    final confirm = find.widgetWithText(FilledButton, '确认本题结果并继续');
    await _wait(
        tester, () => tester.widget<FilledButton>(confirm).onPressed != null);
    await _tap(tester, confirm);
    await _wait(
        tester, () => find.text('第 2 / 2 题 · 未答').evaluate().isNotEmpty);
    await _tap(tester, find.byTooltip('答题卡'));
    await tester.pumpAndSettle();
    await _tap(tester, find.text('1 · 正确 · 已确认'));
    await _wait(
        tester, () => find.text('本题已确认，回看不会再次结算。').evaluate().isNotEmpty);
    expect(find.byType(TextFormField), findsNothing);
    expect(find.widgetWithText(ChoiceChip, '正确'), findsNothing);
    expect(confirm, findsNothing);
    await tester.runAsync(() async {
      expect(await db.query('answer_attempts'), hasLength(1));
      expect(
          (await db.query('answer_attempts')).single['duration_ms'],
          isA<int>().having((value) => value, 'nonnegative duration',
              greaterThanOrEqualTo(0)));
      expect(await db.query('review_logs'), hasLength(1));
    });
    expect(sends, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('immediate short AI requires explicit send confirmation',
      (tester) async {
    strategy = PracticeStrategy.smart;
    mode = PracticeMode.immediate;
    late BatchPracticeSession initial;
    await tester.runAsync(() async {
      initial = await command.openFormal(PracticeOrigin.bank(_bank, null),
          bank: _bank);
    });
    await tester.pumpWidget(MaterialApp(
        home: BatchPracticePage(
            bankName: _bank, initialSession: initial, command: command)));
    await _wait(tester, () => find.byType(TextFormField).evaluate().isNotEmpty);
    await tester.enterText(find.byType(TextFormField), '等待显式判题');
    await tester.pump();
    await _wait(
        tester,
        () =>
            tester
                .widget<OutlinedButton>(
                    find.widgetWithText(OutlinedButton, '呼叫 AI 助教判卷'))
                .onPressed !=
            null);
    expect(sends, isEmpty);
    await _tap(tester, find.text('呼叫 AI 助教判卷'));
    await tester.pumpAndSettle();
    expect(sends, isEmpty);
    await _tap(tester, find.text('取消'));
    await tester.pumpAndSettle();
    expect(sends, isEmpty);
    await _tap(tester, find.text('呼叫 AI 助教判卷'));
    await tester.pumpAndSettle();
    await _tap(tester, find.text('确认发送'));
    await _wait(tester, () => find.text('单题 AI 反馈').evaluate().isNotEmpty);
    expect(sends, [
      ['等待显式判题']
    ]);
    await tester.runAsync(() async {
      expect(await db.query('answer_attempts'), isEmpty);
      expect(await db.query('review_logs'), isEmpty);
    });
    expect(tester.takeException(), isNull);
  });

  Future<BatchPracticeSession> prepareRevealedShortAnswer(
      PracticeVerdict verdict,
      {bool uncertainPhoto = false}) async {
    mode = PracticeMode.immediate;
    strategy = PracticeStrategy.smart;
    final round =
        await command.openFormal(PracticeOrigin.bank(_bank, null), bank: _bank);
    final item = round.items.first;
    if (uncertainPhoto) {
      return command.savePhoto(
          round,
          item.id,
          AnswerAttempt(
              attemptId: item.id,
              questionId: item.questionId,
              sessionKind: AnswerAttemptSessionKind.normal,
              modality: AnswerAttemptModality.image,
              answerPayloadJson: AnswerAttemptPayload.image(
                  sourceFileId: 'synthetic-photo',
                  transcription: '照片转录',
                  feedback: '已存反馈'),
              correctness: null,
              answeredAt: 123));
    }
    final saved = await command.edit(round, item.id, answer('已存文字'));
    return BatchPracticeRepository(Future.value(db))
        .revealItem(saved, item.id, (verdict: verdict, feedback: '已存反馈'));
  }

  for (final photo in [false, true]) {
    testWidgets(
        'immediate ${photo ? 'uncertain photo' : 'partial text'} keeps manual confirmation without a text AI retry',
        (tester) async {
      final original = photo ? PracticeVerdict.none : PracticeVerdict.partial;
      late BatchPracticeSession round;
      late List<Map<String, Object?>> attempts, reviewStates;
      await tester.runAsync(() async {
        round =
            await prepareRevealedShortAnswer(original, uncertainPhoto: photo);
        attempts = await db.query('answer_attempts');
        reviewStates = await db.query('review_states');
        expect(attempts, hasLength(photo ? 1 : 0));
        await expectLater(
            command.revealItem(round, round.items.first.id, requestAi: true),
            throwsA(isA<BatchPracticeConflict>()));
      });
      await tester.pumpWidget(MaterialApp(
          home: BatchPracticePage(
              bankName: _bank, initialSession: round, command: command)));
      await _wait(tester, () => find.text('已存反馈').evaluate().isNotEmpty);
      expect(find.text('呼叫 AI 助教判卷'), findsNothing);
      final confirm = find.widgetWithText(FilledButton, '确认本题结果并继续');
      expect(tester.widget<FilledButton>(confirm).onPressed, isNull);
      await _tap(tester, find.widgetWithText(ChoiceChip, '正确'));
      await _wait(
          tester, () => tester.widget<FilledButton>(confirm).onPressed != null);
      await tester.runAsync(() async {
        final decided = (await command.loadExisting(round))!.items.first;
        expect(decided.original, original);
        expect(decided.finalCorrect, isTrue);
        expect(decided.settled, isFalse);
        expect(await db.query('answer_attempts'), attempts);
        expect(await db.query('review_states'), reviewStates);
        expect(await db.query('review_logs'), isEmpty);
        expect(await db.query('practice_confirmations'), isEmpty);
      });
      await _tap(tester, confirm);
      await _wait(
          tester, () => find.text('第 2 / 2 题 · 未答').evaluate().isNotEmpty);
      await tester.runAsync(() async {
        final settled = (await command.loadExisting(round))!.items.first;
        expect(settled.settled, isTrue);
        expect(settled.finalCorrect, isTrue);
        final saved = await db.query('answer_attempts');
        expect(saved, hasLength(1));
        if (photo) expect(saved, attempts);
        expect((await db.query('review_logs')).single['grade'], 3);
        expect((await db.query('practice_confirmations')).single['original'],
            original.name);
      });
      expect(sends, isEmpty);
      expect(tester.takeException(), isNull);
    });
  }

  for (final original in [PracticeVerdict.none, PracticeVerdict.failed]) {
    testWidgets('immediate revealed ${original.name} text retries explicitly',
        (tester) async {
      late BatchPracticeSession round;
      await tester.runAsync(() async {
        round = await prepareRevealedShortAnswer(original);
      });
      await tester.pumpWidget(MaterialApp(
          home: BatchPracticePage(
              bankName: _bank, initialSession: round, command: command)));
      final retry = find.text('呼叫 AI 助教判卷');
      await _wait(tester, () => retry.evaluate().isNotEmpty);
      await _tap(tester, retry);
      await tester.pumpAndSettle();
      expect(sends, isEmpty);
      await _tap(tester, find.text('确认发送'));
      await _wait(tester, () => find.text('单题 AI 反馈').evaluate().isNotEmpty);
      expect(sends, [
        ['已存文字']
      ]);
      expect(retry, findsNothing);
      await tester.runAsync(() async {
        final judged = (await command.loadExisting(round))!.items.first;
        expect(judged.original, PracticeVerdict.correct);
        expect(judged.finalCorrect, isTrue);
        expect(judged.settled, isFalse);
        expect(await db.query('answer_attempts'), isEmpty);
        expect(await db.query('review_logs'), isEmpty);
        expect(await db.query('practice_confirmations'), isEmpty);
      });
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets(
      'immediate fill uses local key and manual Again adds a fresh position',
      (tester) async {
    strategy = PracticeStrategy.smart;
    mode = PracticeMode.immediate;
    manualRating = true;
    late BatchPracticeSession initial;
    await tester.runAsync(() async {
      const fill = Question(
          id: 'fill',
          bankName: _bank,
          type: 2,
          content: '填空题',
          answer: '本地答案',
          createdAt: 3);
      await db.insert('questions', fill.toMap());
      await db.insert('review_states', {'question_id': fill.id});
      initial =
          await command.openFormal(PracticeOrigin.bank(_bank, 2), bank: _bank);
    });
    await tester.pumpWidget(MaterialApp(
        home: BatchPracticePage(
            bankName: _bank, initialSession: initial, command: command)));
    await _wait(tester, () => find.byType(TextFormField).evaluate().isNotEmpty);
    expect(find.text('呼叫 AI 助教判卷'), findsNothing);
    expect(find.text('拍照作答'), findsNothing);
    await tester.enterText(find.byType(TextFormField), '本地答案');
    await tester.pump();
    await _tap(tester, find.text('查看答案并判定'));
    await _wait(tester, () => find.text('原判：正确').evaluate().isNotEmpty);
    final confirm = find.widgetWithText(FilledButton, '确认本题结果并继续');
    expect(tester.widget<FilledButton>(confirm).onPressed, isNull);
    await _tap(tester, find.widgetWithText(ChoiceChip, '重来'));
    await _wait(
        tester, () => tester.widget<FilledButton>(confirm).onPressed != null);
    await _tap(tester, confirm);
    await _wait(
        tester, () => find.text('第 2 / 2 题 · 未答').evaluate().isNotEmpty);
    expect(
        tester.widget<EditableText>(find.byType(EditableText)).controller.text,
        isEmpty);
    await tester.runAsync(() async {
      expect(await db.query('answer_attempts'), hasLength(1));
      expect((await db.query('review_logs')).single['grade'], 1);
    });
    expect(sends, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'immediate More deletion preserves cancel then invalidates the original position',
      (tester) async {
    mode = PracticeMode.immediate;
    late BatchPracticeSession initial;
    final ports = _ActionPracticePorts(db);
    await tester.runAsync(() async {
      initial = await command.openFormal(PracticeOrigin.bank(_bank, null),
          bank: _bank);
    });
    await tester.pumpWidget(MaterialApp(
        home: BatchPracticePage(
            bankName: _bank,
            initialSession: initial,
            command: command,
            practiceCommands: actionCommands(ports))));
    await _wait(tester, () => find.byType(TextFormField).evaluate().isNotEmpty);
    await tester.enterText(find.byType(TextFormField), '删除前草稿');
    Future<void> openDelete() async {
      await _tap(tester, find.byTooltip('更多'));
      await tester.pumpAndSettle();
      await _tap(tester, find.text('删除题目'));
      await _wait(tester, () => find.text('确认删除').evaluate().isNotEmpty);
    }

    await openDelete();
    await _tap(tester, find.text('取消'));
    await tester.pumpAndSettle();
    expect(ports.deleted, isEmpty);
    expect(
        tester.widget<EditableText>(find.byType(EditableText)).controller.text,
        '删除前草稿');
    await openDelete();
    await _tap(tester, find.text('彻底删除'));
    await _wait(
        tester, () => find.text('第 2 / 2 题 · 未答').evaluate().isNotEmpty);
    expect(ports.deleted, ['q1']);
    await tester.runAsync(() async {
      final round = await command.loadExisting(initial);
      expect(round!.items, hasLength(2));
      expect(round.items.first.invalid, isTrue);
      expect(await db.query('answer_attempts'), isEmpty);
    });
    expect(sends, isEmpty);
    expect(tester.takeException(), isNull);
  });

  for (final save in [false, true]) {
    testWidgets(
        'cross-bank variant preview ${save ? 'saves explicitly' : 'discards'} without changing the formal list',
        (tester) async {
      mode = PracticeMode.immediate;
      const sourceBank = '实际来源题库';
      late BatchPracticeSession initial;
      final ports = _ActionPracticePorts(db);
      final llm = OfflineVariantLlm();
      await tester.runAsync(() async {
        await db.update('questions', {'bank_name': sourceBank},
            where: 'id=?', whereArgs: ['q1']);
        initial =
            await command.openFormal(PracticeOrigin.ordinary(_bank, 'mixed'),
                bank: _bank,
                select: () async => batchPracticeCandidates([
                      for (final row
                          in await db.query('questions', orderBy: 'created_at'))
                        LegacyPersistedQuestion(question: Question.fromMap(row))
                    ]));
      });
      await tester.pumpWidget(variantDependencies(
          llm: llm,
          child: MaterialApp(
              home: BatchPracticePage(
                  bankName: '混合训练展示名',
                  initialSession: initial,
                  command: command,
                  practiceCommands: actionCommands(ports)))));
      await _wait(
          tester, () => find.byType(TextFormField).evaluate().isNotEmpty);
      expect(llm.sources, isEmpty);
      await _tap(tester, find.byTooltip('答题卡'));
      await tester.pumpAndSettle();
      await _tap(tester, find.text('2 · 未答'));
      await _wait(tester, () => find.text('题目乙').evaluate().isNotEmpty);
      await _tap(tester, find.byTooltip('答题卡'));
      await tester.pumpAndSettle();
      await _tap(tester, find.text('1 · 未答'));
      await _wait(
          tester,
          () =>
              find.text('题目甲').evaluate().isNotEmpty &&
              tester
                  .widget<PopupMenuButton<String>>(
                      find.byKey(const ValueKey('formal-practice-more')))
                  .enabled);
      expect(llm.sources, isEmpty);
      await _tap(tester, find.byTooltip('更多'));
      await tester.pumpAndSettle();
      await _tap(tester, find.text('生成变种题'));
      await _wait(tester, () => find.text('生成的变种').evaluate().isNotEmpty);
      expect(llm.sources, hasLength(1));
      expect(llm.sources.single.bankName, sourceBank);
      expect(llm.sources.single.content, '题目甲');
      expect(ports.savedPreviews, isEmpty);
      await _tap(tester, find.text('One'));
      await tester.pumpAndSettle();
      await _tap(tester, find.text('查看答案'));
      await tester.pumpAndSettle();
      await _tap(tester, find.text(save ? '收入题库' : '丢弃'));
      await _wait(tester, () => find.text('返回首页').evaluate().isNotEmpty);
      await _tap(tester, find.text('返回首页'));
      await _wait(
          tester,
          () =>
              find.byType(TextFormField).evaluate().isNotEmpty &&
              tester
                  .widget<PopupMenuButton<String>>(
                      find.byKey(const ValueKey('formal-practice-more')))
                  .enabled);
      expect(ports.savedPreviews, hasLength(save ? 1 : 0));
      if (save) expect(ports.savedPreviews.single['bank_name'], sourceBank);
      await tester.runAsync(() async {
        final round = await command.loadExisting(initial);
        expect(round!.items.map((item) => item.questionId), ['q1', 'q2']);
        expect(await db.query('answer_attempts'), isEmpty);
        expect(await db.query('review_logs'), isEmpty);
      });
      expect(sends, isEmpty);
      expect(tester.takeException(), isNull);
    });
  }

  for (final failure in ['null', 'non-preview', 'exception']) {
    testWidgets('formal variant $failure preserves the saved list and answers',
        (tester) async {
      mode = PracticeMode.immediate;
      final llm = OfflineVariantLlm()
        ..respond = (_) async => switch (failure) {
              'null' => null,
              'non-preview' => variantPreview.copyWith(id: 'persisted'),
              _ => throw StateError('synthetic-private-provider-body'),
            };
      final ports = _ActionPracticePorts(db);
      late BatchPracticeSession initial;
      await tester.runAsync(() async {
        initial = await command.openFormal(PracticeOrigin.bank(_bank, null),
            bank: _bank);
        initial =
            await command.edit(initial, initial.items.first.id, answer('已有作答'));
      });
      await tester.pumpWidget(variantDependencies(
          llm: llm,
          child: MaterialApp(
              home: BatchPracticePage(
                  bankName: _bank,
                  initialSession: initial,
                  command: command,
                  practiceCommands: actionCommands(ports)))));
      await _wait(
          tester, () => find.byType(TextFormField).evaluate().isNotEmpty);
      await _tap(tester, find.byTooltip('更多'));
      await tester.pumpAndSettle();
      await _tap(tester, find.text('生成变种题'));
      await _wait(
          tester, () => find.text('操作未完成，请重新载入已保存的进度').evaluate().isNotEmpty);
      expect(llm.sources, hasLength(1));
      expect(find.text('生成的变种'), findsNothing);
      expect(
          find.textContaining('synthetic-private-provider-body'), findsNothing);
      expect(ports.savedPreviews, isEmpty);
      await tester.runAsync(() async {
        final round = await command.loadExisting(initial);
        expect(round!.revision, initial.revision);
        expect(round.items.map((item) => item.questionId), ['q1', 'q2']);
        expect(round.items.first.payload, initial.items.first.payload);
        expect(await db.query('answer_attempts'), isEmpty);
        expect(await db.query('review_logs'), isEmpty);
      });
      expect(sends, isEmpty);
      expect(tester.takeException(), isNull);
    });
  }

  for (final withScope in [false, true]) {
    testWidgets('formal variant missing dependency with scope=$withScope',
        (tester) async {
      mode = PracticeMode.immediate;
      final ports = _ActionPracticePorts(db);
      late BatchPracticeSession initial;
      await tester.runAsync(() async => initial = await command
          .openFormal(PracticeOrigin.bank(_bank, null), bank: _bank));
      final page = MaterialApp(
          home: BatchPracticePage(
              bankName: _bank,
              command: command,
              initialSession: initial,
              practiceCommands: actionCommands(ports)));
      await tester
          .pumpWidget(withScope ? variantDependencies(child: page) : page);
      await _wait(
          tester, () => find.byType(TextFormField).evaluate().isNotEmpty);
      await _tap(tester, find.byTooltip('更多'));
      await tester.pumpAndSettle();
      expect(
          tester
              .widget<PopupMenuItem<String>>(find.ancestor(
                  of: find.text('生成变种题'),
                  matching: find.byType(PopupMenuItem<String>)))
              .enabled,
          isFalse);
      await tester.runAsync(() async {
        final round = await command.loadExisting(initial);
        expect(round!.revision, initial.revision);
        expect(round.items.map((item) => item.questionId), ['q1', 'q2']);
        expect(await db.query('answer_attempts'), isEmpty);
        expect(await db.query('review_logs'), isEmpty);
      });
      expect(sends, isEmpty);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('formal variant is unique and cannot navigate after route exit',
      (tester) async {
    mode = PracticeMode.immediate;
    final reply = Completer<Question?>();
    final llm = OfflineVariantLlm()..respond = (_) => reply.future;
    final ports = _ActionPracticePorts(db);
    late BatchPracticeSession initial;
    await tester.runAsync(() async => initial = await command
        .openFormal(PracticeOrigin.bank(_bank, null), bank: _bank));
    await tester.pumpWidget(variantDependencies(
        llm: llm,
        child: MaterialApp(
            home: Builder(
                builder: (context) => Scaffold(
                    body: TextButton(
                        onPressed: () => Navigator.of(context).push<void>(
                            MaterialPageRoute(
                                builder: (_) => BatchPracticePage(
                                    bankName: _bank,
                                    command: command,
                                    initialSession: initial,
                                    practiceCommands: actionCommands(ports)))),
                        child: const Text('打开练习')))))));
    await _tap(tester, find.text('打开练习'));
    await _wait(tester, () => find.byType(TextFormField).evaluate().isNotEmpty);
    await tester.pumpAndSettle();
    await _tap(tester, find.byTooltip('更多'));
    await tester.pumpAndSettle();
    await _tap(tester, find.text('生成变种题'));
    await _wait(tester, () => llm.sources.isNotEmpty);
    expect(
        tester
            .widget<PopupMenuButton<String>>(
                find.byKey(const ValueKey('formal-practice-more')))
            .enabled,
        isFalse);
    await _tap(tester, find.byType(BackButton));
    await _wait(tester, () => find.text('打开练习').evaluate().isNotEmpty);
    reply.complete(variantPreview);
    await tester.pumpAndSettle();
    expect(find.text('打开练习'), findsOneWidget);
    expect(find.text('生成的变种'), findsNothing);
    expect(llm.sources, hasLength(1));
    expect(ports.savedPreviews, isEmpty);
    await tester.runAsync(() async {
      final round = await command.loadExisting(initial);
      expect(round!.revision, initial.revision);
      expect(round.items.map((item) => item.questionId), ['q1', 'q2']);
      expect(await db.query('answer_attempts'), isEmpty);
      expect(await db.query('review_logs'), isEmpty);
    });
    expect(sends, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'bank resumes the selected unfinished round and refreshes after settlement',
      (tester) async {
    strategy = PracticeStrategy.smart;
    await tester.runAsync(() async {
      var all = await command.open(_bank, null);
      all = await command.move(all, 1);
      await command.edit(all, all.items.last.id, answer('全类型第二题草稿'));
      final short = await command.open(_bank, 3);
      await command.edit(short, short.items.first.id, answer('简答第一题草稿'));
    });
    final allEntry = find.text('全类型 · 继续作答');
    final shortEntry = find.text('简答题 · 继续作答');
    final reviewEntry = find.text('简答题 · 继续审阅');
    Future<void> tapTo(Finder action, Finder visible) async {
      await _tap(tester, action);
      await _wait(tester, () => visible.evaluate().isNotEmpty);
      await tester.pumpAndSettle();
    }

    await renderBank(tester);
    await _wait(tester, () => shortEntry.evaluate().isNotEmpty);
    expect(find.text('已保存作答 1 / 2 题'), findsNWidgets(2));
    expect(find.text('全类型自适应复习'), findsOneWidget);
    await tapTo(allEntry, find.text('第 2 / 2 题 · 已答'));
    expect(
        tester.widget<EditableText>(find.byType(EditableText)).controller.text,
        '全类型第二题草稿');
    await tapTo(find.byType(BackButton), shortEntry);
    await tapTo(shortEntry, find.text('第 1 / 2 题 · 已答'));
    expect(
        tester.widget<EditableText>(find.byType(EditableText)).controller.text,
        '简答第一题草稿');
    await tapTo(find.text('统一提交'), find.text('确认提交'));
    await tapTo(find.text('确认提交'), find.text('批量 AI 判题'));
    await tapTo(find.byType(BackButton), reviewEntry);
    expect(find.text('待处理 1 题'), findsOneWidget);
    expect(allEntry, findsOneWidget);
    await tapTo(reviewEntry, find.text('我的作答：简答第一题草稿'));
    final confirm = find.widgetWithText(FilledButton, '确认全部结果并结算');
    await _tap(tester, find.widgetWithText(ChoiceChip, '正确'));
    await _wait(
        tester, () => tester.widget<FilledButton>(confirm).onPressed != null);
    await tapTo(confirm, find.text('本次练习已结算'));
    await tapTo(find.text('返回题库'), allEntry);
    await _wait(tester, () => reviewEntry.evaluate().isEmpty);
    expect(shortEntry, findsNothing);
    expect(filters, [null, 3]);
    expect(sends, isEmpty);
  });

  for (final replace in [false, true]) {
    testWidgets(
        'a stale bank shortcut refreshes after ${replace ? "replacement" : "purge"}',
        (tester) async {
      late BatchPracticeSession original;
      await tester.runAsync(() async {
        original = await command.open(_bank, null);
      });
      await renderBank(tester);
      final stale = find.text('全类型 · 继续作答');
      final replacement = find.text('全类型 · 继续审阅');
      await _wait(tester, () => stale.evaluate().isNotEmpty);
      late int baseline;
      await tester.runAsync(() async {
        if (replace) {
          final settled = await command.confirm(await command.freeze(original));
          await command.freeze(await command.restart(settled));
        } else {
          await db.delete('batch_practice_sessions',
              where: 'id=?', whereArgs: [original.id]);
        }
        baseline = await writes();
      });
      await _tap(tester, stale);
      await _wait(
          tester,
          () =>
              find.byType(BankDetailScreen).evaluate().isNotEmpty &&
              find.byType(BatchPracticePage).evaluate().isEmpty &&
              stale.evaluate().isEmpty &&
              (!replace || replacement.evaluate().isNotEmpty));
      expect(find.text('未完成的集中答题'), replace ? findsOneWidget : findsNothing);
      expect(filters, replace ? [null, null] : [null]);
      expect(sends, isEmpty);
      await tester.runAsync(() async => expect(await writes(), baseline));
    });
  }

  for (final wide in [false, true]) {
    testWidgets(
        'latest bank summary wins and remains actionable on a ${wide ? "wide" : "narrow"} screen',
        (tester) async {
      tester.view.physicalSize = Size(wide ? 1024 : 320, 720);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      late int before;
      await tester.runAsync(() async {
        await command.open(_bank, 3);
        before = await writes();
      });
      final slow = Completer<List<BatchPracticeSummary>>();
      command.nextSummary = slow.future;
      await renderBank(tester, scale: wide ? 1 : 2, dark: !wide);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      final entry = find.text('简答题 · 继续作答');
      await _wait(tester, () => entry.evaluate().isNotEmpty);
      slow.complete([]);
      await tester.pumpAndSettle();
      expect(entry, findsOneWidget);
      expect(tester.getTopLeft(entry).dy,
          lessThan(tester.getTopLeft(find.text('开始练习')).dy));
      await tester.ensureVisible(entry);
      expect(entry.hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.runAsync(() async => expect(await writes(), before));
      await _tap(tester, entry);
      await _wait(
          tester, () => find.byType(TextFormField).evaluate().isNotEmpty);
      expect(filters, [3]);
      expect(sends, isEmpty);
    });
  }

  testWidgets(
      'read-only replay follows final decisions and never writes during navigation',
      (tester) async {
    late int baseline;
    await tester.runAsync(() async {
      await settleTwo();
      baseline = await writes();
    });
    await renderPage(tester);
    for (final text in ['正确 1 题', '错误 1 题', '未作答 0 题', '已失效 0 题']) {
      expect(find.text(text), findsOneWidget);
    }
    await openRecap(tester);
    expect(find.text('最终结果：正确'), findsOneWidget);
    expect(find.text('原判：部分正确'), findsOneWidget);
    expect(find.text('原评反馈'), findsOneWidget);
    expect(find.text('已保存的作答：本轮甲答'), findsOneWidget);
    expect(find.text('参考甲', findRichText: true), findsOneWidget);
    expect(find.text('解析甲', findRichText: true), findsOneWidget);
    expect(find.text('批量 AI 判题'), findsNothing);
    expect(find.byType(TextFormField), findsNothing);
    await tester.runAsync(() async {
      expect(await writes(), baseline);
      await db.update(
          'questions', {'content': '后来的题干', 'standard_answer': '后来的答案'},
          where: 'id=?', whereArgs: ['q1']);
      await db.delete('questions', where: 'id=?', whereArgs: ['q2']);
      baseline = await writes();
    });
    await _tap(tester, find.text('2 · 错误'));
    await _wait(
        tester, () => find.textContaining('来源题已删除').evaluate().isNotEmpty);
    expect(find.text('已保存的作答：本轮乙答'), findsOneWidget);
    await _tap(tester, find.text('上一题'));
    await _wait(
        tester, () => find.textContaining('来源题已修改').evaluate().isNotEmpty);
    expect(find.text('后来的题干', findRichText: true), findsNothing);
    expect(find.text('标准答案'), findsNothing);
    expect(find.text('解析'), findsNothing);
    expect(find.text('原评反馈'), findsOneWidget);
    final wrong = find.widgetWithText(FilterChip, '只看错题');
    await _tap(tester, wrong);
    await _wait(tester, () => find.text('最终结果：错误').evaluate().isNotEmpty);
    expect(find.text('1 · 正确'), findsNothing);
    expect(tester.widget<FilterChip>(wrong).selected, isTrue);
    await _tap(tester, find.byType(BackButton));
    await _wait(tester, () => find.text('正确 1 题').evaluate().isNotEmpty);
    await tester.pumpAndSettle();
    await openRecap(tester);
    expect(find.textContaining('来源题已修改'), findsOneWidget);
    await _tap(tester, find.text('下一题'));
    await _wait(tester, () => find.text('最终结果：错误').evaluate().isNotEmpty);
    expect(sends, isEmpty);
    await tester.runAsync(() async => expect(await writes(), baseline));
  });

  testWidgets(
      'replaced round disappears from the open recap and its completion page',
      (tester) async {
    late BatchPracticeSession original;
    late int baseline;
    await tester.runAsync(() async {
      original = await settleTwo();
    });
    await renderPage(tester);
    await openRecap(tester);
    await tester.runAsync(() async {
      final next = await command.restart(original);
      await command.edit(next, next.items.first.id, answer('新轮私有作答'));
      baseline = await writes();
    });
    await _tap(tester, find.text('下一题'));
    final stale = find.textContaining('本轮已被替换或清除');
    await _wait(tester, () => stale.evaluate().isNotEmpty);
    expect(find.textContaining('本轮甲答'), findsNothing);
    expect(find.textContaining('新轮私有作答'), findsNothing);
    await _tap(tester, find.byType(BackButton));
    await tester.pumpAndSettle();
    await _wait(
        tester,
        () =>
            stale.evaluate().isNotEmpty &&
            find.text('本轮复盘').evaluate().isEmpty);
    expect(find.text('开始下一轮'), findsNothing);
    expect(find.byType(TextFormField), findsNothing);
    expect(filters, [null, null]);
    expect(sends, isEmpty);
    await tester.runAsync(() async => expect(await writes(), baseline));
  });

  testWidgets('resuming a cleared completion page does not start another round',
      (tester) async {
    await tester.runAsync(settleTwo);
    await renderPage(tester);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    late int baseline;
    await tester.runAsync(() async {
      await db.delete('batch_practice_sessions');
      baseline = await writes();
    });
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await _wait(
        tester, () => find.textContaining('本轮已被替换或清除').evaluate().isNotEmpty);
    expect(find.text('查看本轮复盘'), findsNothing);
    expect(filters, [null]);
    expect(sends, isEmpty);
    await tester.runAsync(() async => expect(await writes(), baseline));
  });

  testWidgets('retains the last input between the conflict and its next frame',
      (tester) async {
    await renderPage(tester);
    final field = find.byType(TextFormField);
    final oldInput = tester.widget<TextFormField>(field).onChanged!;
    await tester.showKeyboard(field);
    late BatchPracticeSession remote;
    late BatchPracticeConflict conflict;
    await tester.runAsync(() async {
      final current = await command.open(_bank, null);
      remote = await command.move(current, 1);
      try {
        await BatchPracticeRepository(Future.value(db))
            .edit(current, current.items.first.id, answer('先到的输入'));
        fail('Expected a version conflict');
      } on BatchPracticeConflict catch (error) {
        conflict = error;
      }
    });
    final delivery = Completer<BatchPracticeSession>();
    command.nextEditResponse = delivery.future;
    tester.testTextInput.enterText('先到的输入');
    delivery.completeError(conflict);
    await tester.idle(); // Finish the save handler without painting a frame.
    expect(field, findsOneWidget);
    tester.testTextInput.enterText('绘制前的最后输入');
    expect(
        tester.widget<EditableText>(find.byType(EditableText)).controller.text,
        '绘制前的最后输入');
    await tester.pump();
    expect(find.widgetWithText(SelectableText, '绘制前的最后输入'), findsOneWidget);
    expect(find.text('先到的输入'), findsNothing);
    expect(command.editCount, 1);

    oldInput('编辑器已被核对面板替换');
    await tester.pump();
    expect(find.text('绘制前的最后输入'), findsOneWidget);
    await _tap(tester, compare);
    await _wait(tester, () => reapply.evaluate().isNotEmpty);
    await _tap(tester, reapply);
    await _wait(
        tester, () => find.text('第 2 / 2 题 · 未答').evaluate().isNotEmpty);
    oldInput('第一题的旧回调');
    await _tap(tester, find.text('上一题'));
    await _wait(
        tester, () => find.text('第 1 / 2 题 · 已答').evaluate().isNotEmpty);
    oldInput('同题的旧编辑器代次');
    await tester.idle();
    expect(command.editCount, 2);
    await tester.runAsync(() async {
      final saved = (await command.loadExisting(remote))!;
      expect(saved.items.first.payload, answer('绘制前的最后输入'));
      expect(saved.items.last.payload, isNull);
    });
  });

  for (final leave in [false, true]) {
    testWidgets(
        'input arriving while ${leave ? "exiting" : "navigating"} flushes the draft',
        (tester) async {
      await renderPage(tester);
      final field = find.byType(TextFormField);
      await tester.showKeyboard(field);
      final delivery = Completer<BatchPracticeSession>();
      command.nextEditResponse = delivery.future;
      tester.testTextInput.enterText('保存中');
      await tester.tap(leave ? find.byType(BackButton) : find.text('下一题'));
      tester.testTextInput.enterText('输入法最后提交的内容');
      delivery.completeError(BatchPracticeConflict());
      await tester.idle();
      await tester.pumpAndSettle();
      if (leave) {
        expect(find.text('作答尚未保存'), findsOneWidget);
        await _tap(tester, find.text('取消'));
        await tester.pumpAndSettle();
      }
      expect(compare, findsOneWidget);
      expect(find.text('输入法最后提交的内容'), findsOneWidget);
      expect(command.editCount, 1);
    });
  }

  testWidgets(
      'invalidation preserves the latest input and the old saved answer',
      (tester) async {
    await tester.runAsync(() async {
      final initial = await command.open(_bank, null);
      await command.edit(initial, initial.items.first.id, answer('上次保存'));
    });
    await renderPage(tester);
    await tester.runAsync(() => db.update('questions', {'content': '修改后的题干'},
        where: 'id=?', whereArgs: ['q1']));
    await tester.showKeyboard(find.byType(TextFormField));
    // Send another editing update before the invalidation from the first save
    // can be rendered. The comparison must show what the user last typed.
    tester.testTextInput.enterText('中间内容');
    tester.testTextInput.enterText('最后编辑的内容');
    await _wait(tester, () => find.text('原题已变更或删除。').evaluate().isNotEmpty);
    expect(find.widgetWithText(SelectableText, '最后编辑的内容'), findsOneWidget);
    expect(find.widgetWithText(SelectableText, '上次保存'), findsOneWidget);
    expect(reapply, findsNothing);
    expect(find.text('统一提交'), findsNothing);
    await tester.runAsync(() async {
      final saved = await command.open(_bank, null);
      expect(saved.items.first.invalid, isTrue);
      expect(saved.items.first.payload, answer('上次保存'));
      expect(await db.query('answer_attempts'), isEmpty);
      expect(await db.query('review_logs'), isEmpty);
    });
    await _tap(tester, discard);
    await _wait(
        tester, () => find.text('第 1 / 2 题 · 已失效').evaluate().isNotEmpty);
    expect(find.text('已保存的作答：上次保存'), findsOneWidget);
    expect(sends, isEmpty);
  });

  testWidgets(
      'reapplying a clear requires each revision and targets the original item',
      (tester) async {
    late BatchPracticeSession remote;
    await tester.runAsync(() async {
      final initial = await command.open(_bank, null);
      remote =
          await command.edit(initial, initial.items.first.id, answer('初稿'));
    });
    await renderPage(tester);
    await tester.runAsync(() async {
      remote =
          await command.edit(remote, remote.items.first.id, answer('另一窗口'));
      remote = await command.move(remote, 1);
    });
    await tester.enterText(find.byType(TextFormField), '');
    await _wait(tester, () => compare.evaluate().isNotEmpty);
    expect(find.text('已清空'), findsOneWidget);
    await _tap(tester, compare);
    await _wait(tester, () => reapply.evaluate().isNotEmpty);
    expect(find.text('另一窗口'), findsOneWidget);
    await tester.runAsync(() async {
      remote =
          await command.edit(remote, remote.items.first.id, answer('更新的答案'));
      remote =
          await command.edit(remote, remote.items.last.id, answer('第二题作答'));
    });
    await _tap(tester, reapply);
    await _wait(tester, () => compare.evaluate().isNotEmpty);
    expect(find.text('已清空'), findsOneWidget);
    await _tap(tester, compare);
    await _wait(tester, () => find.text('更新的答案').evaluate().isNotEmpty);
    await _tap(tester, reapply);
    await _wait(
        tester, () => find.text('第 2 / 2 题 · 已答').evaluate().isNotEmpty);
    expect(
        tester.widget<EditableText>(find.byType(EditableText)).controller.text,
        '第二题作答');
    await tester.runAsync(() async {
      final saved = (await command.loadExisting(remote))!;
      expect(saved.currentIndex, 1);
      expect(saved.items.first.payload, isNull);
      expect(saved.items.last.payload, answer('第二题作答'));
      expect(await db.query('answer_attempts'), isEmpty);
      expect(await db.query('review_logs'), isEmpty);
    });
    expect(sends, isEmpty);
  });

  for (final change in ['freeze', 'restart', 'purge']) {
    testWidgets('a draft cannot be reapplied after $change', (tester) async {
      await renderPage(tester);
      late BatchPracticeSession remote;
      await tester.runAsync(() async {
        remote = await command.move(await command.open(_bank, null), 1);
      });
      await tester.enterText(find.byType(TextFormField), '未保存答案');
      await _wait(tester, () => compare.evaluate().isNotEmpty);
      await _tap(tester, compare);
      await _wait(tester, () => reapply.evaluate().isNotEmpty);
      await tester.runAsync(() async {
        if (change == 'purge') {
          await db.delete('batch_practice_sessions');
        } else {
          remote = await command.freeze(remote);
          if (change == 'restart') {
            remote = await command.restart(await command.confirm(remote));
          }
        }
      });
      await _tap(tester, reapply);
      await _wait(tester, () => compare.evaluate().isNotEmpty);
      await _tap(tester, compare);
      final reason = switch (change) {
        'freeze' => '此轮练习已提交，答案已锁定。',
        _ => '此轮练习已被替换或清除。可以复制本地作答后退出。',
      };
      await _wait(tester, () => find.text(reason).evaluate().isNotEmpty);
      expect(find.text('未保存答案'), findsOneWidget);
      expect(reapply, findsNothing);
      await tester.runAsync(() async {
        final saved = await command.loadExisting(remote);
        if (change == 'purge') {
          expect(saved, isNull);
        } else {
          expect(saved!.items.every((i) => i.payload == null), isTrue);
        }
        expect(await db.query('answer_attempts'), isEmpty);
        expect(await db.query('review_logs'), isEmpty);
      });
      expect(filters, change == 'restart' ? [null, null] : [null]);
      expect(sends, isEmpty);
    });
  }

  testWidgets(
      'temporary save failure retries the edit without conflict recovery',
      (tester) async {
    await renderPage(tester);
    await tester.runAsync(() => db.execute('''
      CREATE TEMP TRIGGER reject_draft BEFORE UPDATE OF payload ON batch_practice_items
      BEGIN SELECT RAISE(ABORT, 'temporary failure'); END
    '''));
    await tester.enterText(find.byType(TextFormField), '重试保留输入');
    final retry = find.text('重试保存');
    await _wait(tester, () => retry.evaluate().isNotEmpty);
    expect(compare, findsNothing);
    await _tap(tester, find.text('下一题'));
    await _wait(
        tester,
        () =>
            tester
                .widget<OutlinedButton>(
                    find.widgetWithText(OutlinedButton, '下一题'))
                .onPressed !=
            null);
    expect(find.text('第 1 / 2 题 · 已答'), findsOneWidget);
    expect(
        tester.widget<EditableText>(find.byType(EditableText)).controller.text,
        '重试保留输入');
    await tester.runAsync(() => db.execute('DROP TRIGGER reject_draft'));
    await _tap(tester, retry);
    await _wait(tester, () => retry.evaluate().isEmpty);
    await tester.runAsync(() async {
      final saved = await command.open(_bank, null);
      expect(saved.items.first.payload, answer('重试保留输入'));
    });
  });

  testWidgets(
      'bank type entry, persisted card navigation and explicit self settlement',
      (tester) async {
    await tester.runAsync(() => command.open(_bank, 3));
    await renderBank(tester);
    Future<void> enter() async {
      final entry = find.text('简答题 · 继续作答');
      await _wait(tester, () => entry.evaluate().isNotEmpty);
      await _tap(tester, entry);
      await _wait(
          tester, () => find.byType(TextFormField).evaluate().isNotEmpty);
      await tester.pumpAndSettle();
    }

    await enter();
    expect(filters, [3]);
    expect(find.text('标准答案'), findsNothing);
    expect(find.text('解析甲', findRichText: true), findsNothing);
    await tester.enterText(find.byType(TextFormField), '离线作答');
    // Navigate immediately while the draft is saving.
    await _tap(tester, find.text('下一题'));
    await _wait(
        tester, () => find.text('第 2 / 2 题 · 未答').evaluate().isNotEmpty);
    await _tap(tester, find.byType(BackButton));
    await tester.pumpAndSettle();
    await enter();
    expect(filters, [3]);
    expect(find.text('第 2 / 2 题 · 未答'), findsOneWidget);
    await _tap(tester, find.byTooltip('答题卡'));
    await tester.pumpAndSettle();
    expect(find.text('2 · 未答'), findsOneWidget);
    await _tap(tester, find.text('1 · 已答'));
    await _wait(
        tester, () => find.text('第 1 / 2 题 · 已答').evaluate().isNotEmpty);
    expect(
        tester.widget<EditableText>(find.byType(EditableText)).controller.text,
        '离线作答');
    await _tap(tester, find.text('统一提交'));
    await _wait(tester, () => find.text('确认提交').evaluate().isNotEmpty);
    await tester.pumpAndSettle();
    await _tap(tester, find.text('确认提交'));
    await _wait(tester, () => find.text('标准答案').evaluate().isNotEmpty);
    expect(find.byType(TextFormField), findsNothing);
    expect(find.text('批量 AI 判题'), findsNothing);
    final confirm = find.widgetWithText(FilledButton, '确认全部结果并结算');
    expect(tester.widget<FilledButton>(confirm).onPressed, isNull);
    final wrong = find.widgetWithText(ChoiceChip, '错误');
    final correct = find.widgetWithText(ChoiceChip, '正确');
    await _tap(tester, wrong);
    await _wait(tester, () => tester.widget<ChoiceChip>(wrong).selected);
    await _tap(tester, correct);
    await _wait(tester, () => tester.widget<ChoiceChip>(correct).selected);
    await tester.runAsync(() async {
      expect(await db.query('answer_attempts'), isEmpty);
      expect(await db.query('review_logs'), isEmpty);
    });
    await _tap(tester, confirm);
    await _wait(tester, () => find.text('本次练习已结算').evaluate().isNotEmpty);
    await tester.runAsync(() async {
      expect((await db.query('answer_attempts')).single['correctness'], 1);
      expect((await db.query('review_logs')).single['grade'], 3);
    });
    expect(sends, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'legacy multiple choice toggles, keeps a single label and freezes the selected set',
      (tester) async {
    strategy = PracticeStrategy.mixed;
    const question = Question(
        id: 'choice',
        bankName: _bank,
        createdAt: 3,
        type: 1,
        content: '选择两项',
        options: '["A. Alpha","B、Beta","Cherry"]',
        answer: '答案：A、C');
    await tester.runAsync(() async {
      await db.insert('questions', question.toMap());
      await db.insert('review_states', {'question_id': question.id});
    });
    await tester.pumpWidget(MaterialApp(
        home: BatchPracticePage(
            bankName: _bank, filterType: 0, command: command)));
    final tiles = find.byType(CheckboxListTile);
    await _wait(tester, () => tiles.evaluate().length == 3);
    expect(find.text('A. Alpha', findRichText: true), findsOneWidget);
    expect(find.text('A. '), findsNothing);
    expect(find.text('B. '), findsNothing);
    expect(find.text('C. '), findsOneWidget);
    expect(find.text('Cherry', findRichText: true), findsOneWidget);
    expect(find.text('标准答案'), findsNothing);
    await tester.runAsync(() async {
      final current = await command.open(_bank, 0);
      await command.move(current, 0);
    });
    await _tap(tester, tiles.first);
    await _wait(tester, () => compare.evaluate().isNotEmpty);
    expect(find.text('A'), findsOneWidget);
    await _tap(tester, compare);
    await _wait(tester, () => reapply.evaluate().isNotEmpty);
    expect(find.text('未作答'), findsOneWidget);
    await _tap(tester, reapply);
    await _wait(tester, () => tiles.evaluate().length == 3);
    expect(tester.widget<CheckboxListTile>(tiles.first).value, isTrue);
    await _tap(tester, tiles.first);
    expect(tester.widget<CheckboxListTile>(tiles.first).value, isFalse);
    expect(find.text('第 1 / 1 题 · 未答'), findsOneWidget);
    await _tap(tester, tiles.first);
    await _tap(tester, tiles.last);
    await _tap(tester, find.text('统一提交'));
    await _wait(tester, () => find.text('确认提交').evaluate().isNotEmpty);
    await tester.pumpAndSettle();
    await _tap(tester, find.text('确认提交'));
    await _wait(tester, () => find.text('原判：正确').evaluate().isNotEmpty);
    final frozen = tester.widgetList<CheckboxListTile>(tiles);
    expect(frozen.map((tile) => tile.value), [true, false, true]);
    expect(frozen.every((tile) => tile.onChanged == null), isTrue);
    expect(sends, isEmpty);
    await _tap(tester, find.text('确认全部结果并结算'));
    await _wait(tester, () => find.text('本次练习已结算').evaluate().isNotEmpty);
    await tester.runAsync(() async {
      final attempt = (await db.query('answer_attempts')).single;
      expect(attempt['correctness'], 1);
      expect(attempt['answer_payload_json'],
          AnswerAttemptPayload.legacyChoice(labels: ['A', 'C']));
    });
    await openRecap(tester);
    expect(find.text('已保存的作答：A、C'), findsOneWidget);
    final options = tester.widgetList<CheckboxListTile>(tiles);
    expect(options.map((tile) => tile.value), [true, false, true]);
    expect(options.every((tile) => tile.onChanged == null), isTrue);
    final wrong = find.widgetWithText(FilterChip, '只看错题');
    await _tap(tester, wrong);
    await _wait(tester, () => find.text('本轮没有错题。').evaluate().isNotEmpty);
    expect(find.text('标准答案'), findsNothing);
    await _tap(tester, wrong);
    await _wait(tester, () => find.text('最终结果：正确').evaluate().isNotEmpty);
    expect(find.text('1 · 正确'), findsOneWidget);
  });

  testWidgets('submission counts the last edit and can jump to a valid blank',
      (tester) async {
    await tester.runAsync(() async {
      final extra = {
        ..._questions.last.toMap(),
        'id': 'removed',
        'created_at': 3
      };
      await db.insert('questions', extra);
      await command.open(_bank, null);
      await db.delete('questions', where: 'id=?', whereArgs: ['removed']);
    });
    await renderPage(tester);
    await tester.enterText(find.byType(TextFormField), '刚填的作答');
    await _tap(tester, find.text('统一提交'));
    await _wait(
        tester,
        () =>
            find.textContaining('已答 1 题，未答 1 题，已失效 1 题').evaluate().isNotEmpty);
    await _tap(tester, find.text('返回首道未答题'));
    await _wait(
        tester, () => find.text('第 2 / 3 题 · 未答').evaluate().isNotEmpty);
    expect(find.text('标准答案'), findsNothing);
    expect(sends, isEmpty);
    await tester.runAsync(() async {
      final s = await command.open(_bank, null);
      expect(s.phase, BatchPracticePhase.answering);
      expect(s.items.first.payload, AnswerAttemptPayload.text(text: '刚填的作答'));
      expect(await db.query('answer_attempts'), isEmpty);
    });
  });

  testWidgets('card jumps to missing manual grade and unlocks settlement',
      (tester) async {
    await tester.runAsync(() async {
      var s = await command.open(_bank, null);
      s = await command.configure(s, PracticeStrategy.self, true);
      for (final item in s.items) {
        s = await command.edit(
            s, item.id, AnswerAttemptPayload.text(text: '作答'));
      }
      s = await command.freeze(s);
      s = await command.decide(s, s.items.first.id, true, manualGrade: 3);
      await command.decide(s, s.items.last.id, true);
    });
    await renderPage(tester);
    final confirm = find.widgetWithText(FilledButton, '确认全部结果并结算');
    expect(tester.widget<FilledButton>(confirm).onPressed, isNull);
    await _tap(tester, find.byTooltip('答题卡'));
    await tester.pumpAndSettle();
    expect(find.text('2 · 正确 · 待评级'), findsOneWidget);
    await _tap(tester, find.text('前往首道待处理题（第 2 题）'));
    await _wait(
        tester, () => find.text('第 2 / 2 题 · 正确 · 待评级').evaluate().isNotEmpty);
    await _tap(tester, find.widgetWithText(ChoiceChip, '困难'));
    await _wait(
        tester, () => tester.widget<FilledButton>(confirm).onPressed != null);
    await _tap(tester, confirm);
    await _wait(tester, () => find.text('本次练习已结算').evaluate().isNotEmpty);
    await tester.runAsync(() async {
      expect(
          (await db.query('review_logs', orderBy: 'question_id'))
              .map((r) => r['grade']),
          [3, 2]);
    });
    expect(sends, isEmpty);
  });

  testWidgets('oversized frozen answer offers self-review after reopen',
      (tester) async {
    strategy = PracticeStrategy.smart;
    await tester.runAsync(() async {
      var s = await command.open(_bank, null);
      s = await command.edit(
          s, s.items.first.id, AnswerAttemptPayload.text(text: '汉' * 3000));
      await command.freeze(s);
    });
    await renderPage(tester);
    await tester.scrollUntilVisible(find.textContaining('超出单次 AI 判题预算'), 450,
        scrollable: find.byType(Scrollable).last);
    expect(find.textContaining('超出单次 AI 判题预算'), findsOneWidget);
    expect(find.text('批量 AI 判题'), findsNothing);
    expect(find.text('重试未完成的 AI 判题'), findsNothing);
    final correct = find.widgetWithText(ChoiceChip, '正确');
    await _tap(tester, correct);
    await _wait(tester, () => tester.widget<ChoiceChip>(correct).selected);
    expect(sends, isEmpty);
  });

  testWidgets(
      'restoring frozen or failed AI review never sends until explicit confirmation',
      (tester) async {
    strategy = PracticeStrategy.smart;
    await renderPage(tester);
    await tester.enterText(find.byType(TextFormField), '作答甲');
    await _tap(tester, find.text('下一题'));
    await _wait(
        tester, () => find.text('第 2 / 2 题 · 未答').evaluate().isNotEmpty);
    await tester.enterText(find.byType(TextFormField), '作答乙');
    await _tap(tester, find.text('统一提交'));
    await _wait(tester, () => find.text('确认提交').evaluate().isNotEmpty);
    await tester.pumpAndSettle();
    await _tap(tester, find.text('确认提交'));
    final send = find.text('批量 AI 判题');
    final retry = find.text('重试未完成的 AI 判题');
    await _wait(tester, () => send.evaluate().isNotEmpty);
    expect(filters, [null]);
    Future<void> reopen() async {
      await tester.pumpWidget(const SizedBox());
      await renderPage(tester);
    }

    await reopen();
    expect(sends, isEmpty);
    await _tap(tester, send);
    await tester.pumpAndSettle();
    expect(sends, isEmpty);
    await _tap(tester, find.text('确认发送'));
    await _wait(
        tester,
        () =>
            retry.evaluate().isNotEmpty &&
            tester
                    .widget<OutlinedButton>(
                        find.widgetWithText(OutlinedButton, '重试未完成的 AI 判题'))
                    .onPressed !=
                null);
    expect(sends, [
      ['作答甲', '作答乙']
    ]);
    await reopen();
    expect(sends, hasLength(1));
    await _tap(tester, retry);
    await tester.pumpAndSettle();
    await _tap(tester, find.text('确认重试'));
    await _wait(
        tester,
        () =>
            tester
                .widget<FilledButton>(
                    find.widgetWithText(FilledButton, '确认全部结果并结算'))
                .onPressed !=
            null);
    expect(sends, [
      ['作答甲', '作答乙'],
      ['作答乙']
    ]);
    expect(tester.takeException(), isNull);
  });
}
