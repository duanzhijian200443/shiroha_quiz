// R8B WrongBookPage V2-first acceptance (Application ports, synthetic
// fixtures; no real database, OCR, Provider, or network).
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shiroha_quiz/application/questions/question_list_query_port.dart';
import 'package:shiroha_quiz/application/questions/question_mutation_command.dart';
import 'package:shiroha_quiz/application/questions/question_presentation_read.dart';
import 'package:shiroha_quiz/application/safe_write/typed_answer_command.dart';
import 'package:shiroha_quiz/domain/content/content_node.dart';
import 'package:shiroha_quiz/domain/content/rich_content.dart';
import 'package:shiroha_quiz/domain/question/question_draft_v2.dart';
import 'package:shiroha_quiz/ui/pages/profile_page.dart';
import 'package:shiroha_quiz/ui/pages/question_edit_screen.dart';
import 'package:shiroha_quiz/ui/pages/typed_answer_repair_screen.dart';
import 'package:shiroha_quiz/ui/pages/wrong_book_page.dart';
import 'package:shiroha_quiz/ui/widgets/persisted_question_card.dart';
import 'package:shiroha_quiz/ui/widgets/structured_content_renderer.dart';

RichContent _text(String text) {
  return RichContent(nodes: <ContentNode>[TextNode(text)]);
}

QuestionPresentationReviewMetrics _metrics({
  int lapses = 1,
  double difficulty = 5.0,
  double stability = 1.0,
  int lastLapseTime = 100,
}) {
  return QuestionPresentationReviewMetrics(
    lapses: lapses,
    difficulty: difficulty,
    stability: stability,
    lastLapseTime: lastLapseTime,
  );
}

class _WrongBookPorts extends Fake
    implements
        QuestionListQueryPort,
        QuestionMutationPersistencePort,
        TypedAnswerPersistencePort {
  _WrongBookPorts({required List<QuestionPresentationRead> rows})
      : rows = List<QuestionPresentationRead>.from(rows);

  /// Rows already selected and ordered by the query. R8 tests cover the SQL.
  final List<QuestionPresentationRead> rows;
  final List<String> deletedIds = <String>[];
  int wrongReadCalls = 0;
  bool failLoad = false;
  bool failDelete = false;

  @override
  Future<List<QuestionPresentationRead>> listQuestionsForBank(
      String bankName) async {
    expect(bankName, '🔥 全局错题本');
    wrongReadCalls++;
    if (failLoad) throw StateError('synthetic load failure');
    return rows;
  }

  @override
  Future<void> deleteQuestion(String id) async {
    deletedIds.add(id);
    if (failDelete) throw StateError('synthetic delete failure');
    // FK-cascade analog: the sidecar-backed typed row disappears with its
    // parent row.
    rows.removeWhere((question) => question.storageId == id);
  }

  @override
  Future<void> updateQuestion(Map<String, dynamic> question) async {
    final id = question['id'] as String;
    final index = rows.indexWhere((row) => row.storageId == id);
    final row = rows[index] as LegacyQuestionPresentationRead;
    rows[index] = _legacyRow(id,
        content: question['content'] as String,
        reviewMetrics: row.reviewMetrics);
  }
}

TypedQuestionPresentationRead _typedRow(
  String storageId, {
  RichContent? stem,
  QuestionPresentationReviewMetrics? reviewMetrics,
}) {
  return TypedQuestionPresentationRead(
    storageId: storageId,
    bankName: 'synthetic_bank',
    createdAt: 2,
    draft: QuestionDraftV2(
      questionId: 'typed_question_$storageId',
      kind: QuestionKind.singleChoice,
      stem: stem ?? _text('Typed wrong stem.'),
    ),
    reviewMetrics: reviewMetrics,
  );
}

LegacyQuestionPresentationRead _legacyRow(
  String storageId, {
  String content = 'Legacy wrong content.',
  QuestionPresentationReviewMetrics? reviewMetrics,
}) {
  return LegacyQuestionPresentationRead(
    storageId: storageId,
    type: 0,
    content: content,
    options: '["A. legacy option body"]',
    answer: 'A',
    createdAt: 1,
    bankName: 'synthetic_bank',
    explanation: 'Legacy explanation.',
    rawExplanation: null,
    reviewMetrics: reviewMetrics,
  );
}

