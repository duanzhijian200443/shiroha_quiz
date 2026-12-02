import 'package:flutter/material.dart';

import '../../application/import/snapshot_import.dart';
import '../../application/import_review/review_session.dart';
import '../../domain/question/question_draft_v2.dart';
import '../../services/bank_update_notifier.dart';
import '../widgets/structured_content_renderer.dart';

String snapshotKind(QuestionKind kind) => switch (kind) {
      QuestionKind.singleChoice => '单选',
      QuestionKind.fillBlank => '填空',
      QuestionKind.shortAnswer => '简答'
    };

String snapshotFailureMessage(SnapshotImportException failure) {
  final message = switch (failure.code) {
    'target_changed' => '目标题库已改变。请重新选择或确认当前题库。',
    'duplicate_content' => '接受的题目含重复内容。请拒绝或编辑重复项。',
    'invalid_bank_content' => '目标题库含无法读取的结构化题目，请先检查该题库或选择其他题库。',
    'legacy_overlap' => '目标库存在相同的旧格式题目。请核对并拒绝重叠项。',
    'request_missing' || 'request_expired' => '原请求已失效。请关闭此页，重新选择题目包。',
    'draft_save_failed' => '草稿保存未完成，请重新读取原任务。',
    'invalid_draft' => '草稿校验失败，请重新读取原任务并核对来源。',
    'commit_in_progress' => '原请求正在提交，请查询原结果。',
    'stale_review' => '另一窗口已更新草稿，请重新读取。',
    'outcome_unknown' || 'recovery_required' => '提交结果待核验，请查询原任务与结果。',
    'source_unavailable' ||
    'unsupported_file' =>
      '请选择可读取的 .shiroha-content 文件。',
    'size_limit' => '题数或文件大小超限，请缩小题目包后重新打包。',
    'integrity_failed' => '文件大小、校验和或摘要不符，请重新选择原包。',
    'idempotency_conflict' => '相同包标识已对应不同内容，请核对原包或为修改版重新打包。',
    'unsupported_content' || 'malformed_package' => '题目包格式或内容无效，请修正后重新打包。',
    'review_incomplete' => '每题都须明确接受或拒绝，暂缓项可稍后处理。',
    _ => '无法完成操作（${failure.code}）。请重新读取原任务。'
  };
  return failure.itemIndex == null
      ? message
      : '第 ${failure.itemIndex! + 1} 题 · $message';
}

class SnapshotReviewPane extends StatefulWidget {
  const SnapshotReviewPane(
      {super.key, required this.service, required this.taskId});
  final SnapshotImport service;
  final String taskId;
  @override
  State<SnapshotReviewPane> createState() => _SnapshotReviewPaneState();
}

