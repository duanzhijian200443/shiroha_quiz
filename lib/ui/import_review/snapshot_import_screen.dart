import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../../application/import/snapshot_import.dart';
import '../../domain/question/question_draft_v2.dart';
import '../widgets/structured_content_renderer.dart';
import 'snapshot_review_pane.dart';

const _maxArchiveBytes = 2 * 1024 * 1024;

typedef PickedSnapshot = ({String name, Uint8List bytes});

Future<PickedSnapshot?> pickSnapshotFile() async {
  final result = await FilePicker.platform.pickFiles(
    dialogTitle: '选择 .shiroha-content 题目包',
    type: FileType.any,
    withReadStream: true,
    withData: false,
  );
  if (result == null) return null;
  final selected = result.files.single;
  if (!selected.name.toLowerCase().endsWith('.shiroha-content')) {
    throw const SnapshotImportException('unsupported_file');
  }
  if (selected.size > _maxArchiveBytes) {
    throw const SnapshotImportException('size_limit');
  }
  final stream = selected.readStream;
  if (stream == null) throw const SnapshotImportException('source_unavailable');
  final bytes = BytesBuilder(copy: false);
  await for (final chunk in stream) {
    if (chunk.length > _maxArchiveBytes - bytes.length) {
      throw const SnapshotImportException('size_limit');
    }
    bytes.add(chunk);
  }
  return (name: selected.name, bytes: bytes.takeBytes());
}

class SnapshotImportScreen extends StatefulWidget {
  const SnapshotImportScreen(
      {super.key, required this.service, this.pick = pickSnapshotFile});
  final SnapshotImport service;
  final Future<PickedSnapshot?> Function() pick;
  @override
  State<SnapshotImportScreen> createState() => _SnapshotImportScreenState();
}

class _SnapshotImportScreenState extends State<SnapshotImportScreen> {
  SnapshotPreview? _preview;
  SnapshotTarget? _target;
  Map<int, String> _conflicts = const {};
  String? _error;
  bool _busy = false;

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await action();
    } on SnapshotImportException catch (e) {
      if (mounted) setState(() => _error = snapshotFailureMessage(e));
    } catch (_) {
      if (mounted) setState(() => _error = '无法读取题目包或题库，请重试。');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _pick() => _run(() async {
        setState(() {
          _conflicts = const {};
          _preview = null;
          _target = null;
        });
        final file = await widget.pick();
        if (!mounted || file == null) return;
        final preview =
            widget.service.inspect(file.bytes, displayName: file.name);
        setState(() => _preview = preview);
      });

  Future<void> _choose() => _run(() async {
        final banks = await widget.service.banks();
        if (!mounted) return;
        if (banks.isEmpty) {
          setState(() => _error = '没有可选的已有题库。');
          return;
        }
        final name = await showDialog<String>(
            context: context,
            builder: (dialog) =>
                SimpleDialog(title: const Text('选择已有题库'), children: [
                  for (final b in banks)
                    SimpleDialogOption(
                        onPressed: () => Navigator.pop(dialog, b),
                        child: Text(b))
                ]));
        if (name == null || !mounted) return;
        setState(() {
          _target = null;
          _conflicts = const {};
        });
        final target = await widget.service.target(name);
        final conflicts = await widget.service.conflicts(_preview!, target);
        if (mounted) {
          setState(() {
            _target = target;
            _conflicts = conflicts;
          });
        }
      });

  Future<void> _adopt(SnapshotPreview preview, SnapshotTarget target) =>
      _run(() async {
        final service = widget.service;
        final task = await service.adopt(preview, target);
        if (!mounted) return;
        await Navigator.of(context).pushReplacement(MaterialPageRoute<void>(
            builder: (_) =>
                SnapshotReviewPane(service: service, taskId: task.taskId)));
      });

  @override
  Widget build(BuildContext context) {
    final preview = _preview, target = _target;
    return Scaffold(
        appBar: AppBar(title: const Text('导入结构化题目包')),
        body: SafeArea(
            child: ListView(padding: const EdgeInsets.all(16), children: [
          OutlinedButton.icon(
              onPressed: _busy ? null : _pick,
              icon: const Icon(Icons.file_open_outlined),
              label:
                  Text(preview == null ? '选择 .shiroha-content 文件' : '重新选择题目包')),
          if (_busy) const LinearProgressIndicator(),
          if (_error case final e?)
            Text(e,
                style: TextStyle(color: Theme.of(context).colorScheme.error)),
          if (preview != null) ...[
            Text('格式校验通过，共 ${preview.drafts.length} 题。'),
            Text([
              for (final kind in QuestionKind.values)
                '${snapshotKind(kind)} ${preview.drafts.where((d) => d.kind == kind).length}'
            ].join(' · ')),
            OutlinedButton(
                onPressed: _busy ? null : _choose,
                child: Text(target == null
                    ? '选择已有题库'
                    : '目标题库 · ${[
                        if (target.folderName != null) target.folderName,
                        target.bankName
                      ].join(' / ')}')),
            FilledButton(
                onPressed: _busy || target == null
                    ? null
                    : () => _adopt(preview, target),
                child: const Text('进入审校')),
            for (final (i, draft) in preview.drafts.indexed)
              ListTile(
                  title: Text('第 ${i + 1} 题 · ${snapshotKind(draft.kind)}'),
                  subtitle: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        RichContentRenderer(content: draft.stem),
                        if (_conflicts[i] case final code?)
                          Text(snapshotFailureMessage(
                              SnapshotImportException(code)))
                      ]))
          ]
        ])));
  }
}
