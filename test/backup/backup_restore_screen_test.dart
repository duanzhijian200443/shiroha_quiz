import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shiroha_quiz/application/backup/backup_contracts.dart';
import 'package:shiroha_quiz/application/backup/backup_restore_coordinator.dart';
import 'package:shiroha_quiz/application/backup/backup_restore_gate.dart';
import 'package:shiroha_quiz/domain/backup/backup_failure.dart';
import 'package:shiroha_quiz/domain/backup/backup_manifest.dart';
import 'package:shiroha_quiz/domain/backup/backup_values.dart';
import 'package:shiroha_quiz/ui/pages/backup/backup_restore_screen.dart';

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
  DirectoryBackupState? state;
}

final class _DirectorySelection implements BackupDirectoryExport {
  _DirectorySelection([_PrivateCopy? copy]) : copy = copy ?? _PrivateCopy();
  final _PrivateCopy copy;
  final selection = Completer<bool>();
  Completer<void>? publication;
  bool failDelivery = false;
  bool loseConfirmationReply = false;
  int picks = 0;
  bool closed = false;

  @override
  Future<DirectoryBackupState?> status() async => copy.state;

  @override
  Future<DirectoryBackupState> prepare(
      String? retainedId,
      Future<BackupExportSummary> Function(String path)
          writeVerifiedPackage) async {
    if (copy.state == null) {
      await writeVerifiedPackage('synthetic-private-package');
      copy.state = const DirectoryBackupState(
          'original', DirectoryBackupStage.generated);
    }
    if (retainedId != null) expect(retainedId, copy.state!.id);
    return copy.state!;
  }

  @override
  Future<bool> select() {
    picks++;
    return selection.future;
  }

