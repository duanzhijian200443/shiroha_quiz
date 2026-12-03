import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../../application/backup/backup_contracts.dart';
import '../../domain/assets/library_file.dart';
import '../../domain/backup/backup_failure.dart';
import '../../domain/backup/backup_manifest.dart';
import '../file_library/windows_reparse_point_probe.dart';
import 'backup_filesystem.dart';
import 'sha256.dart';

/// The complete pre-restore managed tree includes local-only files whose
/// hashes are absent from the portable manifest and from the database.
final class BackupRollbackFiles {
  BackupRollbackFiles._(this._files, this._directories);

  final Map<String, (int, String)> _files;
  final List<String> _directories;

  static Future<BackupRollbackFiles> measure(Directory root,
      {bool allowMissingRoot = false}) async {
    final files = <String, (int, String)>{};
    final directories = <String>[];
    // Inspect each entry before descending. In particular a Windows
    // junction must not be traversed as a directory.
    Future<void> visit(Directory directory) async {
      await for (final entry in directory.list(followLinks: false)) {
        final key = p.split(p.relative(entry.path, from: root.path)).join('/');
        if (entry is Link ||
            WindowsReparsePointProbe.isReparsePoint(entry.path)) {
          throw const BackupException(BackupFailure.integrityMismatch);
        }
        if (entry is Directory) {
          directories.add(key);
          await visit(entry);
        } else if (entry is File) {
          files[key] =
              (await entry.length(), BackupFilesystem.sha256File(entry.path));
        } else {
          throw const BackupException(BackupFailure.integrityMismatch);
        }
      }
    }

    final type = await FileSystemEntity.type(root.path, followLinks: false);
    if (type == FileSystemEntityType.notFound) {
      // Directory listing distinguishes a missing root from an access error.
      try {
        await root.list(followLinks: false).drain<void>();
      } on PathNotFoundException {
        if (allowMissingRoot) return BackupRollbackFiles._(files, directories);
        throw const BackupException(BackupFailure.integrityMismatch);
      }
      throw const BackupException(BackupFailure.storageUnavailable);
    }
    if (type != FileSystemEntityType.directory ||
        WindowsReparsePointProbe.isReparsePoint(root.path)) {
      throw const BackupException(BackupFailure.integrityMismatch);
    }
    await visit(root);
    return BackupRollbackFiles._(files, directories);
  }

  String digest(String operationId, String databaseKey, String filesKey,
      String databaseHash) {
    final hash = StreamingSha256();
    void add(List<Object> row) =>
        hash.update(utf8.encode('${jsonEncode(row)}\n'));
    add([operationId, databaseKey, filesKey, databaseHash]);
    for (final key in _directories.toList()..sort()) {
      add(['directory', key]);
    }
    for (final key in _files.keys.toList()..sort()) {
      final (size, digest) = _files[key]!;
      add(['file', key, size, digest]);
    }
    return hash.digestHex();
  }

  void verifyInventory(RecoveryFileInventory inventory,
      {bool libraryOnly = false}) {
    final registered = <String>{};
    for (final row in inventory.libraryFiles) {
      final key = row.storageKey.replaceAll(r'\', '/');
      if (!LibraryFile.isSafeStorageKey(row.storageKey) ||
          !registered.add(key) ||
          _files[key] != (row.sizeBytes, row.sha256)) {
        throw const BackupException(BackupFailure.integrityMismatch);
      }
    }
    for (final (source, asset) in inventory.contentAssets) {
      final entry = _files['content_assets/$source/$asset'];
      if (entry == null || entry.$1 == 0) {
        throw const BackupException(BackupFailure.integrityMismatch);
      }
    }
    // Older private copies have no whole-tree digest. Every installed file
    // then needs independent size/hash evidence from the old database.
    if (libraryOnly &&
        (inventory.hasLocalAssetRoots ||
            inventory.contentAssets.isNotEmpty ||
            _files.length != registered.length)) {
      throw const BackupException(BackupFailure.integrityMismatch);
    }
  }
}
