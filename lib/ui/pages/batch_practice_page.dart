import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';

import '../../application/practice/batch_practice.dart';
import '../../application/practice/immediate_practice.dart';
import '../../application/practice/practice_question_view.dart';
import '../../application/study_activity/study_activity_contracts.dart';
import '../../domain/attempt/answer_attempt.dart';
import '../../domain/content/rich_content.dart';
import '../../domain/study_activity/study_activity_values.dart';
import '../dependencies/study_activity_dependencies_scope.dart';
import '../study_activity/study_activity_route_binding.dart';
import '../theme/design_tokens.dart';
import '../widgets/markdown_extensions.dart';
import '../widgets/structured_content_renderer.dart';

enum _SubmitAction { firstBlank, freeze }

class BatchPracticePage extends StatefulWidget {
  const BatchPracticePage(
      {super.key,
      required this.bankName,
      this.filterType,
      required this.command});
  final String bankName;
  final int? filterType;
  final BatchPracticeCommand command;

  @override
  State<BatchPracticePage> createState() => _BatchPracticePageState();
}

class _BatchPracticePageState extends State<BatchPracticePage> {
  BatchPracticeSession? _session;
  StudyActivityRouteBinding? _activity;
  bool _busy = false;
  bool _judging = false;
  bool _closing = false;
  bool _dirty = false;
  // Reloading authoritative progress may replace the text of the same item.
  int _editorGeneration = 0;
  String? _draft;
  Future<void>? _saving;
  String? _error;

  @override
  void initState() {
    super.initState();
    _open();
  }

  @override
  void dispose() {
    _activity?.dispose();
    super.dispose();
  }

