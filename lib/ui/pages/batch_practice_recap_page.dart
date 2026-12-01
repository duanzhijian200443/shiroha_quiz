import 'dart:convert';

import 'package:flutter/material.dart';

import '../../application/practice/batch_practice.dart';
import '../../application/practice/immediate_practice.dart';
import '../../domain/attempt/answer_attempt.dart';
import '../theme/design_tokens.dart';
import '../widgets/batch_practice_content.dart';

const batchPracticeRoundUnavailable = '本轮已被替换或清除，无法继续复盘。';

extension BatchPracticeOutcomeLabel on BatchPracticeOutcome {
  String get label => switch (this) {
        BatchPracticeOutcome.correct => '正确',
        BatchPracticeOutcome.incorrect => '错误',
        BatchPracticeOutcome.unanswered => '未作答',
        BatchPracticeOutcome.invalid => '已失效',
      };
}

class BatchPracticeRecapPage extends StatefulWidget {
  const BatchPracticeRecapPage(
      {super.key, required this.sessionId, required this.readRecap});

  final String sessionId;
  final Future<BatchPracticeRecap?> Function(String sessionId, {int? position})
      readRecap;

  @override
  State<BatchPracticeRecapPage> createState() => _BatchPracticeRecapPageState();
}

class _BatchPracticeRecapPageState extends State<BatchPracticeRecapPage>
    with WidgetsBindingObserver {
  bool _wrongOnly = false;
  int? _index = 0;
  late Future<BatchPracticeRecap?> _read;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _read = _load();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) setState(() => _read = _load());
  }

  Future<BatchPracticeRecap?> _load() =>
      widget.readRecap(widget.sessionId, position: _index);

  List<int> _indices(BatchPracticeSession session, bool wrongOnly) => [
        for (final (index, item) in session.items.indexed)
          if (!wrongOnly ||
              session.settledOutcome(item) == BatchPracticeOutcome.incorrect)
            index,
      ];

  void _select(int? index, bool wrongOnly) {
    setState(() {
      _index = index;
      _wrongOnly = wrongOnly;
      _read = _load();
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
        appBar: AppBar(title: const Text('本轮复盘')),
        body: SafeArea(
            child: Center(
                child: ConstrainedBox(
          constraints:
              const BoxConstraints(maxWidth: DesignTokens.contentMaxWidth),
          child: FutureBuilder<BatchPracticeRecap?>(
            future: _read,
            builder: (context, snapshot) {
              if (snapshot.connectionState != ConnectionState.done) {
                return const Center(child: CircularProgressIndicator());
              }
              if (snapshot.hasError) {
                return Center(
                    child: TextButton(
                        onPressed: () => _select(_index, _wrongOnly),
                        child: const Text('读取复盘失败，点此重试')));
              }
              final recap = snapshot.data;
              if (recap == null) {
                return const Center(child: Text(batchPracticeRoundUnavailable));
              }
              final session = recap.session;
              final indices = _indices(session, _wrongOnly);
              final index = _index;
              final position = index == null ? -1 : indices.indexOf(index);
              return ListView(padding: const EdgeInsets.all(16), children: [
                Row(children: [
                  Expanded(
                      child: Text('答题卡',
                          style: Theme.of(context).textTheme.titleMedium)),
                  FilterChip(
                      label: const Text('只看错题'),
                      selected: _wrongOnly,
                      onSelected: (value) {
                        final next = _indices(session, value);
                        _select(next.contains(index) ? index : next.firstOrNull,
                            value);
                      }),
                ]),
                Wrap(spacing: 8, runSpacing: 4, children: [
                  for (final i in indices)
                    ChoiceChip(
                        label: Text(
                            '${i + 1} · ${session.settledOutcome(session.items[i]).label}'),
                        selected: i == index,
                        onSelected: (_) => _select(i, _wrongOnly)),
                ]),
                if (index == null)
                  const Text('本轮没有错题。')
                else ...[
                  const Divider(),
                  Text('第 ${index + 1} / ${session.items.length} 题',
                      style: Theme.of(context).textTheme.titleMedium),
                  ..._detail(context, recap, session.items[index]),
                  const SizedBox(height: 12),
                  Wrap(spacing: 8, children: [
                    OutlinedButton(
                        onPressed: position > 0
                            ? () => _select(indices[position - 1], _wrongOnly)
                            : null,
                        child: const Text('上一题')),
                    OutlinedButton(
                        onPressed: position + 1 < indices.length
                            ? () => _select(indices[position + 1], _wrongOnly)
                            : null,
                        child: const Text('下一题')),
                  ]),
                ],
              ]);
            },
          ),
        ))));
  }

  List<Widget> _detail(
      BuildContext context, BatchPracticeRecap recap, BatchPracticeItem item) {
    final view = recap.source;
    final payload = item.payload;
    final choices = item.modality == AnswerAttemptModality.choice &&
            payload != null
        ? batchPracticeChoiceKeys(jsonDecode(payload) as Map<String, dynamic>)
        : const <String>[];
    final original = switch (item.original) {
      PracticeVerdict.none => null,
      PracticeVerdict.correct => '原判：正确',
      PracticeVerdict.incorrect => '原判：错误',
      PracticeVerdict.partial => '原判：部分正确',
      PracticeVerdict.failed => '原判：判题未完成',
    };
    return [
      Text('最终结果：${recap.session.settledOutcome(item).label}'),
      if (view != null) ...[
        batchPracticeField(
            context, view.typedStem, view.legacyStem, view.isTyped),
        if (item.modality == AnswerAttemptModality.choice)
          for (final option in view.displayOptions)
            batchPracticeOption(context, view, option, choices, null),
      ] else
        Text(switch (recap.sourceIssue!) {
          BatchRecapSourceIssue.modified => '来源题已修改，无法展示本轮题面和参考内容。',
          BatchRecapSourceIssue.deleted => '来源题已删除，无法展示本轮题面和参考内容。',
          BatchRecapSourceIssue.unreadable => '来源题无法读取，无法展示本轮题面和参考内容。',
        }),
      const SizedBox(height: 8),
      SelectableText(
          '已保存的作答：${payload == null ? '未作答' : batchPracticeAnswerText(payload, view)}'),
      if (original != null) Text(original),
      if (item.feedback.isNotEmpty) Text(item.feedback),
      if (view != null) ...batchPracticeReference(context, view),
    ];
  }
}
