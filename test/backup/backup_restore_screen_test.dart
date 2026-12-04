import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shiroha_quiz/application/backup/backup_contracts.dart';
import 'package:shiroha_quiz/application/backup/backup_restore_coordinator.dart';
import 'package:shiroha_quiz/application/backup/backup_restore_gate.dart';
import 'package:shiroha_quiz/application/import/snapshot_import.dart';
import 'package:shiroha_quiz/domain/backup/backup_failure.dart';
import 'package:shiroha_quiz/domain/backup/backup_manifest.dart';
import 'package:shiroha_quiz/domain/backup/backup_values.dart';
import 'package:shiroha_quiz/ui/dependencies/snapshot_import_scope.dart';
import 'package:shiroha_quiz/ui/import_review/snapshot_import_screen.dart';
import 'package:shiroha_quiz/ui/pages/backup/backup_restore_screen.dart';

final class _SnapshotImport extends Fake implements SnapshotImport {}

final class _ScreenOperations implements BackupRestoreOperations {
  PreparedRestoreState? prepared;
  int prepareCalls = 0;
  int cancelCalls = 0;
  int commitCalls = 0;
  int inspectCalls = 0;
  int exportCalls = 0;
  BackupException? commitFailure;

  @override
  PreparedRestoreState? get preparedRestore => prepared;

  @override
  Future<BackupExportSummary> exportTo(String destinationPath) async {
    exportCalls++;
    return const BackupExportSummary(
      fileName: 'backup.shiroha',
      schemaVersion: BackupValues.currentSchemaVersion,
      fileCount: 0,
      databaseSizeBytes: 0,
      managedBytes: 0,
    );
  }

  @override
  Future<BackupRestorePreview> inspectPackage(String packagePath) async {
    inspectCalls++;
    return _preview;
  }

  @override
  Future<BackupRestorePreview> prepareRestore(String packagePath) async {
    prepareCalls++;
    prepared = _preparedState;
    return prepared!.preview;
  }

  @override
  Future<void> cancelPreparedRestore() async {
    cancelCalls++;
    prepared = null;
  }

  @override
  Future<BackupRestoreSuccess> commitPreparedRestore({
    Future<void> Function()? beforeCommitted,
  }) async {
    commitCalls++;
    if (commitFailure case final error?) throw error;
    await beforeCommitted?.call();
    prepared = null;
    return const BackupRestoreSuccess(
      schemaVersion: BackupValues.currentSchemaVersion,
      fileCount: 0,
    );
  }

  @override
  Future<BackupStartupRecovery> recoverStartupIfNeeded() async {
    return const BackupStartupRecovery(
      blocked: false,
      diagnosticId: 'OBS-2222-2222',
    );
  }
}

final class _PrivateCopy {
  final rows = <String, DirectoryBackupState>{};
  int serial = 0;
}

final class _DirectorySelection implements BackupDirectoryExport {
  _DirectorySelection(this.copy);
  final _PrivateCopy copy;
  final selection = Completer<bool>();
  Completer<void>? generation;
  Completer<void>? publication;
  bool failDelivery = false;
  int picks = 0;
  bool closed = false;
  String? selected;

  @override
  Future<List<DirectoryBackupState>> status() async =>
      copy.rows.values.toList();

  @override
  Future<DirectoryBackupState> prepare(String? retainedId,
      Future<BackupExportSummary> Function(String path) writeVerifiedPackage,
      {String? replaceId}) async {
    if (retainedId != null) {
      selected = retainedId;
      return copy.rows[retainedId]!;
    }
    await writeVerifiedPackage('synthetic-private-package');
    await generation?.future;
    final id = 'copy${++copy.serial}';
    if (replaceId != null) copy.rows.remove(replaceId);
    selected = id;
    return copy.rows[id] =
        DirectoryBackupState(id, DirectoryBackupStage.generated);
  }

  @override
  Future<bool> select() {
    picks++;
    return selection.future;
  }

