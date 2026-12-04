import 'dart:async';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../../../application/backup/backup_contracts.dart';
import '../../../application/backup/backup_restore_coordinator.dart';
import '../../../domain/backup/backup_failure.dart';
import '../../../domain/backup/backup_manifest.dart';
import '../../theme/design_tokens.dart';
import '../../dependencies/snapshot_import_scope.dart';
import '../../import_review/snapshot_import_screen.dart';

enum _BackupUiState {
  idle,
  exporting,
  validatingRestore,
  readyToConfirm,
  restoring,
  success,
  failed,
}

class BackupRestoreScreen extends StatefulWidget {
  const BackupRestoreScreen({
    super.key,
    required this.backupRestore,
    required this.onRestoreCompleted,
  });

  final BackupRestoreCoordinator backupRestore;
  final VoidCallback onRestoreCompleted;

  @override
  State<BackupRestoreScreen> createState() => _BackupRestoreScreenState();
}

class _BackupRestoreScreenState extends State<BackupRestoreScreen> {
  static const _restoreWarning = '恢复完整备份会替换当前设备的题库、学习记录、资料和对话等应用数据。'
      '不会自动合并，也不支持单独恢复一个或多个题库。';

  _BackupUiState _state = _BackupUiState.idle;
  String? _message;
  BackupRestorePreview? _preview;
  String? _packagePath;
  bool _fileOperationInFlight = false;
  BackupDirectoryExportRequest? _directoryExport;
  List<DirectoryBackupState> _retained = const [];
  int _statusRead = 0;

  bool get _prepared => widget.backupRestore.preparedRestore != null;

  @override
  void initState() {
    super.initState();
    unawaited(_refreshRetained());
    final prepared = widget.backupRestore.preparedRestore;
    if (prepared != null) {
      _preview = prepared.preview;
      _state = _BackupUiState.readyToConfirm;
    }
  }