class _SnapshotReviewPaneState extends State<SnapshotReviewPane> {
  SnapshotReview? _review;
  SnapshotImportException? _error;
  bool _busy = false;
  bool _targetChanged = false;
  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() => _run(() => widget.service.open(widget.taskId));
  Future<void> _run(Future<SnapshotReview> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final next = await action();
      if (!mounted) return;
      if (_review?.state == 'pending' && next.state == 'imported') {
        globalBankUpdateNotifier.value++;
      }
      setState(() => _review = next);
    } on SnapshotImportException catch (e) {
      if (mounted) {
        setState(() {
          _error = e;
          if (e.code == 'target_changed') _targetChanged = true;
        });
      }
    } catch (_) {
      if (mounted) {
        setState(
            () => _error = const SnapshotImportException('outcome_unknown'));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _replace(SnapshotReview current, int index, SnapshotItem next) =>
      _run(() => widget.service
          .save(current, List<SnapshotItem>.of(current.items)..[index] = next));

  Future<void> _edit(SnapshotReview current, int index) async {
    final item = current.items[index];
    var input = item.editableJson;
    String? problem;
    final result = await showDialog<SnapshotItem>(
        context: context,
        builder: (dialog) => StatefulBuilder(
            builder: (_, change) => AlertDialog(
                    title: const Text('编辑结构化题目'),
                    content: SizedBox(
                        width: 540,
                        child: SingleChildScrollView(
                            child: TextFormField(
                                initialValue: item.editableJson,
                                maxLines: 12,
                                decoration: InputDecoration(
                                    labelText: '题目 JSON', errorText: problem),
                                onChanged: (value) => input = value))),
                    actions: [
                      TextButton(
                          onPressed: () => Navigator.pop(dialog),
                          child: const Text('取消')),
                      FilledButton(
                          onPressed: () {
                            try {
                              final edit = item.editJson(input);
                              Navigator.pop(dialog, edit);
                            } catch (_) {
                              change(() => problem = '请检查 JSON、节点和选项引用');
                            }
                          },
                          child: const Text('保存编辑'))
                    ])));
    if (mounted && result != null) await _replace(current, index, result);
  }

  Future<bool> _confirm(String title, String message) async =>
      await showDialog<bool>(
          context: context,
          builder: (ctx) =>
              AlertDialog(title: Text(title), content: Text(message), actions: [
                TextButton(
                    onPressed: () => Navigator.pop(ctx, false),
                    child: const Text('返回')),
                FilledButton(
                    onPressed: () => Navigator.pop(ctx, true),
                    child: const Text('确认'))
              ])) ==
      true;

  Future<void> _rejectAll(SnapshotReview current) async {
    if (!await _confirm('结束原请求？', '将全部题目标记为拒绝，结束这次审校，导入 0 题。') || !mounted) {
      return;
    }
    await _run(() async {
      final saved = await widget.service.save(current, [
        for (final i in current.items)
          i.change(decision: ReviewDecision.rejected)
      ]);
      return widget.service.finish(saved);
    });
  }

  Future<void> _reconfirm(SnapshotReview current) => _run(() async {
        final observed = await widget.service.target(current.bankName);
        if (!mounted) return current;
        final path = [
          if (observed.folderName != null) observed.folderName,
          observed.bankName
        ].join(' / ');
        if (!await _confirm('重新确认目标题库？', '请核对当前题库「$path」。重新确认后需要再次审校各题。') ||
            !mounted) {
          return current;
        }
        final next = await widget.service.reconfirm(current, observed);
        _targetChanged = false;
        return next;
      });

  @override
  Widget build(BuildContext context) {
    final current = _review;
    final error = _error;
    final unresolved = const {
      'outcome_unknown',
      'commit_in_progress',
      'recovery_required',
      'stale_review'
    }.contains(error?.code);
    final canAct = !_busy && !unresolved;
    final selectedCount = current?.items
            .where((i) => i.decision == ReviewDecision.accepted)
            .length ??
        0;
    return Scaffold(
        appBar: AppBar(title: const Text('题目包审校')),
        body: SafeArea(
            child: ListView(padding: const EdgeInsets.all(16), children: [
          if (_busy) const LinearProgressIndicator(),
          if (error != null) ...[
            Text(snapshotFailureMessage(error)),
            TextButton(
                onPressed: _busy ? null : _load, child: const Text('查询原任务与结果'))
          ],
          if (current != null) ...[
            Text('目标题库 · ${current.bankName}'),
            if (current.state != 'pending')
              Text(current.state == 'imported'
                  ? '已导入 ${current.acceptedCount} 题，拒绝 ${current.itemCount - current.acceptedCount} 题'
                  : '已拒绝全部 ${current.itemCount} 题，导入 0 题')
            else ...[
              if (_targetChanged)
                OutlinedButton(
                    onPressed: canAct ? () => _reconfirm(current) : null,
                    child: const Text('重新确认当前题库')),
              for (var i = 0; i < current.items.length; i++)
                _card(current, i, canAct),
              TextButton(
                  onPressed: canAct
                      ? () => _run(() => widget.service.save(current, [
                            for (final i in current.items)
                              i.change(decision: ReviewDecision.accepted)
                          ]))
                      : null,
                  child: const Text('接受全部')),
              FilledButton(
                  onPressed: canAct &&
                          (!_targetChanged || selectedCount == 0) &&
                          current.items.every((i) =>
                              i.decision == ReviewDecision.accepted ||
                              i.decision == ReviewDecision.rejected)
                      ? () => _run(() => widget.service.finish(current))
                      : null,
                  child: Text('确认入库（$selectedCount 题）')),
              TextButton(
                  onPressed: canAct ? () => _rejectAll(current) : null,
                  child: const Text('全部拒绝并结束原请求'))
            ]
          ]
        ])));
  }

  Widget _card(SnapshotReview current, int index, bool enabled) {
    final item = current.items[index], draft = item.working;
    return Card(
        child: Padding(
            padding: const EdgeInsets.all(12),
            child:
                Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('第 ${index + 1} 题 · ${snapshotKind(draft.kind)}'),
              RichContentRenderer(content: draft.stem),
              for (final o in draft.options)
                Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text('${o.label}. '),
                  Expanded(child: RichContentRenderer(content: o.content))
                ]),
              const Text('标准答案'),
              switch (draft.answer) {
                null => const Text('未提供'),
                ChoiceAnswer(:final optionIds) => Text(draft.options
                    .where((o) => optionIds.contains(o.optionId))
                    .map((o) => o.label)
                    .join('、')),
                ContentAnswer(:final content) => content.nodes.isEmpty
                    ? const Text('明确为空')
                    : RichContentRenderer(content: content)
              },
              const Text('解析'),
              if (draft.explanation == null)
                const Text('未提供')
              else if (draft.explanation!.nodes.isEmpty)
                const Text('明确为空')
              else
                RichContentRenderer(content: draft.explanation!),
              Wrap(spacing: 8, children: [
                for (final entry in const {
                  ReviewDecision.accepted: '接受',
                  ReviewDecision.rejected: '拒绝',
                  ReviewDecision.deferred: '暂缓'
                }.entries)
                  ChoiceChip(
                      label: Text(entry.value),
                      selected: item.decision == entry.key,
                      onSelected: enabled
                          ? (_) => _replace(
                              current, index, item.change(decision: entry.key))
                          : null),
                TextButton(
                    onPressed: enabled ? () => _edit(current, index) : null,
                    child: const Text('编辑'))
              ])
            ])));
  }
}
