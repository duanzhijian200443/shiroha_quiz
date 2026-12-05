import 'dart:async';

import '../../core/observability/log_writer.dart';
import '../../core/observability/trace_context.dart';
import '../../domain/backup/backup_failure.dart';
import '../../domain/backup/backup_manifest.dart';
import 'backup_contracts.dart';
import 'backup_restore_gate.dart';

/// Presentation can select, publish or withdraw its own export. The private
/// package path and exclusive B0 gate stay behind these actions.
typedef BackupDirectoryExportRequest = ({
  Future<DirectoryBackupState> Function(String? retainedId,
      {String? replaceId}) prepare,
  Future<bool> Function() select,
  Future<DirectoryBackupState> Function() deliver,
  Future<void> Function() close,
});

final class BackupRestoreCoordinator {
  BackupRestoreCoordinator({
    required BackupRestoreOperations operations,
    BackupDirectoryExport Function()? createDirectoryExport,
    Future<void> Function()? compositionReload,
    void Function(String diagnosticId)? onRollbackFailed,
  })  : _operations = operations,
        _createDirectoryExport = createDirectoryExport,
        _compositionReload = compositionReload,
        _onRollbackFailed = onRollbackFailed;

  final BackupRestoreOperations _operations;
  final BackupDirectoryExport Function()? _createDirectoryExport;
  final Future<void> Function()? _compositionReload;
  final void Function(String diagnosticId)? _onRollbackFailed;
  bool _busy = false;

  bool get isBusy => _busy;
  bool get hasDirectoryExport => _createDirectoryExport != null;

  PreparedRestoreState? get preparedRestore => _operations.preparedRestore;

  Future<T> _runExclusive<T>({
    required TraceOperationKind operationKind,
    required Future<T> Function() action,
    bool quiesceMutations = false,
    bool failFastQuiescence = false,
  }) async {
    if (_busy) {
      throw const BackupException(BackupFailure.restoreBusy);
    }
    BackupRestoreMutationGate.instance.acquireExclusive();
    _busy = true;
    var maintenanceEntered = false;
    try {
      return await TraceContext.runRoot<T>(
        operationKind: operationKind,
        action: () async {
          if (failFastQuiescence) {
            BackupRestoreMutationGate.instance.tryEnterQuiescence();
            maintenanceEntered = true;
          } else if (quiesceMutations) {
            await BackupRestoreMutationGate.instance.enterQuiescence();
            maintenanceEntered = true;
          }
          try {
            return await action();
          } on BackupException catch (error) {
            if (error.failure == BackupFailure.rollbackFailed) {
              BackupRestoreMutationGate.instance.blockUntilRestart();
              _onRollbackFailed?.call(
                error.diagnosticId ?? TraceContext.correlationId!,
              );
            }
            rethrow;
          }
        },
      );
    } finally {
      if (maintenanceEntered) {
        BackupRestoreMutationGate.instance.exitQuiescence();
      }
      BackupRestoreMutationGate.instance.releaseExclusive();
      _busy = false;
    }
  }

  Future<BackupExportSummary> exportTo(String destinationPath) {
    return _export(() => _operations.exportTo(destinationPath));
  }

  Future<List<DirectoryBackupState>> retainedDirectoryBackups() async =>
      await _createDirectoryExport?.call().status() ?? const [];

  BackupDirectoryExportRequest? beginDirectoryExport() {
    final target = _createDirectoryExport?.call();
    if (target == null) return null;
    final commands = <Future<void>>{};
    Future<DirectoryBackupState> track(Future<DirectoryBackupState> command) {
      final joined =
          command.then<void>((_) {}, onError: (Object _, StackTrace __) {});
      commands.add(joined);
      unawaited(joined.then<void>((_) {
        commands.remove(joined);
      }));
      return command;
    }

    return (
      prepare: (id, {replaceId}) => track(_runExclusive(
            operationKind: TraceOperationKind.backupExport,
            failFastQuiescence: true,
            action: () async {
              BackupExportSummary? generated;
              try {
                final state = await target.prepare(id, (path) async {
                  return generated = await _operations.exportTo(path);
                }, replaceId: replaceId);
                LogWriter.info('B0 private backup ready',
                    module: 'Backup',
                    data: {
                      'stage':
                          id == null ? 'private_generated' : 'private_reused',
                      'status': 'success',
                      if (generated case final summary?) ...{
                        'fileCount': summary.fileCount,
                        'byteCount':
                            summary.databaseSizeBytes + summary.managedBytes,
                      },
                    });
                return state;
              } catch (error) {
                _logDirectoryFailure('private_prepare', error);
                rethrow;
              }
            },
          )),
      select: target.select,
      deliver: () => track(_runExclusive(
            operationKind: TraceOperationKind.backupExport,
            action: () async {
              try {
                final state = await target.deliver();
                LogWriter.info('B0 external export confirmed',
                    module: 'Backup',
                    data: {'stage': 'external_confirmed', 'status': 'success'});
                return state;
              } catch (error) {
                _logDirectoryFailure('external_delivery', error);
                rethrow;
              }
            },
          )),
      close: () async {
        await target.close();
        await Future.wait(commands.toList());
      },
    );
  }

