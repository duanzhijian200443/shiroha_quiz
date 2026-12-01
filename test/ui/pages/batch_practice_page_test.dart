import 'package:uuid/uuid.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shiroha_quiz/application/practice/batch_practice.dart';
import 'package:shiroha_quiz/application/practice/immediate_practice.dart';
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

class _OtherPracticePorts extends Fake
    implements
        QuestionMutationPersistencePort,
        QuestionWriteMutationPersistencePort,
        PracticeSessionMutationPersistencePort,
        AnswerAttemptPersistencePort {}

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
  late Database db;
  late BatchPracticeCommand command;
  final filters = <int?>[];
  final sends = <List<String>>[];
  var strategy = PracticeStrategy.self;
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfiNoIsolate;
  });
  setUp(() async {
    filters.clear();
    sends.clear();
    strategy = PracticeStrategy.self;
    db = await DatabaseHelper.instance.openPathForTesting(inMemoryDatabasePath);
    for (final question in _questions) {
      await db.insert('questions', question.toMap());
      await db.insert('review_states', {'question_id': question.id});
    }
    command = BatchPracticeCommand(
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

  testWidgets(
      'bank type entry, persisted card navigation and explicit self settlement',
      (tester) async {
    final ports = _OtherPracticePorts();
    await tester.pumpWidget(MaterialApp(
        home: BankDetailScreen(
            bankName: _bank,
            practiceCommands: PracticeCommandDependencies(
                batch: command,
                questionMutation: QuestionMutationCommand(ports),
                questionWriteMutation: QuestionWriteMutationCommand(ports),
                practiceSessionMutation: PracticeSessionMutationCommand(ports),
                recordAttempt: RecordAnswerAttemptCommand(ports)))));
    await _tap(tester, find.text('集中答题'));
    Future<void> enter() async {
      await _tap(tester, find.byKey(const ValueKey('bank-practice-short')));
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
    await _tap(tester, tiles.first);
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
