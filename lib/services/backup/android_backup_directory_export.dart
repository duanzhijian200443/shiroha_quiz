import 'dart:io';

import 'package:flutter/services.dart';
import 'package:uuid/uuid.dart';

import '../../application/backup/backup_contracts.dart';
import '../../domain/backup/backup_failure.dart';
import '../../domain/backup/backup_manifest.dart';
import 'backup_disk_space.dart';

final class AndroidBackupDirectoryExport implements BackupDirectoryExport {
  static const _channel = MethodChannel('shiroha/backup_directory_export');
  final String _token = const Uuid().v4();
  File? _package;
  bool _closed = false;

  @override
  Future<bool> select() async {
    if (_closed) return false;
    final path = await _invoke<String>('select');
    if (path == null || _closed) return false;
    _package = File(path);
    return true;
  }

  @override
  Future<BackupExportSummary> publish(
    Future<BackupExportSummary> Function(String path) writeVerifiedPackage,
  ) async {
    final file = _package;
    if (file == null || _closed) {
      throw const BackupException(BackupFailure.canceled);
    }
    try {
      final summary = await writeVerifiedPackage(file.path);
      if (_closed) throw const BackupException(BackupFailure.canceled);
      final size = await file.length();
      final name = await _invoke<String>('publish', {
        'size': size,
        'requiredSpace': size + BackupFreeSpacePolicy.workingReserve(size),
      });
      if (name == null ||
          !RegExp(r'^shiroha_backup_[a-f0-9-]{36}( \([0-9]+\))?\.shiroha$')
              .hasMatch(name)) {
        throw const BackupException(BackupFailure.exportUnconfirmed);
      }
      return BackupExportSummary(
        fileName: name,
        schemaVersion: summary.schemaVersion,
        fileCount: summary.fileCount,
        databaseSizeBytes: summary.databaseSizeBytes,
        managedBytes: summary.managedBytes,
      );
    } on FileSystemException catch (e) {
      throw BackupException(
        const {28, 122}.contains(e.osError?.errorCode)
            ? BackupFailure.resourceLimitExceeded
            : BackupFailure.storageUnavailable,
      );
    } finally {
      // Native owns a fresh private cache directory for this selection.
      // Only this export writes its package. Never recursively sweep cache.
      try {
        if (await file.exists()) await file.delete();
        if (await file.parent.exists()) await file.parent.delete();
      } on FileSystemException {
        // Private cache reclamation can finish after a successful publication.
      }
    }
  }

  Future<T?> _invoke<T>(String method, [Map<String, Object>? fields]) async {
    try {
      return await _channel.invokeMethod<T>(method, {
        'token': _token,
        ...?fields,
      });
    } on PlatformException catch (e) {
      throw BackupException(switch (e.code) {
        'unsupportedDirectory' => BackupFailure.unsupportedExportDirectory,
        'unsupportedPlatform' => BackupFailure.unsupportedExportPlatform,
        'space' => BackupFailure.resourceLimitExceeded,
        'integrity' => BackupFailure.integrityMismatch,
        'unconfirmed' => BackupFailure.exportUnconfirmed,
        'busy' => BackupFailure.restoreBusy,
        'canceled' => BackupFailure.canceled,
        'storage' => BackupFailure.storageUnavailable,
        _ => method == 'publish'
            ? BackupFailure.exportUnconfirmed
            : BackupFailure.storageUnavailable,
      });
    } on MissingPluginException {
      throw BackupException(method == 'publish'
          ? BackupFailure.exportUnconfirmed
          : BackupFailure.storageUnavailable);
    }
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    try {
      await _invoke<void>('close');
    } on BackupException {
      // A detached Activity also cancels its own native operation.
    }
  }
}
