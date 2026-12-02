import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shiroha_quiz/application/import/snapshot_import.dart';
import 'package:shiroha_quiz/domain/content/content_node.dart';
import 'package:shiroha_quiz/domain/content/rich_content.dart';
import 'package:shiroha_quiz/domain/question/question_draft_v2.dart';
import 'package:shiroha_quiz/ui/dependencies/snapshot_import_scope.dart';
import 'package:shiroha_quiz/ui/import_review/snapshot_import_screen.dart';
import 'package:shiroha_quiz/ui/pages/import_staging_screen.dart';

final class _Import extends Fake implements SnapshotImport {
  @override
  Future<Map<int, String>> conflicts(
          SnapshotPreview preview, SnapshotTarget target) async =>
      {};
  final draft = QuestionDraftV2(
      questionId: '11111111-1111-4111-8111-111111111111',
      kind: QuestionKind.shortAnswer,
      stem: RichContent(nodes: [const TextNode('例题')]),
      explanation: RichContent(nodes: []));
  late final preview = SnapshotPreview(
      'package', 'digest', '题目包', [(itemKey: 'q', draft: draft)]);
  late SnapshotReview current = SnapshotReview(
      taskId: 'task',
      bankName: '练习库',
      revision: 1,
      state: 'pending',
      itemCount: 1,
      items: [
        SnapshotItem.initial('q', '22222222-2222-4222-8222-222222222222', draft)
      ]);
  int adopts = 0, finishes = 0, opens = 0;
  bool loseResponse = false;

  @override
  SnapshotPreview inspect(Uint8List bytes, {String displayName = '题目快照'}) =>
      preview;
  @override
  Future<List<String>> banks() async => ['练习库'];
  @override
  Future<SnapshotTarget> target(String bankName) async =>
      SnapshotTarget(bankName, null, 'anchor', 'digest');
  @override
  Future<SnapshotReview> adopt(
      SnapshotPreview preview, SnapshotTarget target) async {
    adopts++;
    return current;
  }

  @override
  Future<SnapshotReview> open(String taskId) async {
    opens++;
    return current;
  }

  @override
  Future<SnapshotReview> save(
      SnapshotReview review, List<SnapshotItem> items) async {
    return current = SnapshotReview(
        taskId: review.taskId,
        bankName: review.bankName,
        state: 'pending',
        revision: review.revision + 1,
        itemCount: 1,
        items: items);
  }

  @override
  Future<SnapshotReview> finish(SnapshotReview review) async {
    finishes++;
    current = SnapshotReview(
        taskId: review.taskId,
        bankName: review.bankName,
        state: 'imported',
        revision: review.revision,
        itemCount: 1,
        mapping: {'q': 'storage'});
    if (loseResponse) throw const SnapshotImportException('outcome_unknown');
    return current;
  }
}

void main() {
  testWidgets('选择文件及目标只做校验，审校接受后才能正式确认', (tester) async {
    final service = _Import();
    await tester.pumpWidget(MaterialApp(
        home: SnapshotImportScreen(
            service: service,
            pick: () async =>
                (name: '练习.shiroha-content', bytes: Uint8List.fromList([1])))));
    await tester.tap(find.text('选择 .shiroha-content 文件'));
    await tester.pumpAndSettle();
    expect(find.text('格式校验通过，共 1 题。'), findsOneWidget);
    expect(
        tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, '进入审校'))
            .onPressed,
        isNull);
    await tester.tap(find.text('选择已有题库'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('练习库'));
    await tester.pumpAndSettle();
    expect(service.adopts, 0);
    await tester.tap(find.text('进入审校'));
    await tester.pumpAndSettle();
    expect(service.adopts, 1);
    expect(service.finishes, 0);
    expect(find.text('未提供'), findsOneWidget);
    expect(find.text('明确为空'), findsOneWidget);
    await tester.tap(find.text('接受'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('确认入库（1 题）'));
    await tester.tap(find.text('确认入库（1 题）'));
    await tester.pumpAndSettle();
    expect(service.finishes, 1);
    expect(find.text('已导入 1 题，拒绝 0 题'), findsOneWidget);
  });
  testWidgets('原任务重开绕开自动修复，响应丢失只查询原结果', (tester) async {
    final service = _Import()..loseResponse = true;
    var preferenceReads = 0;
    await tester.pumpWidget(SnapshotImportScope(
        service: service,
        child: MaterialApp(
            home: ImportStagingScreen(
                parsedQuestions: const [],
                taskId: 'task',
                diagnostics: const {
                  '_importEntry': snapshotEntry,
                  '_importStorageReason': snapshotReason
                },
                importPreferencesLoader: () async {
                  preferenceReads++;
                  throw StateError('unexpected');
                }))));
    await tester.pumpAndSettle();
    expect(service.opens, 1);
    await tester.tap(find.text('接受'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('确认入库（1 题）'));
    await tester.tap(find.text('确认入库（1 题）'));
    await tester.pumpAndSettle();
    expect(service.finishes, 1);
    await tester.ensureVisible(find.text('查询原任务与结果'));
    await tester.tap(find.text('查询原任务与结果'));
    await tester.pumpAndSettle();
    expect(service.opens, 2);
    expect(service.finishes, 1);
    expect(preferenceReads, 0);
    expect(find.text('已导入 1 题，拒绝 0 题'), findsOneWidget);
  });
}
