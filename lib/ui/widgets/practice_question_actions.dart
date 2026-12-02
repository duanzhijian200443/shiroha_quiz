import 'package:flutter/material.dart';

import '../../data/models/question.dart';
import '../../services/llm_service.dart';
import '../dependencies/ai_dependencies_scope.dart';
import '../models/practice_question_view.dart';

typedef PracticeVariantGenerator = Future<Question?> Function(Question source);

/// Reuses the existing text-model variant operation and its typed-aware seed.
/// The result stays a preview belonging to the source question's actual bank.
Future<Question> generatePracticeVariant(
    BuildContext context, PracticeQuestionView view,
    {PracticeVariantGenerator? generate}) async {
  final source = view.interactionQuestion;
  if (source == null) throw StateError('题目无法用于生成变种题');
  final operation = generate ??
      LLMService(
              engineRepository:
                  AiDependenciesScope.of(context).engineRepository)
          .generateVariantQuestion;
  final result = await operation(source);
  if (result == null || !(result.id?.startsWith('preview_') ?? false)) {
    throw StateError('未取得可预览的变种题');
  }
  return result.copyWith(bankName: view.bankName);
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
