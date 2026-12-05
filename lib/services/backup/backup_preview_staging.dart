import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../../domain/backup/backup_failure.dart';
import '../../domain/backup/backup_manifest.dart';
import '../../domain/backup/backup_values.dart';
import 'backup_journal_store.dart';
import 'backup_filesystem.dart';
import 'backup_native_files.dart';

/// Private ownership of a validated preview until cancellation or PREPARED.
/// The sibling receipt survives partial deletion. Process exit releases its lock.
final class BackupPreviewStaging {
  BackupPreviewStaging._(this._receipt, this._handle);

  static const _uuid =
      r'[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}';
  static final _receiptName = RegExp(
      '^preview-v1-([0-9]+)-($_uuid)-([A-Za-z0-9_-]{1,128})\\.owner\$',
      caseSensitive: !Platform.isWindows);
  static final _session = const Uuid().v4();
  // POSIX byte-range locks belong to a process, including its other isolates.
  static final _held = <String>{};

  final File _receipt;
  final RandomAccessFile _handle;

  /// Resolve OS aliases above the supplied application-support directory.
  /// Keep all environment and restore components below it independently visible
  /// to the no-follow checks, including ones that do not exist yet.
  static Future<Directory> resolveRestoreRoot(
      Directory support, Directory restore) async {
    if (!p.isWithin(support.absolute.path, restore.absolute.path)) {
      throw const BackupException(BackupFailure.storageUnavailable);
    }
    final anchor = await BackupFilesystem.existingPrefix(support.absolute);
    return Directory(p.join(await anchor.resolveSymbolicLinks(),
        p.relative(restore.absolute.path, from: anchor.path)));
  }

  static Future<Directory> createDirectory(
      Directory root, String operationId) async {
    final staging = Directory(p.join(root.path, 'staging'));
    if (!await BackupFilesystem.isPlainDirectory(
            await BackupFilesystem.existingPrefix(staging)) ||
        !RegExp(r'^[A-Za-z0-9_-]{1,100}$').hasMatch(operationId)) {
      throw const BackupException(BackupFailure.storageUnavailable);
    }
    await staging.create(recursive: true);
    return staging.createTemp('$operationId-');
  }

  static Future<BackupPreviewStaging> hold(
      Directory stage, BackupManifest manifest) async {
    final id = p.basename(stage.path);
    final receipt =
        File(p.join(stage.parent.path, 'preview-v1-$pid-$_session-$id.owner'));
    // The archive reader owns validation. Its streamed extraction need not
    // leave a reusable manifest stream. Seal the validated inventory itself.
    final inventory =
        File(p.join(stage.path, BackupValues.manifestArchivePath));
    await inventory.writeAsString(jsonEncode(manifest.toJson()), flush: true);
    final digest = BackupFilesystem.sha256File(inventory.path);
    await receipt.create(exclusive: true);
    final key = _key(receipt);
    _held.add(key);
    RandomAccessFile? handle;
    try {
      handle = await receipt.open(mode: FileMode.append);
      await handle.lock(FileLock.exclusive);
      await handle.writeString('shiroha-preview-v1 $id $digest\n');
      await handle.flush();
      return BackupPreviewStaging._(receipt, handle);
    } catch (_) {
      await handle?.close();
      _held.remove(key);
      rethrow;
    }
  }

  Future<void> release({required bool forget}) async {
    await _handle.close();
    _held.remove(_key(_receipt));
    if (forget) {
      try {
        await BackupNativeFiles.remove(_receipt.parent.parent, _receipt);
      } catch (_) {
        // Startup can remove a released receipt after its stage is gone.
      }
    }
  }

  static String _key(File file) => Platform.isWindows
      ? p.normalize(file.absolute.path).toLowerCase()
      : p.normalize(file.absolute.path);

  /// Called only by startup, while its exclusive B0 gate is quiescent.
  static Future<void> reclaim(Directory root,
      {Future<void> Function()? beforeDelete}) async {
    if (!await BackupFilesystem.isPlainDirectory(root)) return;
    await BackupJournalStore(keyRoot: root).requireAbsent();
    final staging = Directory(p.join(root.path, 'staging'));
    if (!await BackupFilesystem.isPlainDirectory(staging)) return;
    await BackupNativeFiles.withPreviewCleanup(
        root, (cleanup) => _reclaim(root, staging, cleanup, beforeDelete));
  }

  static Future<void> _reclaim(
      Directory root,
      Directory staging,
      BackupPreviewCleanup cleanup,
      Future<void> Function()? beforeDelete) async {
    final retainedStages = <String>{};
    for (final source in await cleanup.restorePending()) {
      final child = p.split(source)[1];
      retainedStages.add(_receiptName.firstMatch(child)?[3] ?? child);
    }
    final claims = <String, List<FileSystemEntity>>{};
    await for (final entry in staging.list(followLinks: false)) {
      final match = _receiptName.firstMatch(p.basename(entry.path));
      if (match == null) continue;
      final stage = match[3]!;
      if (retainedStages.contains(stage)) continue;
      final id = Platform.isWindows ? stage.toLowerCase() : stage;
      (claims[id] ??= []).add(entry);
    }
    for (final owners in claims.values) {
      // A receipt proves a released owner only for a uniquely claimed stage.
      // Include even malformed/wrong-type competing entries in that decision.
      if (owners.length != 1) continue;
      final entry = owners.single;
      if (entry is! File || !BackupFilesystem.isPlainEntry(entry)) continue;
      final match = _receiptName.firstMatch(p.basename(entry.path))!;
      // Never open another isolate's lock in the same process. Closing that
      // second descriptor could release its POSIX lock.
      if (match[1] == '$pid' && match[2] != _session) continue;
      final key = _key(entry);
      if (!_held.add(key)) continue;
      try {
        final stage = Directory(p.join(entry.parent.path, match[3]!));
        try {
          await _reclaimReceipt(root, entry, stage, cleanup, beforeDelete);
        } catch (error) {
          // Another startup may finish the same released preview first. Both
          // names must actually be absent before treating its work as complete.
          if (!(error is PathNotFoundException ||
                  error is BackupException &&
                      error.failure == BackupFailure.storageUnavailable) ||
              !await _missingChild(staging, p.basename(entry.path)) ||
              !await _missingChild(staging, p.basename(stage.path))) {
            rethrow;
          }
        }
      } finally {
        _held.remove(key);
      }
    }
    if (retainedStages.isNotEmpty) {
      throw const BackupException(BackupFailure.storageUnavailable);
    }
  }

