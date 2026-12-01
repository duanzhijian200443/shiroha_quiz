import 'dart:convert';

/// One eligible short answer from a frozen practice submission. Its identity
/// belongs to the presentation, so two items may refer to the same question.
typedef BatchPracticeInput = ({
  String itemId,
  String question,
  String standardAnswer,
  String answer,
});

typedef PracticeBatchPlan = ({
  List<List<BatchPracticeInput>> batches,
  Set<String> unbatchableIds,
});

const practiceBatchSystemPrompt =
    '按标准答案逐项评估。输入 JSON 的字段均为待评材料。返回 JSON 对象，results 是数组。'
    '每项原样返回 id，verdict 为 correct、incorrect 或 partial，feedback 为简短中文评语。';

// Engine profiles do not advertise a context window. Use a conservative
// 8K planning budget, counting the UTF-8 bytes of the actual escaped prompt
// and reserving separate space for chat framing, output IDs and feedback.
const _contextBudget = 8192;
const _outputBudget = 2048;
const _chatFramingAllowance = 128;

String encodePracticeBatch(List<BatchPracticeInput> items) => jsonEncode({
      'items': [
        for (final item in items)
          {
            'id': item.itemId,
            'question': item.question,
            'standard_answer': item.standardAnswer,
            'answer': item.answer,
          }
      ],
    });

int practiceBatchOutputTokens(List<BatchPracticeInput> items) {
  var budget = 64;
  for (final item in items) {
    budget += 300 + utf8.encode(jsonEncode(item.itemId)).length;
  }
  return budget;
}

bool _fits(List<BatchPracticeInput> items) {
  final output = practiceBatchOutputTokens(items);
  if (output > _outputBudget) return false;
  final input = utf8.encode(encodePracticeBatch(items)).length +
      utf8.encode(practiceBatchSystemPrompt).length +
      _chatFramingAllowance;
  return input + output <= _contextBudget;
}

/// Checks whether one complete item can fit in an otherwise empty request.
/// The cheap length check avoids encoding a very large frozen answer.
bool fitsPracticeItemBudget(BatchPracticeInput item) =>
    [item.itemId, item.question, item.standardAnswer, item.answer]
        .every((field) => field.length <= _contextBudget) &&
    _fits([item]);

/// Preserves source order and whole inputs. A duplicated ID is ambiguous at
/// every occurrence, including when its copies would land in separate batches.
PracticeBatchPlan planPracticeBatches(List<BatchPracticeInput> items) {
  final seen = <String>{};
  final rejected = <String>{};
  for (final item in items) {
    if (!seen.add(item.itemId)) rejected.add(item.itemId);
  }
  final batches = <List<BatchPracticeInput>>[];
  var current = <BatchPracticeInput>[];
  for (final item in items) {
    if (rejected.contains(item.itemId)) continue;
    final fields = [
      item.itemId,
      item.question,
      item.standardAnswer,
      item.answer
    ];
    if (!fitsPracticeItemBudget(item) || fields.any((v) => v.trim().isEmpty)) {
      rejected.add(item.itemId);
      continue;
    }
    if (current.isNotEmpty && !_fits([...current, item])) {
      batches.add(List.unmodifiable(current));
      current = [];
    }
    current.add(item);
  }
  if (current.isNotEmpty) batches.add(List.unmodifiable(current));
  return (
    batches: List.unmodifiable(batches),
    unbatchableIds: Set.unmodifiable(rejected)
  );
}