  @override
  Future<DirectoryBackupState> deliver() async {
    copy.state = const DirectoryBackupState(
        'original', DirectoryBackupStage.unconfirmed);
    await publication?.future;
    if (closed || failDelivery) {
      throw const BackupException(BackupFailure.exportUnconfirmed);
    }
    copy.state = const DirectoryBackupState(
        'original', DirectoryBackupStage.confirmed,
        fileName: 'actual (1).shiroha');
    if (loseConfirmationReply) {
      throw const BackupException(BackupFailure.exportUnconfirmed);
    }
    return copy.state!;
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
  testWidgets(
      'generated, uncertain and confirmed states retain one copy through retry and recreation',
      (tester) async {
    final operations = _ScreenOperations();
    final disk = _PrivateCopy();
    var target = _DirectorySelection(disk);
    final coordinator = BackupRestoreCoordinator(
      operations: operations,
      createDirectoryExport: () => target,
    );
    await tester.pumpWidget(_screen(coordinator));
    final button = find.byKey(const ValueKey('backup-export-button'));
    await tester.tap(button);
    await tester.tap(button);
    await tester.pump();
    expect(target.picks, 1);
    expect(coordinator.isBusy, isFalse);
    target.selection.complete(false);
    await tester.pumpAndSettle();
    expect(operations.exportCalls, 1);
    expect(find.textContaining('备份已生成'), findsOneWidget);
    expect(target.closed, isTrue);

    target = _DirectorySelection(disk);
    await tester.tap(button);
    await tester.pump();
    target.selection.completeError(
        const BackupException(BackupFailure.unsupportedExportDirectory));
    await tester.pumpAndSettle();
    expect(find.textContaining('请重新选择本机 Documents'), findsOneWidget);
    expect(operations.exportCalls, 1);

    target = _DirectorySelection(disk)..failDelivery = true;
    await tester.tap(button);
    target.selection.complete(true);
    await tester.pumpAndSettle();
    expect(find.text('另选目录重试导出'), findsOneWidget);
    expect(find.textContaining('外部导出已确认'), findsNothing);
    await tester
        .pumpWidget(_screen(coordinator, key: const ValueKey('reopened')));
    await tester.pumpAndSettle();
    expect(find.text('另选目录重试导出'), findsOneWidget);
    target = _DirectorySelection(disk);
    await tester.tap(button);
    target.selection.complete(true);
    await tester.pumpAndSettle();
    expect(operations.exportCalls, 1);
    expect(find.text('外部导出已确认：actual (1).shiroha'), findsOneWidget);
    expect(find.text('再次导出这份备份'), findsOneWidget);
    target = _DirectorySelection(disk)..loseConfirmationReply = true;
    await tester.tap(find.text('再次导出这份备份'));
    target.selection.complete(true);
    await tester.pumpAndSettle();
    expect(find.textContaining('外部导出已确认'), findsNothing);
    expect(find.text('另选目录重试导出'), findsOneWidget);
    expect(operations.exportCalls, 1);
  });

  testWidgets('disposing a picker ignores its late successful selection',
      (tester) async {
    final target = _DirectorySelection();
    final operations = _ScreenOperations();
    await tester.pumpWidget(_screen(BackupRestoreCoordinator(
      operations: operations,
      createDirectoryExport: () => target,
    )));
    await tester.tap(find.byKey(const ValueKey('backup-export-button')));
    await tester.pumpWidget(const SizedBox.shrink());
    expect(target.closed, isTrue);
    target.selection.complete(true);
    await tester.pumpAndSettle();
    expect(operations.exportCalls, 1);
    expect(target.copy.state?.stage, DirectoryBackupStage.generated);
    expect(tester.takeException(), isNull);
  });

  testWidgets('popping an exporting route withdraws it before a late success',
      (tester) async {
    final navigator = GlobalKey<NavigatorState>();
    final target = _DirectorySelection()..publication = Completer<void>();
    final operations = _ScreenOperations();
    final coordinator = BackupRestoreCoordinator(
      operations: operations,
      createDirectoryExport: () => target,
    );
    await tester.pumpWidget(MaterialApp(
      navigatorKey: navigator,
      home: const Scaffold(body: Text('home')),
    ));
    unawaited(navigator.currentState!.push<void>(MaterialPageRoute(
      builder: (_) => BackupRestoreScreen(
        backupRestore: coordinator,
        onRestoreCompleted: () {},
      ),
    )));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('backup-export-button')));
    target.selection.complete(true);
    await tester.pump();
    expect(operations.exportCalls, 1);
    expect(coordinator.isBusy, isTrue);
    navigator.currentState!.pop();
    expect(target.closed, isTrue);
    await tester.pumpAndSettle();
    target.publication!.complete();
    await tester.pumpAndSettle();
    expect(find.text('home'), findsOneWidget);
    expect(find.textContaining('外部导出已确认'), findsNothing);
    expect(target.copy.state?.stage, DirectoryBackupStage.unconfirmed);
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
    await tester.tap(find.text('开始恢复'));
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
    expect(find.text('Shiroha 全量备份'), findsOneWidget);
    expect(find.text('备份全部本地学习数据与设置'), findsOneWidget);
    expect(find.text('导出全量备份 (.shiroha)'), findsOneWidget);
    expect(find.text('开始恢复'), findsOneWidget);
    expect(find.text('验证并准备恢复'), findsNothing);
    expect(find.text('数据版本：'), findsOneWidget);
    expect(operations.prepareCalls, 0);
    final picker = tester.widget<TextButton>(
      find.byKey(const ValueKey<String>('backup-restore-picker')),
    );
    expect(picker.onPressed, isNull);
    expect(operations.inspectCalls, 0);

    await tester.pumpWidget(_screen(coordinator, key: const ValueKey('new')));
    expect(find.text('开始恢复'), findsOneWidget);
    expect(find.text('验证并准备恢复'), findsNothing);
    expect(operations.prepareCalls, 0);
    final recreatedPicker = tester.widget<TextButton>(
      find.byKey(const ValueKey<String>('backup-restore-picker')),
    );
    expect(recreatedPicker.onPressed, isNull);
    expect(operations.inspectCalls, 0);

    await tester.tap(find.text('开始恢复'));
    await tester.pumpAndSettle();
    expect(operations.commitCalls, 1);
  });

  testWidgets('cancel clears the Application prepared projection',
      (WidgetTester tester) async {
    final operations = _ScreenOperations()..prepared = _preparedState;
    final coordinator = BackupRestoreCoordinator(operations: operations);

    await tester.pumpWidget(_screen(coordinator));
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();

    expect(operations.cancelCalls, 1);
    expect(operations.preparedRestore, isNull);
    expect(find.text('开始恢复'), findsNothing);
    expect(find.text('验证并准备恢复'), findsNothing);

    final picker = tester.widget<TextButton>(
      find.byKey(const ValueKey<String>('backup-restore-picker')),
    );
    expect(picker.onPressed, isNotNull);

    await tester.pumpWidget(_screen(coordinator, key: const ValueKey('idle')));
    expect(find.text('开始恢复'), findsNothing);
    expect(find.text('验证并准备恢复'), findsNothing);
  });

  testWidgets('keeps one backup structure across light and dark themes', (
    WidgetTester tester,
  ) async {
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
        _screen(
          coordinator,
          key: ValueKey<Brightness>(brightness),
          theme: theme,
        ),
      );

      expect(find.text('全量备份与迁移'), findsOneWidget);
      expect(find.text('从备份恢复'), findsOneWidget);
      expect(find.text('导出全量备份 (.shiroha)'), findsOneWidget);
      expect(find.text('导入结构化题目包'), findsOneWidget);
      expect(find.text('.shiroha-content'), findsOneWidget);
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
      expect(tester.takeException(), isNull);
    }
  });
}