  @override
  void didUpdateWidget(BackupRestoreScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.backupRestore != widget.backupRestore) {
      unawaited(_directoryExport?.close());
      _retained = const [];
      unawaited(_refreshRetained());
      _preview = widget.backupRestore.preparedRestore?.preview;
      _packagePath = null;
      _message = null;
      _state = _preview == null
          ? _BackupUiState.idle
          : _BackupUiState.readyToConfirm;
    }
  }

  @override
  void dispose() {
    unawaited(_directoryExport?.close());
    super.dispose();
  }

  Future<void> _refreshRetained({String? uncertainId}) async {
    final read = ++_statusRead;
    final coordinator = widget.backupRestore;
    try {
      final retained = await coordinator.retainedDirectoryBackups();
      if (mounted &&
          read == _statusRead &&
          coordinator == widget.backupRestore) {
        setState(() => _retained = [
              for (final item in retained)
                if (item.id == uncertainId)
                  DirectoryBackupState(
                      item.id, DirectoryBackupStage.unconfirmed,
                      createdAtMillis: item.createdAtMillis)
                else
                  item,
            ]);
      }
    } on BackupException catch (e) {
      if (mounted &&
          read == _statusRead &&
          coordinator == widget.backupRestore) {
        _fail(e);
      }
    }
  }

  String _generationLabel(DirectoryBackupState item) {
    final local =
        DateTime.fromMillisecondsSinceEpoch(item.createdAtMillis).toLocal();
    return '${local.toString().substring(0, 19)} · ${item.id.split('-').first}';
  }

  Future<String?> _chooseReplacement() => showDialog<String>(
        context: context,
        builder: (context) => SimpleDialog(
          title: const Text('选择要替换的本机备份'),
          children: [
            const Padding(
                padding: EdgeInsets.symmetric(horizontal: 24),
                child: Text('本机可保留两份。新备份生成并通过校验后，才会替换所选副本。')),
            for (final item in _retained)
              SimpleDialogOption(
                onPressed: () => Navigator.pop(context, item.id),
                child: Text(_generationLabel(item)),
              ),
            SimpleDialogOption(
                onPressed: () => Navigator.pop(context),
                child: const Text('取消')),
          ],
        ),
      );

  Future<void> _export({DirectoryBackupState? retained}) async {
    if (_fileOperationInFlight) return;
    ++_statusRead;
    setState(() {
      _fileOperationInFlight = true;
      _message = null;
    });
    final coordinator = widget.backupRestore;
    final directory = coordinator.beginDirectoryExport();
    _directoryExport = directory;
    String? uncertainId;
    bool current() =>
        mounted &&
        coordinator == widget.backupRestore &&
        ModalRoute.of(context)?.isCurrent != false;
    try {
      if (directory != null) {
        String? replaceId;
        if (retained == null && _retained.length >= 2) {
          replaceId = await _chooseReplacement();
          if (replaceId == null || !current()) return;
        }
        await directory.prepare(retained?.id, replaceId: replaceId);
        if (retained == null || !current()) return;
        if (!await directory.select() || !current()) return;
        await directory.deliver();
        if (current()) setState(() => _state = _BackupUiState.success);
      } else {
        final destination = await FilePicker.platform.saveFile(
          dialogTitle: '导出 Shiroha 完整备份',
          fileName: 'shiroha_backup.shiroha',
          type: FileType.custom,
          allowedExtensions: const <String>['shiroha'],
        );
        if (destination == null || !current()) return;
        setState(() => _state = _BackupUiState.exporting);
        final summary = await coordinator.exportTo(destination);
        if (!current()) return;
        setState(() {
          _state = _BackupUiState.success;
          _message = '完整备份已导出：${summary.fileName}（${summary.fileCount} 个文件）';
        });
      }
    } catch (error) {
      if (error is BackupException &&
          error.failure == BackupFailure.exportUnconfirmed) {
        uncertainId = retained?.id;
      }
      if (current()) _fail(error);
    } finally {
      await directory?.close();
      _directoryExport = null;
      if (mounted && coordinator == widget.backupRestore) {
        if (directory != null) await _refreshRetained(uncertainId: uncertainId);
      }
      if (mounted) setState(() => _fileOperationInFlight = false);
    }
  }

  Future<void> _pickRestore() async {
    if (_prepared || _fileOperationInFlight) return;
    setState(() => _fileOperationInFlight = true);
    try {
      final picked = await FilePicker.platform.pickFiles(
        dialogTitle: '选择 .shiroha 完整备份',
        type: FileType.custom,
        allowedExtensions: const <String>['shiroha'],
      );
      final path = picked?.files.single.path;
      if (path == null || !mounted || _prepared) return;
      setState(() {
        _state = _BackupUiState.validatingRestore;
        _message = null;
      });
      final preview = await widget.backupRestore.inspectPackage(path);
      if (!mounted) return;
      setState(() {
        _packagePath = path;
        _preview = preview;
        _state = _BackupUiState.readyToConfirm;
      });
    } catch (error) {
      if (!mounted) return;
      _fail(error);
    } finally {
      if (mounted) setState(() => _fileOperationInFlight = false);
    }
  }

  Future<void> _confirmRestore() async {
    final preview = _preview;
    final packagePath = _packagePath;
    if (_prepared || preview == null || packagePath == null) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        scrollable: true,
        title: const Text('准备恢复完整备份？'),
        content: Text(
          '$_restoreWarning\n\n'
          '包版本：${preview.packageVersion}\n'
          '数据版本：${preview.schemaVersion}\n'
          '创建时间：${preview.createdAtUtc.toLocal()}\n'
          '文件数：${preview.fileCount}\n'
          '大小：${_formatBytes(preview.totalSizeBytes)}',
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('准备恢复'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted || _prepared) return;

    setState(() {
      _state = _BackupUiState.validatingRestore;
      _message = null;
    });
    try {
      await widget.backupRestore.prepareRestore(packagePath);
      if (!mounted) return;
      setState(() {
        _preview = widget.backupRestore.preparedRestore?.preview;
        _packagePath = null;
        _state = _BackupUiState.readyToConfirm;
      });
    } catch (error) {
      if (!mounted) return;
      _fail(error);
    }
  }

  Future<void> _commitRestore() async {
    if (widget.backupRestore.preparedRestore == null) return;
    setState(() {
      _state = _BackupUiState.restoring;
      _message = null;
    });
    try {
      final result = await widget.backupRestore.commitPreparedRestore();
      if (!mounted) return;
      setState(() {
        _state = _BackupUiState.success;
        _message = '完整备份恢复成功（${result.fileCount} 个文件）';
      });
      widget.onRestoreCompleted();
    } catch (error) {
      if (!mounted) return;
      _fail(error);
    }
  }

  Future<void> _cancelStaged() async {
    try {
      await widget.backupRestore.cancelPreparedRestore();
      if (!mounted) return;
      setState(() {
        _state = _BackupUiState.idle;
        _preview = null;
        _packagePath = null;
        _message = '已取消恢复，当前数据未改变';
      });
    } catch (error) {
      if (!mounted) return;
      _fail(error);
    }
  }

  void _fail(Object error) {
    final failure = error is BackupException ? error.failure : null;
    final message = switch (failure) {
      BackupFailure.invalidPackage => '备份文件无效',
      BackupFailure.unsupportedPackageVersion => '备份版本过新',
      BackupFailure.unsupportedSchemaVersion => '数据库版本过新',
      BackupFailure.integrityMismatch => '备份文件已损坏',
      BackupFailure.resourceLimitExceeded => '存储空间不足',
      BackupFailure.unsupportedExportDirectory =>
        '请重新选择本机 Documents 目录或其子目录，或 Download 下的子目录。Android 10 仅支持 Download 子目录。',
      BackupFailure.unsupportedExportPlatform => '导出备份需要 Android 10 或更高版本',
      BackupFailure.exportRetentionFull => '本机备份列表已更新，请重新选择要替换的副本。',
      BackupFailure.exportUnconfirmed => '本次外部导出结果未确认。请先检查所选目录，可手动另存一份。',
      BackupFailure.rollbackFailed => '恢复失败，需要维护处理',
      BackupFailure.restoreBlocked => '恢复维护中，暂时无法操作',
      BackupFailure.restoreBusy => '已有备份/恢复任务正在进行',
      BackupFailure.journalInvalid => '恢复记录无效，需要维护处理',
      _ => '操作失败，请稍后重试',
    };
    setState(() {
      _state = _BackupUiState.failed;
      _message = message;
    });
  }

  static String _formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB';
    }
    return '${(bytes / 1024 / 1024 / 1024).toStringAsFixed(1)} GB';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final snapshot = SnapshotImportScope.maybeOf(context);
    final busy = _fileOperationInFlight ||
        _state != _BackupUiState.idle &&
            _state != _BackupUiState.readyToConfirm &&
            _state != _BackupUiState.failed &&
            _state != _BackupUiState.success;
    final screen = Scaffold(
      backgroundColor: theme.scaffoldBackgroundColor,
      appBar: AppBar(title: const Text('备份与数据管理')),
      body: SafeArea(
        top: false,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(
              maxWidth: DesignTokens.contentMaxWidth,
            ),
            child: ListView(
              padding: const EdgeInsets.fromLTRB(
                DesignTokens.pageHorizontalPadding,
                DesignTokens.pageHorizontalPadding,
                DesignTokens.pageHorizontalPadding,
                DesignTokens.pageBottomPadding,
              ),
              children: <Widget>[
                const _BackupSectionTitle('完整备份与恢复'),
                const SizedBox(height: 8),
                _BackupSurface(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(16, 16, 16, 14),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(
                          children: [
                            Container(
                              width: 44,
                              height: 44,
                              decoration: BoxDecoration(
                                color: colors.primary.withValues(alpha: 0.1),
                                borderRadius: BorderRadius.circular(
                                  DesignTokens.prominentIconContainerRadius,
                                ),
                              ),
                              child: Icon(
                                Icons.cloud_upload_outlined,
                                color: colors.primary,
                              ),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Text(
                                'Shiroha 完整备份',
                                style: TextStyle(
                                  color: colors.onSurface,
                                  fontSize: 17,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                            TextButton(
                              key: const ValueKey<String>(
                                'backup-restore-picker',
                              ),
                              onPressed:
                                  busy || _prepared ? null : _pickRestore,
                              child: const Text('恢复完整备份'),
                            ),
                          ],
                        ),
                        const SizedBox(height: 14),
                        Text(
                          '包含题库、题目、答案与解析、学习记录和已保存的练习进度。'
                          '也包含资料库中的 PDF、图片等原文件、题目引用的图片和已保存的对话。',
                          style: TextStyle(
                            color: colors.onSurfaceVariant,
                            fontSize: 13,
                          ),
                        ),
                        const SizedBox(height: 8),
                        Text(
                          'API 密钥、外部访问授权、解析和检索缓存、未完成的导入任务不随备份迁移。',
                          style: TextStyle(
                            color: colors.onSurfaceVariant,
                            fontSize: 12,
                          ),
                        ),
                        const SizedBox(height: 14),
                        Text(
                          _restoreWarning,
                          style: TextStyle(
                            color: colors.onSurfaceVariant,
                            fontSize: 12,
                          ),
                        ),
                        const SizedBox(height: 14),
                        FilledButton.icon(
                          key: const ValueKey<String>('backup-export-button'),
                          onPressed: busy ? null : _export,
                          icon: const Icon(Icons.save_alt_outlined),
                          label: Text(widget.backupRestore.hasDirectoryExport
                              ? '在本机生成新的完整备份'
                              : '导出完整备份 (.shiroha)'),
                        ),
                        for (final retained in _retained) ...[
                          const SizedBox(height: 12),
                          Text(_generationLabel(retained)),
                          Text(switch (retained.stage) {
                            DirectoryBackupStage.generated =>
                              '备份已生成，完整副本已保存在本机。',
                            DirectoryBackupStage.unconfirmed =>
                              '外部导出结果未确认。本机完整副本已保留，请先检查上次所选目录。',
                            DirectoryBackupStage.confirmed =>
                              '外部导出已确认：${retained.fileName}',
                          }),
                          TextButton(
                            key: ValueKey('deliver-${retained.id}'),
                            onPressed:
                                busy ? null : () => _export(retained: retained),
                            child: Text(switch (retained.stage) {
                              DirectoryBackupStage.generated => '选择目录导出此备份',
                              DirectoryBackupStage.unconfirmed => '另选目录重试导出',
                              DirectoryBackupStage.confirmed => '再次导出这份备份',
                            }),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
                if (_preview != null &&
                    _state == _BackupUiState.readyToConfirm) ...<Widget>[
                  const SizedBox(height: DesignTokens.sectionGap),
                  const _BackupSectionTitle('恢复预检查'),
                  const SizedBox(height: 8),
                  _BackupSurface(
                    child: Padding(
                      padding: const EdgeInsets.all(16),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Text(
                            '备份信息',
                            style: TextStyle(
                              color: colors.onSurface,
                              fontSize: 15,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          const SizedBox(height: 10),
                          _BackupDetailRow(
                            label: '包版本',
                            value: '${_preview!.packageVersion}',
                          ),
                          _BackupDetailRow(
                            label: '数据版本',
                            value: '${_preview!.schemaVersion}',
                          ),
                          _BackupDetailRow(
                            label: '文件数',
                            value: '${_preview!.fileCount}',
                          ),
                          _BackupDetailRow(
                            label: '大小',
                            value: _formatBytes(_preview!.totalSizeBytes),
                          ),
                          const SizedBox(height: 16),
                          if (!_prepared)
                            FilledButton.icon(
                              onPressed: busy ? null : _confirmRestore,
                              icon: const Icon(Icons.verified_outlined),
                              label: const Text('验证并准备恢复'),
                            )
                          else
                            FilledButton.icon(
                              onPressed: busy ? null : _commitRestore,
                              icon: const Icon(Icons.swap_horiz),
                              label: const Text('开始恢复完整备份'),
                            ),
                          const SizedBox(height: 8),
                          TextButton(
                            onPressed: busy ? null : _cancelStaged,
                            child: const Text('取消'),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
                if (busy) ...<Widget>[
                  const SizedBox(height: DesignTokens.sectionGap),
                  const Center(child: CircularProgressIndicator()),
                ],
                if (_message != null) ...<Widget>[
                  const SizedBox(height: 20),
                  Text(
                    _message!,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      color: _state == _BackupUiState.failed
                          ? colors.error
                          : colors.onSurfaceVariant,
                    ),
                  ),
                ],
                const SizedBox(height: DesignTokens.sectionGap),
                const _BackupSectionTitle('题目内容导入'),
                const SizedBox(height: 8),
                _BackupSurface(
                  child: ListTile(
                    key: const ValueKey<String>(
                      'structured-question-snapshot-import',
                    ),
                    contentPadding: const EdgeInsets.all(
                      DesignTokens.cardInternalPadding,
                    ),
                    leading: Icon(
                      Icons.inventory_2_outlined,
                      color: colors.onSurfaceVariant,
                    ),
                    title: const Text('导入结构化题目包'),
                    subtitle: const Text(
                      '导入 .shiroha-content 题目包，校对确认后将题目添加到所选题库，不替换现有应用数据。\n'
                      'PDF、图片等原文件可在「资料库」中上传。要从文件导题，请用「今日 → 创建 / 导入 → 文件导入」。',
                    ),
                    trailing: const Icon(Icons.chevron_right),
                    enabled: snapshot != null && !busy && !_prepared,
                    onTap: snapshot == null || busy || _prepared
                        ? null
                        : () => Navigator.of(context).push(
                            MaterialPageRoute<void>(
                                builder: (_) =>
                                    SnapshotImportScreen(service: snapshot))),
                  ),
                ),
                const SizedBox(height: DesignTokens.sectionGap),
                const _BackupSectionTitle('存储空间与清理'),
                const SizedBox(height: 8),
                const _BackupSurface(
                  child: Padding(
                    padding: EdgeInsets.all(
                      DesignTokens.cardInternalPadding,
                    ),
                    child: Row(
                      children: <Widget>[
                        Icon(Icons.storage_outlined),
                        SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: <Widget>[
                              Text('本地存储统计'),
                              SizedBox(height: 4),
                              Text('当前版本尚无可信的统一空间统计 authority'),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: DesignTokens.sectionGap),
                const _BackupSectionTitle('危险区域'),
                const SizedBox(height: 8),
                Container(
                  key: const ValueKey<String>('clear-all-data-unavailable'),
                  padding: const EdgeInsets.all(
                    DesignTokens.cardInternalPadding,
                  ),
                  decoration: BoxDecoration(
                    color: colors.errorContainer,
                    borderRadius: BorderRadius.circular(
                      DesignTokens.cardRadius,
                    ),
                    border: Border.all(color: colors.error),
                  ),
                  child: Row(
                    children: <Widget>[
                      Icon(Icons.delete_forever_outlined, color: colors.error),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Text(
                              '清空所有本地数据',
                              style: TextStyle(
                                color: colors.onErrorContainer,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            Text(
                              '暂不可用；完整安全清理能力将在独立版本提供。',
                              style: TextStyle(color: colors.onErrorContainer),
                            ),
                          ],
                        ),
                      ),
                      Icon(Icons.lock_outline, color: colors.error),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    return PopScope<Object?>(
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) unawaited(_directoryExport?.close());
      },
      child: screen,
    );
  }
}

class _BackupSectionTitle extends StatelessWidget {
  const _BackupSectionTitle(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(left: 4),
      child: Text(
        text,
        style: TextStyle(
          color: Theme.of(context).colorScheme.onSurfaceVariant,
          fontSize: 13,
          fontWeight: FontWeight.w700,
        ),
      ),
    );
  }
}

class _BackupSurface extends StatelessWidget {
  const _BackupSurface({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      decoration: BoxDecoration(
        color: theme.colorScheme.surface,
        borderRadius: BorderRadius.circular(DesignTokens.cardRadius),
        border: Border.all(color: theme.colorScheme.outlineVariant),
        boxShadow: DesignTokens.surfaceShadow(theme.brightness),
      ),
      child: child,
    );
  }
}

class _BackupDetailRow extends StatelessWidget {
  const _BackupDetailRow({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        children: [
          Text('$label：', style: TextStyle(color: colors.onSurfaceVariant)),
          const Spacer(),
          Text(value, style: TextStyle(color: colors.onSurface)),
        ],
      ),
    );
  }
}

class BackupMaintenanceScreen extends StatelessWidget {
  const BackupMaintenanceScreen({super.key, this.diagnosticId});

  final String? diagnosticId;

  static void show(String diagnosticId) {
    runApp(BackupMaintenanceScreen(diagnosticId: diagnosticId));
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      home: Scaffold(
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                const Icon(Icons.settings_backup_restore, size: 48),
                const SizedBox(height: 16),
                const Text('恢复维护中'),
                const SizedBox(height: 8),
                const Text('上次恢复未完成且无法自动还原，请保留本页面并联系维护。'),
                if (diagnosticId != null) ...<Widget>[
                  const SizedBox(height: 12),
                  Text('诊断编号：$diagnosticId'),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}