  @override
  Future<DirectoryBackupState> deliver() async {
    final id = selected!;
    copy.rows[id] = DirectoryBackupState(id, DirectoryBackupStage.unconfirmed);
    await publication?.future;
    if (closed || failDelivery) {
      throw const BackupException(BackupFailure.exportUnconfirmed);
    }
    return copy.rows[id] = DirectoryBackupState(
        id, DirectoryBackupStage.confirmed,
        fileName: 'actual (1).shiroha');
  }

  @override
  Future<void> close() async => closed = true;
}

final _preview = BackupRestorePreview(
  packageVersion: 1,
  schemaVersion: BackupValues.currentSchemaVersion,
  createdAtUtc: DateTime.utc(2026, 8, 17),
  fileCount: 2,
  totalSizeBytes: 2048,
);

final _preparedState = PreparedRestoreState(
  packageVersion: 1,
  schemaVersion: BackupValues.currentSchemaVersion,
  createdAtUtc: DateTime.utc(2026, 8, 17),
  fileCount: 2,
  totalSizeBytes: 2048,
);

Widget _screen(
  BackupRestoreCoordinator coordinator, {
  Key? key,
  ThemeData? theme,
}) {
  return MaterialApp(
    theme: theme,
    home: BackupRestoreScreen(
      key: key,
      backupRestore: coordinator,
      onRestoreCompleted: () {},
    ),
  );
}