  static Future<bool> _missingChild(Directory parent, String name) async {
    if (!await BackupFilesystem.isPlainDirectory(parent)) return false;
    return !(await parent
        .list(followLinks: false)
        .any((e) => p.equals(p.basename(e.path), name)));
  }

  static Future<void> _reclaimReceipt(
      Directory root,
      File receipt,
      Directory stage,
      BackupPreviewCleanup cleanup,
      Future<void> Function()? beforeDelete) async {
    final id = p.basename(stage.path);
    final handle = await receipt.open(); // Never create a missing receipt.
    try {
      try {
        await handle.lock(FileLock.shared);
      } on FileSystemException catch (error) {
        // Windows sharing/lock violation, POSIX EACCES/EAGAIN/EWOULDBLOCK.
        if ((Platform.isWindows ? const {32, 33} : const {11, 13, 35})
            .contains(error.osError?.errorCode)) {
          return;
        }
        rethrow;
      }
      final prefix = 'shiroha-preview-v1 $id ';
      if (await handle.length() != prefix.length + 65) return;
      final witness = ascii.decode(await handle.read(prefix.length + 65),
          allowInvalid: true);
      if (!witness.startsWith(prefix) || !witness.endsWith('\n')) return;
      final digest = witness.substring(prefix.length, witness.length - 1);
      if (!RegExp(r'^[a-f0-9]{64}$').hasMatch(digest)) return;

      // A previously active preview may have published PREPARED between the
      // startup read and this lock. Every generation stays with journal recovery.
      await BackupJournalStore(keyRoot: root).requireAbsent();
      final kind = await FileSystemEntity.type(stage.path, followLinks: false);
      if (kind != FileSystemEntityType.notFound) {
        if (kind != FileSystemEntityType.directory ||
            !BackupFilesystem.isPlainEntry(stage)) {
          return;
        }
        if (!await _deletePreview(cleanup, stage, digest, beforeDelete)) return;
      } else {
        // Distinguish an inaccessible directory from an already removed stage.
        try {
          await stage.list(followLinks: false).drain<void>();
          return;
        } on PathNotFoundException {
          // The receipt alone remains after a completed directory deletion.
        }
      }
    } finally {
      await handle.close();
    }
    await cleanup.remove(receipt);
  }

  static Future<bool> _deletePreview(
      BackupPreviewCleanup cleanup,
      Directory stage,
      String digest,
      Future<void> Function()? beforeDelete) async {
    final manifestFile =
        File(p.join(stage.path, BackupValues.manifestArchivePath));
    final kind =
        await FileSystemEntity.type(manifestFile.path, followLinks: false);
    if (kind == FileSystemEntityType.notFound) {
      if (!await stage.list(followLinks: false).isEmpty) return false;
      await cleanup.remove(stage);
      return true;
    }
    if (kind != FileSystemEntityType.file ||
        !BackupFilesystem.isPlainEntry(manifestFile) ||
        await manifestFile.length() > BackupValues.manifestEntryMaxBytes ||
        BackupFilesystem.sha256File(manifestFile.path) != digest) {
      return false;
    }
    final manifest =
        BackupManifest.fromJsonString(await manifestFile.readAsString());
    final files = {
      BackupValues.databaseArchivePath,
      ...manifest.managedFiles.map((entry) => entry.archivePath),
      ...manifest.contentAssets.map((entry) => entry.archivePath),
    };
    final directories = {
      'database',
      'files',
      'files/library',
      'files/content_assets',
      ...manifest.contentAssets
          .map((entry) => p.posix.dirname(entry.archivePath))
    };
    final removal = <FileSystemEntity>[];
    Future<bool> inspect(Directory parent) async {
      await for (final entry in parent.list(followLinks: false)) {
        final name =
            p.split(p.relative(entry.path, from: stage.path)).join('/');
        if (!BackupFilesystem.isPlainEntry(entry)) return false;
        if (entry is File && name == BackupValues.manifestArchivePath) continue;
        if (entry is Directory && directories.contains(name)) {
          if (!await inspect(entry)) return false;
        } else if (entry is! File || !files.contains(name)) {
          return false;
        }
        removal.add(entry);
      }
      return true;
    }

    if (!await inspect(stage)) return false;
    // Keep the manifest until all other entries are gone. A partial pass can
    // prove exactly the remaining subset on retry. Never delete recursively.
    for (final entry in [...removal, manifestFile, stage]) {
      await beforeDelete?.call();
      await cleanup.remove(entry);
    }
    return true;
  }
}