Future<void> _pumpPage(
  WidgetTester tester,
  _WrongBookPorts repository,
) async {
  await tester.pumpWidget(
    MaterialApp(
      home: WrongBookPage(
        questionListQuery: repository,
        questionMutationCommand: QuestionMutationCommand(repository),
        typedAnswerCommand: TypedAnswerCommand(repository),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('the historical Profile entry forwards its configured ports',
      (tester) async {
    final ports = _WrongBookPorts(rows: [_legacyRow('attempt_only')]);
    await tester.pumpWidget(MaterialApp(
        home: ProfilePage(
      questionListQuery: ports,
      questionMutationPersistence: ports,
      typedAnswerPersistence: ports,
    )));
    await tester.tap(find.text('错题本'));
    await tester.pumpAndSettle();
    expect(find.text('Legacy wrong content.'), findsOneWidget);
    expect(ports.wrongReadCalls, 1);
  });

  testWidgets('an empty query result displays an empty wrong book',
      (tester) async {
    final ports = _WrongBookPorts(rows: []);
    await _pumpPage(tester, ports);
    expect(ports.wrongReadCalls, 1);
    expect(find.text('错题本还是空的'), findsOneWidget);
  });

  testWidgets(
    '81: renders every returned member, including one without review state',
    (tester) async {
      final repository = _WrongBookPorts(
        rows: <QuestionPresentationRead>[
          _typedRow(
            'typed_lapsed',
            stem: _text('Typed sidecar stem.'),
            reviewMetrics: _metrics(lapses: 2, difficulty: 6.5, stability: 3.2),
          ),
          _legacyRow(
            'legacy_lapsed',
            content: 'Legacy lapsed content.',
          ),
        ],
      );
      await _pumpPage(tester, repository);

      expect(repository.wrongReadCalls, 1);
      expect(find.byType(PersistedQuestionCard), findsNWidgets(2));
      expect(find.text('Typed sidecar stem.'), findsOneWidget);
      expect(find.text('Legacy lapsed content.'), findsOneWidget);
      expect(find.textContaining('错误次数：'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    '82: typed rows render sidecar authority with no V1 decoy',
    (tester) async {
      final repository = _WrongBookPorts(
        rows: <QuestionPresentationRead>[
          _typedRow('typed_lapsed', stem: _text('Typed sidecar stem.')),
        ],
      );
      await _pumpPage(tester, repository);

      expect(find.text('Typed sidecar stem.'), findsOneWidget);
      // The V1 compatibility placeholder must never surface for typed rows,
      // and typed content never goes through the legacy renderer.
      expect(find.text('无题干'), findsNothing);
      expect(
        find.descendant(
          of: find.byType(PersistedQuestionCard),
          matching: find.byType(StructuredContentRenderer),
        ),
        findsNothing,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    '83: keeps the query order including rows with the same lapse time',
    (tester) async {
      final repository = _WrongBookPorts(
        rows: <QuestionPresentationRead>[
          _typedRow(
            'newer',
            stem: _text('Newer lapse.'),
            reviewMetrics: _metrics(lastLapseTime: 100),
          ),
          _legacyRow(
            'older',
            content: 'Older lapse.',
            reviewMetrics: _metrics(lastLapseTime: 100),
          ),
        ],
      );
      await _pumpPage(tester, repository);

      final newerY = tester.getTopLeft(find.text('Newer lapse.')).dy;
      final olderY = tester.getTopLeft(find.text('Older lapse.')).dy;
      expect(newerY, lessThan(olderY));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    '84: typed explicit empty stem never falls back to a decoy',
    (tester) async {
      final repository = _WrongBookPorts(
        rows: <QuestionPresentationRead>[
          _typedRow(
            'typed_empty',
            stem: RichContent(nodes: const <ContentNode>[]),
            reviewMetrics: _metrics(),
          ),
        ],
      );
      await _pumpPage(tester, repository);

      expect(find.text('无题干'), findsNothing);
      expect(find.textContaining('Typed wrong stem.'), findsNothing);
      expect(find.text('暂无答案，点击手动补充'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    '85: review metrics render from reviewMetrics for typed and legacy rows',
    (tester) async {
      final repository = _WrongBookPorts(
        rows: <QuestionPresentationRead>[
          _typedRow(
            'typed_lapsed',
            stem: _text('Typed metrics stem.'),
            reviewMetrics: _metrics(lapses: 2, difficulty: 6.5, stability: 3.2),
          ),
          _legacyRow(
            'legacy_lapsed',
            content: 'Legacy metrics content.',
            reviewMetrics: _metrics(lapses: 4, difficulty: 7.0, stability: 5.5),
          ),
        ],
      );
      await _pumpPage(tester, repository);

      expect(find.text('错误次数：2'), findsOneWidget);
      expect(find.text('难度系数：6.50'), findsOneWidget);
      expect(find.text('稳定性：3.20'), findsOneWidget);
      expect(find.text('错误次数：4'), findsOneWidget);
      expect(find.text('难度系数：7.00'), findsOneWidget);
      expect(find.text('稳定性：5.50'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    '86: typed rows cannot open the legacy editor',
    (tester) async {
      final repository = _WrongBookPorts(
        rows: <QuestionPresentationRead>[
          _typedRow('typed_lapsed', stem: _text('Typed stem.')),
        ],
      );
      await _pumpPage(tester, repository);

      final button = tester.widget<TextButton>(
        find.widgetWithText(TextButton, '编辑题目'),
      );
      expect(button.onPressed, isNull);

      await tester.tap(find.text('编辑题目'));
      await tester.pumpAndSettle();
      expect(find.byType(QuestionEditScreen), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    '86b: typed rows open the typed repair screen from the empty prompt',
    (tester) async {
      final repository = _WrongBookPorts(
        rows: <QuestionPresentationRead>[
          _typedRow('typed_lapsed', stem: _text('Typed stem.')),
        ],
      );
      await _pumpPage(tester, repository);

      await tester.tap(find.text('暂无答案，点击手动补充'));
      await tester.pumpAndSettle();

      expect(find.byType(TypedAnswerRepairScreen), findsOneWidget);
      expect(find.text('Typed stem.'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    '87: legacy rows keep the legacy editor and reload on success',
    (tester) async {
      final repository = _WrongBookPorts(
        rows: <QuestionPresentationRead>[
          _legacyRow('legacy_lapsed', content: 'Legacy content.'),
        ],
      );
      await _pumpPage(tester, repository);
      expect(repository.wrongReadCalls, 1);

      await tester.tap(find.text('编辑题目'));
      await tester.pumpAndSettle();
      expect(find.byType(QuestionEditScreen), findsOneWidget);

      await tester.tap(find.text('Legacy content.'));
      await tester.pump();
      final field = find.byWidgetPredicate(
          (w) => w is TextField && w.controller?.text == 'Legacy content.');
      await tester.enterText(field, 'Edited legacy content.');
      await tester.tap(find.widgetWithText(TextButton, '保存'));
      await tester.pumpAndSettle();

      expect(find.byType(QuestionEditScreen), findsNothing);
      expect(repository.wrongReadCalls, 2);
      expect(find.text('Edited legacy content.'), findsOneWidget);
    },
  );

  testWidgets(
    '88: typed delete passes the storage id and reloads (sidecar cascade)',
    (tester) async {
      final repository = _WrongBookPorts(
        rows: <QuestionPresentationRead>[
          _typedRow('typed_delete', stem: _text('Delete me.')),
          _legacyRow('legacy_keep', content: 'Keep me.'),
        ],
      );
      await _pumpPage(tester, repository);

      final typedCard = find.ancestor(
        of: find.text('Delete me.'),
        matching: find.byType(PersistedQuestionCard),
      );
      await tester.tap(
        find.descendant(
          of: typedCard,
          matching: find.byIcon(Icons.delete_outline),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('AnswerAttempt'), findsOneWidget);
      expect(find.textContaining('来源文件'), findsOneWidget);
      await tester.tap(find.widgetWithText(ElevatedButton, '删除'));
      await tester.pumpAndSettle();

      expect(repository.deletedIds, <String>['typed_delete']);
      expect(repository.wrongReadCalls, 2);
      expect(find.text('Delete me.'), findsNothing);
      expect(find.text('Keep me.'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    '89: delete failure shows the fixed message only',
    (tester) async {
      final repository = _WrongBookPorts(
        rows: <QuestionPresentationRead>[
          _typedRow('typed_fail', stem: _text('Stem.')),
        ],
      )..failDelete = true;
      await _pumpPage(tester, repository);

      await tester.tap(find.byIcon(Icons.delete_outline));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(ElevatedButton, '删除'));
      await tester.pumpAndSettle();

      expect(find.text('删除失败，请稍后重试'), findsOneWidget);
      expect(find.textContaining('StateError'), findsNothing);
      expect(repository.deletedIds, contains('typed_fail'));
    },
  );

  testWidgets(
    '90/91: load failure shows the fixed error page and retry reloads',
    (tester) async {
      final repository = _WrongBookPorts(
        rows: <QuestionPresentationRead>[
          _legacyRow('legacy_lapsed'),
        ],
      )..failLoad = true;
      await _pumpPage(tester, repository);

      expect(
        find.text('错题本中存在无法安全读取的题目，请重试或修复数据'),
        findsOneWidget,
      );
      expect(find.textContaining('StateError'), findsNothing);
      expect(find.textContaining('synthetic load failure'), findsNothing);
      expect(find.byType(PersistedQuestionCard), findsNothing);

      repository.failLoad = false;
      await tester.tap(find.text('重试'));
      await tester.pumpAndSettle();

      expect(repository.wrongReadCalls, 2);
      expect(find.byType(PersistedQuestionCard), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
}
