import 'dart:io';

import 'package:path/path.dart' as p;

import '../../domain/backup/backup_failure.dart';
import '../../domain/backup/backup_manifest.dart';
import 'backup_native_files.dart';
import 'backup_filesystem.dart';

/// Private locks outside every swapped root. Startup readers share the first lock and
/// journal publishers/recovery hold it exclusively. The second protects all admitted LIVE processes.
final class BackupProfileAccess {
  BackupProfileAccess(this.root);

  final Directory root;
  void Function()? _releaseLive;

  Future<T> withJournal<T>(Future<T> Function() action,
      {bool exclusive = true}) async {
    await BackupFilesystem.checkDirectoryPrefix(root);
    await root.create(recursive: true);
    final release = BackupNativeFiles.lock(
        p.join(root.path, 'journal-access.lock'),
        exclusive: exclusive);
    try {
      return await action();
    } finally {
      release();
    }
  }

  String get _livePath => p.join(root.path, 'live-admission.lock');

  // Every call here is inside withJournal, including the handback from an
  // exclusive restore to the process's pre-existing shared admission.
  void admitLive() {
    _releaseLive ??= BackupNativeFiles.lock(_livePath, exclusive: false);
  }

  void releaseLive() {
    _releaseLive?.call();
    _releaseLive = null;
  }

  Future<T> withExclusiveLive<T>(Future<T> Function() action) async {
    final admitted = _releaseLive != null;
    releaseLive();
    try {
      final release = BackupNativeFiles.lock(_livePath, exclusive: true);
      try {
        return await action();
      } finally {
        release();
      }
    } finally {
      if (admitted) {
        try {
          admitLive();
        } catch (_) {
          // Losing the previously admitted generation must isolate this app.
          throw const BackupException(BackupFailure.rollbackFailed);
        }
      }
    }
  }
}