  static void _logDirectoryFailure(String stage, Object error) {
    final failure =
        error is BackupException ? error.failure : BackupFailure.internalError;
    final uncertain = failure == BackupFailure.exportUnconfirmed;
    LogWriter.warning('B0 export outcome', module: 'Backup', data: {
      'stage': uncertain ? 'external_unconfirmed' : stage,
      'status': uncertain ? 'unconfirmed' : 'failed',
      'failureCode': failure.name,
    });
  }

  Future<BackupExportSummary> _export(
    Future<BackupExportSummary> Function() publish,
  ) {
    return _runExclusive(
      operationKind: TraceOperationKind.backupExport,
      failFastQuiescence: true,
      action: () async {
        final result = await publish();
        LogWriter.info(
          'B0 export completed',
          module: 'Backup',
          data: <String, Object?>{
            'stage': 'completed',
            'status': 'success',
            'fileCount': result.fileCount,
            'byteCount': result.databaseSizeBytes + result.managedBytes,
          },
        );
        return result;
      },
    );
  }

  Future<BackupRestorePreview> inspectPackage(String packagePath) {
    return _runExclusive(
      operationKind: TraceOperationKind.backupRestore,
      action: () async {
        final result = await _operations.inspectPackage(packagePath);
        LogWriter.info(
          'B0 package inspected',
          module: 'Backup',
          data: <String, Object?>{
            'stage': 'inspected',
            'status': 'success',
            'fileCount': result.fileCount,
            'byteCount': result.totalSizeBytes,
          },
        );
        return result;
      },
    );
  }

  Future<BackupRestorePreview> prepareRestore(String packagePath) {
    return _runExclusive(
      operationKind: TraceOperationKind.backupRestore,
      action: () async {
        final result = await _operations.prepareRestore(packagePath);
        LogWriter.info(
          'B0 restore staged',
          module: 'Backup',
          data: <String, Object?>{
            'stage': 'staged',
            'status': 'success',
            'fileCount': result.fileCount,
            'byteCount': result.totalSizeBytes,
          },
        );
        return result;
      },
    );
  }

  Future<void> cancelPreparedRestore() {
    return _runExclusive<void>(
      operationKind: TraceOperationKind.backupRestore,
      action: () async {
        await _operations.cancelPreparedRestore();
        LogWriter.info(
          'B0 restore staging cancelled',
          module: 'Backup',
          data: <String, Object?>{
            'stage': 'cancelled',
            'status': 'cancelled',
          },
        );
      },
    );
  }

  Future<BackupRestoreSuccess> commitPreparedRestore() {
    return _runExclusive(
      operationKind: TraceOperationKind.backupRestore,
      quiesceMutations: true,
      action: () async {
        final result = await _operations.commitPreparedRestore(
          beforeCommitted: _compositionReload,
        );
        LogWriter.info(
          'B0 restore committed',
          module: 'Backup',
          data: <String, Object?>{
            'stage': 'committed',
            'status': 'success',
            'fileCount': result.fileCount,
          },
        );
        return result;
      },
    );
  }

  Future<BackupStartupRecovery> recoverStartupIfNeeded() {
    return _runExclusive(
      operationKind: TraceOperationKind.backupRestore,
      quiesceMutations: true,
      action: () async {
        var recovered = false;
        try {
          final result = await _operations.recoverStartupIfNeeded();
          recovered = !result.blocked;
          LogWriter.info(
            'B0 startup recovery',
            module: 'Backup',
            data: <String, Object?>{
              'stage': 'startup_recovery',
              'status': result.blocked
                  ? 'blocked'
                  : result.failure != null
                      ? 'deferred'
                      : result.recoveredJournalState == null
                          ? 'checked'
                          : 'recovered',
              'failureCode': result.failure?.name,
            },
          );
          return result;
        } finally {
          if (!recovered) {
            BackupRestoreMutationGate.instance.blockUntilRestart();
          }
        }
      },
    );
  }

  /// Rethrows a B0 exception with a diagnostic id when possible, without
  /// leaking raw errors into presentation logs.
  Never fail(Object error, StackTrace stackTrace) {
    LogWriter.error(
      'B0 operation failed',
      module: 'Backup',
      data: <String, Object?>{
        'status': 'failed',
        'failureCode': error is BackupException ? error.failure.name : null,
      },
    );
    Error.throwWithStackTrace(error, stackTrace);
  }
}
