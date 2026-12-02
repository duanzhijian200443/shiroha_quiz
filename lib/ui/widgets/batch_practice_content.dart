import 'dart:convert';

import 'package:flutter/material.dart';

import '../../application/practice/practice_question_view.dart';
import '../../domain/attempt/answer_attempt.dart';
import '../../domain/content/rich_content.dart';
import 'markdown_extensions.dart';
import 'structured_content_renderer.dart';

Widget batchPracticeField(
    BuildContext context, RichContent? typed, String legacy, bool isTyped) {
  if (isTyped) {
    return typed == null
        ? const Text('无')
        : RichContentRenderer(content: typed);
  }
  return buildLatexWidget(context, legacy.isEmpty ? '无' : legacy);
}

List<String> batchPracticeChoiceKeys(Map<String, dynamic> data) =>
    List<String>.from(data['option_ids'] ?? data['labels'] ?? const []);

String batchPracticeAnswerText(String payload, PracticeQuestionContent? view) {
  final data = jsonDecode(payload) as Map<String, dynamic>;
  if (data['text'] case final String text) return text;
  if (data['kind'] == 'image') {
    final transcription = data['transcription'] as String? ?? '';
    return transcription.isEmpty ? '图片作答（无文字转录）' : '图片作答：$transcription';
  }
  final labels = {
    for (final option in view?.displayOptions ?? const <PracticeOptionView>[])
      option.optionId ?? option.label: option.label
  };
  final choices = batchPracticeChoiceKeys(data);
  if (view == null && data['kind'] == 'choice') {
    return '选项标识 ${choices.join('、')}';
  }
  return choices.map((id) => labels[id] ?? id).join('、');
}

Widget batchPracticeOption(
    BuildContext context,
    PracticeQuestionContent view,
    PracticeOptionView option,
    List<String> choices,
    ValueChanged<String?>? edit) {
  final key = option.optionId ?? option.label;
  final selected = choices.contains(key);
  final raw = (option.legacyRaw ?? '').trim();
  // An old option may already include its letter. Only treat the actual
  // option label with a boundary as a label ("Apple" remains intact).
  final label = RegExp.escape(option.label);
  final hasLabel = !view.isTyped &&
      RegExp('^(?:$label(?:[.．、:：)]|\\s|\$)|[（(]$label[）)])',
              caseSensitive: false)
          .hasMatch(raw);
  return CheckboxListTile(
      value: selected,
      controlAffinity: ListTileControlAffinity.leading,
      title: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        if (!hasLabel) Text('${option.label}. '),
        Expanded(
            child: batchPracticeField(
                context, option.typedContent, raw, view.isTyped)),
      ]),
      onChanged: edit == null
          ? null
          : (checked) {
              final keys =
                  view.allowsMultipleChoices ? {...choices} : <String>{};
              if (checked == true) {
                keys.add(key);
              } else {
                keys.remove(key);
              }
              final ordered = view.displayOptions
                  .map((o) => o.optionId ?? o.label)
                  .where(keys.contains)
                  .toList();
              edit(ordered.isEmpty
                  ? null
                  : view.isTyped
                      ? AnswerAttemptPayload.choice(optionIds: ordered)
                      : AnswerAttemptPayload.legacyChoice(labels: ordered));
            });
}

List<Widget> batchPracticeReference(
    BuildContext context, PracticeQuestionContent view) {
  final raw = view.legacyRawExplanation;
  final explanation =
      raw != null && raw.isNotEmpty ? raw : view.legacyExplanation ?? '';
  return [
    const Divider(),
    const Text('标准答案'),
    batchPracticeField(
        context, view.typedAnswer, view.legacyAnswer, view.isTyped),
    if (view.typedExplanation != null || explanation.isNotEmpty) ...[
      const Text('解析'),
      batchPracticeField(
          context, view.typedExplanation, explanation, view.isTyped),
    ],
  ];
}
