import 'package:flutter/material.dart';

import '../../application/practice/practice_variant_preview.dart';
import '../../data/models/practice_variant_question_adapter.dart';
import '../../data/models/question.dart';
import '../dependencies/ai_dependencies_scope.dart';
import '../models/practice_question_view.dart';

/// Sends the existing typed-aware seed through the injected Application entry.
Future<Question> generatePracticeVariant(
    BuildContext context, PracticeQuestionView view) async {
  final source = view.interactionQuestion;
  if (source == null) throw StateError('题目无法用于生成变种题');
  final service = AiDependenciesScope.maybeOf(context)?.practiceVariantPreview;
  if (service == null) {
    throw const PracticeVariantPreviewException('变种题生成服务不可用');
  }
  return PracticeVariantQuestionAdapter.toQuestion(await service.generate(
    PracticeVariantQuestionAdapter.fromQuestion(source),
  ));
}

Future<bool> confirmPracticeQuestionDeletion(BuildContext context) async =>
    await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('确认删除'),
        content: const Text(
          '将删除此题以及相关的复习状态和复习日志；历史作答记录会保留，'
          '来源文件不会被删除。如果题目仍被试卷引用，删除会被阻止。'
          '此操作不可恢复。',
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消')),
          TextButton(
              onPressed: () => Navigator.pop(ctx, true),
              style: TextButton.styleFrom(
                  foregroundColor: Theme.of(ctx).colorScheme.error),
              child: const Text('彻底删除')),
        ],
      ),
    ) ??
    false;