  Future<void> _open() async {
    if (_busy || _dirty) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final session =
          await widget.command.open(widget.bankName, widget.filterType);
      if (mounted) {
        _editorGeneration++;
        _showSession(session);
      }
    } on BatchPracticeEmpty {
      if (mounted) setState(() => _error = '当前没有可练习的题目');
    } catch (_) {
      if (mounted) setState(() => _error = '无法读取本次练习，请重试');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _showSession(BatchPracticeSession session) {
    setState(() {
      _session = session;
      _error = null;
    });
    if (session.phase == BatchPracticePhase.completed) {
      _activity?.end(StudyActivityEndReason.submitted);
      _activity?.dispose();
      _activity = null;
    } else if (session.items.isNotEmpty && _activity == null) {
      final service = StudyActivityDependenciesScope.maybeOf(context)?.service;
      if (service != null) {
        _activity = StudyActivityRouteBinding(
            service: service,
            descriptor: StudyActivityRouteDescriptor(
                scene: StudyActivityScene.ordinaryPractice,
                context: StudyActivityContext(bankName: widget.bankName)));
        unawaited(_activity!.begin());
      }
    }
  }

  Future<T> _covered<T>(Future<T> Function() show) =>
      _activity?.duringTemporaryCover(show) ?? show();

  // Save serially against the latest revision. Input remains responsive while a
  // write is pending, and each subsequent action waits for the latest edit.
  void _edit(String? payload) {
    if (_busy || _closing) return;
    setState(() {
      _draft = payload;
      _dirty = true;
      _error = null;
    });
    unawaited(_save());
  }

  Future<void> _save() =>
      _saving ??= _drainEdits().whenComplete(() => _saving = null);

  Future<void> _drainEdits() async {
    while (mounted && _dirty) {
      final session = _session!;
      final item = session.items[session.currentIndex];
      final payload = _draft;
      try {
        final updated = await widget.command.edit(session, item.id, payload);
        if (!mounted) return;
        setState(() {
          _session = updated;
          if (payload == _draft) _dirty = false;
          _error = null;
        });
      } catch (_) {
        if (mounted) setState(() => _error = '作答未保存，请重试');
        return;
      }
    }
  }

  Future<void> _act(
      Future<BatchPracticeSession> Function(BatchPracticeSession) action,
      {bool judging = false}) async {
    if (_busy || _closing) return;
    setState(() {
      _busy = true;
      _judging = judging;
    });
    try {
      await _save();
      if (!mounted || _dirty || _closing) return;
      final result = await action(_session!);
      if (mounted && !_closing) _showSession(result);
    } on BatchPracticeEmpty {
      if (mounted) setState(() => _error = '当前没有可练习的题目');
    } catch (_) {
      if (mounted && !_closing) {
        setState(() => _error = '操作未完成，请重新载入已保存的进度');
      }
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _judging = false;
        });
      }
    }
  }

  Future<void> _exit() async {
    if (_closing || (_busy && !_judging)) return;
    setState(() => _closing = true);
    await _save();
    if (!mounted) return;
    if (_dirty) {
      final leave = await _ask('作答尚未保存', '退出后只能恢复上一次成功保存的内容。', '放弃本次修改并退出');
      if (!mounted) return;
      if (!leave) {
        setState(() => _closing = false);
        return;
      }
    }
    Navigator.of(context).pop();
  }

  Future<bool> _ask(String title, String message, String accept) async =>
      await _covered<bool?>(() => showDialog<bool>(
          context: context,
          builder: (ctx) =>
              AlertDialog(title: Text(title), content: Text(message), actions: [
                TextButton(
                    onPressed: () => Navigator.pop(ctx, false),
                    child: const Text('取消')),
                FilledButton(
                    onPressed: () => Navigator.pop(ctx, true),
                    child: Text(accept)),
              ]))) ??
      false;

  Future<void> _freeze() => _act((session) async {
        // _act drains pending input before taking the counts and revision.
        final valid = session.items.where((item) => !item.invalid);
        final answered = valid.where((item) => item.payload != null).length;
        final blank = valid.length - answered;
        final invalid = session.items.length - valid.length;
        final firstBlank =
            session.items.indexWhere((i) => !i.invalid && i.payload == null);
        final action = await _covered(() => showDialog<_SubmitAction>(
              context: context,
              builder: (ctx) => AlertDialog(
                title: const Text('统一提交本次作答？'),
                content: Text(
                    '已答 $answered 题，未答 $blank 题，已失效 $invalid 题。提交后答案将锁定，未答和失效题跳过结算。'),
                actions: [
                  TextButton(
                      onPressed: () => Navigator.pop(ctx),
                      child: const Text('取消')),
                  if (firstBlank >= 0)
                    TextButton(
                        onPressed: () =>
                            Navigator.pop(ctx, _SubmitAction.firstBlank),
                        child: const Text('返回首道未答题')),
                  FilledButton(
                      onPressed: () => Navigator.pop(ctx, _SubmitAction.freeze),
                      child: const Text('确认提交')),
                ],
              ),
            ));
        if (!mounted || action == null) return session;
        if (action == _SubmitAction.firstBlank) {
          return firstBlank == session.currentIndex
              ? session
              : widget.command.move(session, firstBlank);
        }
        return widget.command.freeze(session);
      });

  Future<void> _ai(bool retry) async {
    final accepted = await _ask(
        retry ? '重试 AI 判题？' : '提交 AI 判题？',
        retry
            ? '尚未取得结果的题目将再次发送；上次中断的请求可能已被服务处理。'
            : '将需要判定的简答题题干、参考答案和你的作答发送给已配置的文本模型。',
        retry ? '确认重试' : '确认发送');
    if (!mounted || !accepted) return;
    await _act(
        (s) => widget.command.judgeAi(s,
            retry: retry,
            canContinue: () => mounted && !_closing,
            onProgress: (updated) {
              if (mounted && !_closing) _showSession(updated);
            }),
        judging: true);
  }

  Future<void> _settings(BatchPracticeSession session) async {
    var strategy = session.strategy;
    var manual = session.manualRating;
    final apply = await _covered(() => showDialog<bool>(
        context: context,
        builder: (ctx) => StatefulBuilder(
            builder: (ctx, change) => AlertDialog(
                    title: const Text('本次练习设置'),
                    scrollable: true,
                    content: Column(mainAxisSize: MainAxisSize.min, children: [
                      DropdownButton<PracticeStrategy>(
                          isExpanded: true,
                          value: strategy,
                          items: const [
                            DropdownMenuItem(
                                value: PracticeStrategy.smart,
                                child: Text('智能判题')),
                            DropdownMenuItem(
                                value: PracticeStrategy.mixed,
                                child: Text('混合自评')),
                            DropdownMenuItem(
                                value: PracticeStrategy.self,
                                child: Text('完全自评')),
                          ],
                          onChanged: (v) {
                            if (v != null) change(() => strategy = v);
                          }),
                      SwitchListTile(
                          title: const Text('手动选择记忆评级'),
                          value: manual,
                          onChanged: (v) => change(() => manual = v)),
                    ]),
                    actions: [
                      TextButton(
                          onPressed: () => Navigator.pop(ctx),
                          child: const Text('取消')),
                      FilledButton(
                          onPressed: () => Navigator.pop(ctx, true),
                          child: const Text('保存')),
                    ]))));
    if (mounted && apply == true) {
      await _act((s) => widget.command.configure(s, strategy, manual));
    }
  }

  String _status(
      BatchPracticeItem item, BatchPracticeSession session, String? payload) {
    if (item.invalid) return '已失效';
    if (session.phase == BatchPracticePhase.answering) {
      return payload == null ? '未答' : '已答';
    }
    if (payload == null) return '跳过';
    if (item.finalCorrect != null) {
      final label = item.finalCorrect! ? '正确' : '错误';
      return session.needsReview(item) ? '$label · 待评级' : label;
    }
    if (item.original == PracticeVerdict.partial) return '部分正确';
    if (session.requiresBudgetSelfReview(item)) {
      return '超出预算 · 待自评';
    }
    return switch (item.aiState) {
      BatchAiState.sending => '结果待核对',
      BatchAiState.failed => '判题失败',
      BatchAiState.pending => '待 AI 判题',
      _ => '待自评',
    };
  }

  Future<void> _card(BatchPracticeSession session) async {
    final unfinished = session.phase == BatchPracticePhase.review
        ? session.firstUnfinishedReview
        : -1;
    final index = await _covered(() => showModalBottomSheet<int>(
        context: context,
        showDragHandle: true,
        isScrollControlled: true,
        builder: (ctx) => SafeArea(
            child: ConstrainedBox(
                constraints: BoxConstraints(
                    maxHeight: MediaQuery.sizeOf(ctx).height * .65),
                child: ListView(
                    shrinkWrap: true,
                    padding: const EdgeInsets.all(16),
                    children: [
                      Text('答题卡', style: Theme.of(ctx).textTheme.titleLarge),
                      if (unfinished >= 0)
                        TextButton(
                          onPressed: () => Navigator.pop(ctx, unfinished),
                          child: Text('前往首道待处理题（第 ${unfinished + 1} 题）'),
                        ),
                      const SizedBox(height: 12),
                      Wrap(spacing: 8, runSpacing: 8, children: [
                        for (final (index, item) in session.items.indexed)
                          ChoiceChip(
                              selected: index == session.currentIndex,
                              label: Text(
                                  '${index + 1} · ${_status(item, session, _dirty && index == session.currentIndex ? _draft : item.payload)}'),
                              onSelected: (_) => Navigator.pop(ctx, index)),
                      ]),
                    ])))));
    if (mounted && index != null && index != session.currentIndex) {
      await _act((s) => widget.command.move(s, index));
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = _session;
    final active = s != null &&
        s.phase != BatchPracticePhase.completed &&
        s.items.isNotEmpty;
    return PopScope(
        canPop: false,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop) _exit();
        },
        child: Scaffold(
            appBar: AppBar(
                leading: BackButton(onPressed: _exit),
                title: const Text('集中答题'),
                actions: [
                  if (active && s.phase == BatchPracticePhase.answering)
                    IconButton(
                        tooltip: '练习设置',
                        icon: const Icon(Icons.tune),
                        onPressed: _busy ? null : () => _settings(s)),
                  if (active)
                    IconButton(
                        tooltip: '答题卡',
                        icon: const Icon(Icons.grid_view),
                        onPressed: _busy ? null : () => _card(s)),
                ]),
            body: SafeArea(
                child: Center(
                    child: ConstrainedBox(
                        constraints: const BoxConstraints(
                            maxWidth: DesignTokens.contentMaxWidth),
                        child: ListView(
                            key: ValueKey((s?.id, s?.currentIndex, s?.phase)),
                            padding: const EdgeInsets.all(16),
                            children: [
                              if (_error != null)
                                ListTile(
                                    title: Text(_error!),
                                    trailing: TextButton(
                                        onPressed: _busy
                                            ? null
                                            : (_dirty ? _save : _open),
                                        child: Text(_dirty ? '重试保存' : '重新载入'))),
                              if (s == null && _busy)
                                const Center(
                                    child: CircularProgressIndicator()),
                              if (s != null &&
                                  s.phase == BatchPracticePhase.completed) ...[
                                Text('本次练习已结算',
                                    style: Theme.of(context)
                                        .textTheme
                                        .headlineSmall),
                                Text(
                                    '${s.items.where((i) => !i.invalid && i.payload != null).length} 道已作答题目'),
                                Wrap(spacing: 8, children: [
                                  FilledButton(
                                      onPressed: _busy
                                          ? null
                                          : () => _act(widget.command.restart),
                                      child: const Text('开始下一轮')),
                                  TextButton(
                                      onPressed: _exit,
                                      child: const Text('返回题库')),
                                ]),
                              ] else if (s != null && s.items.isEmpty) ...[
                                const Text('当前没有可练习的题目'),
                                TextButton(
                                    onPressed: _exit,
                                    child: const Text('返回题库')),
                              ] else if (active)
                                ..._question(s),
                            ]))))));
  }

  Widget _field(RichContent? typed, String legacy, bool isTyped) {
    if (isTyped) {
      return typed == null
          ? const Text('无')
          : RichContentRenderer(content: typed);
    }
    return buildLatexWidget(context, legacy.isEmpty ? '无' : legacy);
  }

  List<Widget> _question(BatchPracticeSession session) {
    final index = session.currentIndex;
    final item = session.items[index];
    final view = item.view;
    final rawExplanation = view?.legacyRawExplanation;
    final explanation = rawExplanation != null && rawExplanation.isNotEmpty
        ? rawExplanation
        : view?.legacyExplanation ?? '';
    final answering = session.phase == BatchPracticePhase.answering;
    final payload = _dirty ? _draft : item.payload;
    final data = payload == null
        ? const <String, dynamic>{}
        : jsonDecode(payload) as Map<String, dynamic>;
    final text = data['text'] as String? ?? '';
    final choices = List<String>.from(
        (data['kind'] == 'choice' ? data['option_ids'] : data['labels']) ??
            const []);
    final canEdit = answering && !_busy && !_closing && !item.invalid;
    return [
      Text(
          '第 ${index + 1} / ${session.items.length} 题 · ${_status(item, session, payload)}',
          style: Theme.of(context).textTheme.titleMedium),
      const SizedBox(height: 12),
      if (item.invalid || view == null) ...[
        const Text('题目已变更或删除，本题跳过结算。'),
        if (payload != null)
          SelectableText('已保存的作答：${text.isEmpty ? choices.join('、') : text}'),
      ] else ...[
        _field(view.typedStem, view.legacyStem, view.isTyped),
        const SizedBox(height: 12),
        if (item.modality == AnswerAttemptModality.choice)
          for (final option in view.displayOptions)
            _option(view, option, choices, canEdit)
        else if (answering)
          TextFormField(
              key: ValueKey((item.id, _editorGeneration)),
              initialValue: text,
              readOnly: !canEdit,
              minLines: 2,
              maxLines: 6,
              decoration: const InputDecoration(
                  labelText: '我的作答', border: OutlineInputBorder()),
              onChanged: (value) => _edit(value.trim().isEmpty
                  ? null
                  : AnswerAttemptPayload.text(text: value)))
        else
          Text('我的作答：${text.isEmpty ? '未作答' : text}'),
        if (!answering) ...[
          const Divider(),
          const Text('标准答案'),
          _field(view.typedAnswer, view.legacyAnswer, view.isTyped),
          if (view.typedExplanation != null || explanation.isNotEmpty) ...[
            const Text('解析'),
            _field(view.typedExplanation, explanation, view.isTyped),
          ],
          if (payload != null) ..._decision(session, item),
        ],
      ],
      const SizedBox(height: 16),
      Wrap(spacing: 8, children: [
        OutlinedButton(
            onPressed: _busy || index == 0
                ? null
                : () => _act((s) => widget.command.move(s, index - 1)),
            child: const Text('上一题')),
        OutlinedButton(
            onPressed: _busy || index + 1 >= session.items.length
                ? null
                : () => _act((s) => widget.command.move(s, index + 1)),
            child: const Text('下一题')),
      ]),
      const Divider(),
      if (answering)
        FilledButton(
            onPressed: _busy ? null : _freeze, child: const Text('统一提交'))
      else ...[
        if (session.items.any((i) => i.pendingAi))
          OutlinedButton(
              onPressed: _busy ? null : () => _ai(false),
              child: const Text('批量 AI 判题')),
        if (session.items.any((i) => i.retryableAi))
          OutlinedButton(
              onPressed: _busy ? null : () => _ai(true),
              child: const Text('重试未完成的 AI 判题')),
        if (_judging) const LinearProgressIndicator(),
        FilledButton(
            onPressed: _busy || !session.readyToConfirm
                ? null
                : () => _act(widget.command.confirm),
            child: const Text('确认全部结果并结算')),
      ],
    ];
  }

  Widget _option(PracticeQuestionContent view, PracticeOptionView option,
      List<String> choices, bool editable) {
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
          Expanded(child: _field(option.typedContent, raw, view.isTyped)),
        ]),
        onChanged: !editable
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
                _edit(ordered.isEmpty
                    ? null
                    : view.isTyped
                        ? AnswerAttemptPayload.choice(optionIds: ordered)
                        : AnswerAttemptPayload.legacyChoice(labels: ordered));
              });
  }

  List<Widget> _decision(BatchPracticeSession session, BatchPracticeItem item) {
    final label = switch (item.original) {
      PracticeVerdict.none => '请对照标准答案自评',
      PracticeVerdict.partial => '原判：部分正确',
      PracticeVerdict.correct => '原判：正确',
      PracticeVerdict.incorrect => '原判：错误',
      PracticeVerdict.failed =>
        item.finalCorrect == null ? 'AI 判题未完成，请自评或重试' : '原判：AI 未取得结果',
    };
    return [
      Text(session.requiresBudgetSelfReview(item)
          ? '本题超出单次 AI 判题预算，请对照标准答案自评。'
          : label),
      if (item.feedback.isNotEmpty) Text(item.feedback),
      Wrap(spacing: 8, children: [
        for (final value in [true, false])
          ChoiceChip(
              label: Text(value ? '正确' : '错误'),
              selected: item.finalCorrect == value,
              onSelected: _busy
                  ? null
                  : (_) => _act((s) => widget.command.decide(s, item.id, value,
                      manualGrade: item.manualGrade))),
      ]),
      if (session.manualRating)
        Wrap(spacing: 8, children: [
          for (final (index, label) in ['重来', '困难', '顺利', '极易'].indexed)
            ChoiceChip(
                label: Text(label),
                selected: item.manualGrade == index + 1,
                onSelected: _busy || item.finalCorrect == null
                    ? null
                    : (_) => _act((s) => widget.command.decide(
                        s, item.id, item.finalCorrect!,
                        manualGrade: index + 1))),
        ]),
    ];
  }
}