void main() {
  testWidgets('fresh snapshots and exact private copies have separate actions',
      (tester) async {
    final disk = _PrivateCopy();
    var target = _DirectorySelection(disk)..generation = Completer<void>();
    final ops = _ScreenOperations();
    final coordinator = BackupRestoreCoordinator(
        operations: ops, createDirectoryExport: () => target);
    await tester.pumpWidget(_screen(coordinator));
    final fresh = find.byKey(const ValueKey('backup-export-button'));
    expect(find.text('在本机生成新的完整备份'), findsOneWidget);
    await tester.tap(fresh);
    await tester.tap(fresh);
    expect(coordinator.isBusy, isTrue);
    target.generation!.complete();
    await tester.pumpAndSettle();
    expect(ops.exportCalls, 1);
    expect(target.picks, 0);
    expect(find.textContaining('完整副本已保存在本机'), findsOneWidget);
    expect(find.text('选择目录导出此备份'), findsOneWidget);
    expect(find.textContaining('外部导出已确认'), findsNothing);

    target = _DirectorySelection(disk);
    final old = find.byKey(const ValueKey('deliver-copy1'));
    await tester.tap(old);
    await tester.pump();
    expect(target.picks, 1);
    target.selection.complete(false);
    await tester.pumpAndSettle();
    expect(disk.rows['copy1']!.stage, DirectoryBackupStage.generated);
    target = _DirectorySelection(disk);
    await tester.tap(fresh);
    await tester.pumpAndSettle();
    expect(ops.exportCalls, 2);
    expect(disk.rows.keys, ['copy1', 'copy2']);
    target = _DirectorySelection(disk)..failDelivery = true;
    await tester.ensureVisible(old);
    await tester.tap(old);
    target.selection.complete(true);
    await tester.pumpAndSettle();
    expect(find.text('另选目录重试导出'), findsOneWidget);
    expect(find.textContaining('完整副本已保留，请先检查上次所选目录'), findsOneWidget);
    expect(find.textContaining('外部导出已确认'), findsNothing);
    await tester
        .pumpWidget(_screen(coordinator, key: const ValueKey('reopened')));
    await tester.pumpAndSettle();
    target = _DirectorySelection(disk);
    await tester.ensureVisible(old);
    await tester.tap(old);
    target.selection.complete(true);
    await tester.pumpAndSettle();
    expect(ops.exportCalls, 2);
    expect(find.text('外部导出已确认：actual (1).shiroha'), findsOneWidget);
    expect(disk.rows['copy2']!.stage, DirectoryBackupStage.generated);

    await tester.drag(find.byType(ListView).first, const Offset(0, 1000));
    await tester.pumpAndSettle();
    expect(fresh.hitTestable(), findsOneWidget);
    await tester.tap(fresh);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('选择要替换的本机备份'), findsOneWidget);
    await tester.tap(find.descendant(
        of: find.byType(SimpleDialog), matching: find.textContaining('copy2')));
    await tester.pumpAndSettle();
    expect(disk.rows.keys, ['copy1', 'copy3']);
    expect(ops.exportCalls, 3);
  });

  testWidgets(
      'disposing a picker ignores a late selection for its original copy',
      (tester) async {
    final disk = _PrivateCopy()
      ..rows['old'] =
          const DirectoryBackupState('old', DirectoryBackupStage.generated);
    final target = _DirectorySelection(disk);
    final ops = _ScreenOperations();
    await tester.pumpWidget(_screen(BackupRestoreCoordinator(
        operations: ops, createDirectoryExport: () => target)));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('deliver-old')));
    await tester.pumpWidget(const SizedBox.shrink());
    expect(target.closed, isTrue);
    target.selection.complete(true);
    await tester.pumpAndSettle();
    expect(ops.exportCalls, 0);
    expect(disk.rows['old']!.stage, DirectoryBackupStage.generated);
    expect(tester.takeException(), isNull);
  });

  testWidgets('popping a delivering route withdraws the original request',
      (tester) async {
    final navigator = GlobalKey<NavigatorState>();
    final disk = _PrivateCopy()
      ..rows['old'] =
          const DirectoryBackupState('old', DirectoryBackupStage.generated);
    final target = _DirectorySelection(disk)..publication = Completer<void>();
    final coordinator = BackupRestoreCoordinator(
        operations: _ScreenOperations(), createDirectoryExport: () => target);
    await tester.pumpWidget(MaterialApp(
        navigatorKey: navigator, home: const Scaffold(body: Text('home'))));
    unawaited(navigator.currentState!.push<void>(MaterialPageRoute(
        builder: (_) => BackupRestoreScreen(
            backupRestore: coordinator, onRestoreCompleted: () {}))));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('deliver-old')));
    target.selection.complete(true);
    await tester.pump();
    expect(coordinator.isBusy, isTrue);
    navigator.currentState!.pop();
    expect(target.closed, isTrue);
    await tester.pumpAndSettle();
    target.publication!.complete();
    await tester.pumpAndSettle();
    expect(find.text('home'), findsOneWidget);
    expect(disk.rows['old']!.stage, DirectoryBackupStage.unconfirmed);
    expect(coordinator.isBusy, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a terminal restore replaces the normal navigation root',
      (tester) async {
    addTearDown(BackupRestoreMutationGate.resetForTesting);
    final operations = _ScreenOperations()
      ..prepared = _preparedState
      ..commitFailure =
          const BackupException(BackupFailure.rollbackFailed, 'OBS-2222-2222');
    final coordinator = BackupRestoreCoordinator(
      operations: operations,
      onRollbackFailed: BackupMaintenanceScreen.show,
    );
    await tester.pumpWidget(_screen(coordinator));
    await tester.ensureVisible(find.text('开始恢复完整备份'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('开始恢复完整备份'));
    await tester.pumpAndSettle();
    expect(find.byType(BackupMaintenanceScreen), findsOneWidget);
    expect(find.text('诊断编号：OBS-2222-2222'), findsOneWidget);
    expect(find.byType(BackupRestoreScreen), findsNothing);
    final navigator = tester.state<NavigatorState>(find.byType(Navigator));
    expect(navigator.canPop(), isFalse);
  });

  testWidgets('prepared projection survives screen recreation',
      (WidgetTester tester) async {
    final operations = _ScreenOperations()..prepared = _preparedState;
    final coordinator = BackupRestoreCoordinator(operations: operations);

    await tester.pumpWidget(_screen(coordinator));
    expect(find.text('备份与数据管理'), findsOneWidget);
    expect(find.text('Shiroha 完整备份'), findsOneWidget);
    expect(find.textContaining('已保存的练习进度'), findsOneWidget);
    expect(find.text('导出完整备份 (.shiroha)'), findsOneWidget);
    expect(find.text('开始恢复完整备份'), findsOneWidget);
    expect(find.text('验证并准备恢复'), findsNothing);
    expect(find.text('数据版本：'), findsOneWidget);
    expect(operations.prepareCalls, 0);
    final picker = tester.widget<TextButton>(
      find.byKey(const ValueKey<String>('backup-restore-picker')),
    );
    expect(picker.onPressed, isNull);
    expect(operations.inspectCalls, 0);

    await tester.pumpWidget(_screen(coordinator, key: const ValueKey('new')));
    expect(find.text('开始恢复完整备份'), findsOneWidget);
    expect(find.text('验证并准备恢复'), findsNothing);
    expect(operations.prepareCalls, 0);
    final recreatedPicker = tester.widget<TextButton>(
      find.byKey(const ValueKey<String>('backup-restore-picker')),
    );
    expect(recreatedPicker.onPressed, isNull);
    expect(operations.inspectCalls, 0);

    await tester.ensureVisible(find.text('开始恢复完整备份'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('开始恢复完整备份'));
    await tester.pumpAndSettle();
    expect(operations.commitCalls, 1);
  });

  testWidgets('cancel clears the Application prepared projection',
      (WidgetTester tester) async {
    final operations = _ScreenOperations()..prepared = _preparedState;
    final coordinator = BackupRestoreCoordinator(operations: operations);

    await tester.pumpWidget(_screen(coordinator));
    await tester.ensureVisible(find.text('取消'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();

    expect(operations.cancelCalls, 1);
    expect(operations.preparedRestore, isNull);
    expect(find.text('开始恢复完整备份'), findsNothing);
    expect(find.text('验证并准备恢复'), findsNothing);

    final picker = tester.widget<TextButton>(
      find.byKey(const ValueKey<String>('backup-restore-picker')),
    );
    expect(picker.onPressed, isNotNull);

    await tester.pumpWidget(_screen(coordinator, key: const ValueKey('idle')));
    expect(find.text('开始恢复完整备份'), findsNothing);
    expect(find.text('验证并准备恢复'), findsNothing);
  });

  testWidgets('keeps one backup structure across light and dark themes', (
    WidgetTester tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 640);
    addTearDown(tester.view.reset);
    final snapshot = _SnapshotImport();
    for (final brightness in <Brightness>[
      Brightness.light,
      Brightness.dark,
    ]) {
      final operations = _ScreenOperations();
      final coordinator = BackupRestoreCoordinator(operations: operations);
      final theme = ThemeData(
        brightness: brightness,
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFF08B9E8),
          brightness: brightness,
        ),
      );

      await tester.pumpWidget(
        SnapshotImportScope(
          service: snapshot,
          child: _screen(coordinator, key: ValueKey(brightness), theme: theme),
        ),
      );

      expect(find.text('完整备份与恢复'), findsOneWidget);
      expect(find.textContaining('资料库中的 PDF、图片等原文件'), findsOneWidget);
      expect(find.textContaining('API 密钥、外部访问授权'), findsOneWidget);
      expect(find.textContaining('不支持单独恢复一个或多个题库'), findsOneWidget);
      expect(find.text('恢复完整备份'), findsOneWidget);
      expect(find.text('导出完整备份 (.shiroha)'), findsOneWidget);
      expect(find.text('导入结构化题目包'), findsOneWidget);
      expect(find.text('题目内容导入'), findsOneWidget);
      expect(find.textContaining('.shiroha-content 题目包，校对确认后'), findsOneWidget);
      expect(
        find.byKey(
          const ValueKey<String>('structured-question-snapshot-import'),
        ),
        findsOneWidget,
      );
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey<String>('clear-all-data-unavailable')),
        300,
        scrollable: find.byType(Scrollable).first,
      );
      expect(
        find.byKey(const ValueKey<String>('clear-all-data-unavailable')),
        findsOneWidget,
      );
      final entry =
          find.byKey(const ValueKey('structured-question-snapshot-import'));
      await tester.ensureVisible(entry);
      await tester.tap(entry);
      await tester.pumpAndSettle();
      expect(
          tester
              .widget<SnapshotImportScreen>(find.byType(SnapshotImportScreen))
              .service,
          same(snapshot));
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    }
  });
}
