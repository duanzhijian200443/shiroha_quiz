import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../../domain/backup/backup_failure.dart';
import '../../domain/backup/backup_manifest.dart';
import '../../domain/backup/backup_values.dart';
import '../file_library/windows_reparse_point_probe.dart';
import 'backup_filesystem.dart';

/// Private ownership of a validated preview until cancellation or PREPARED.
/// The sibling receipt survives partial deletion. Process exit releases its lock.
final class BackupPreviewStaging {
  BackupPreviewStaging._(this._receipt, this._handle);

  static const _uuid =
      r'[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}';
  static final _receiptName =
      RegExp('^preview-v1-([0-9]+)-($_uuid)-([A-Za-z0-9_-]{1,128})\\.owner\$');
  static final _session = const Uuid().v4();
  static const _journalFiles = {
    'journal.json',
    'journal.json.bak',
    'journal.json.tombstone'
  };
  static const _journalTemps = {
    'journal.json.tmp',
    'journal.json.tombstone.tmp',
    'journal.json.tombstone.bak'
  };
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
    final anchor = await _existingPrefix(support.absolute);
    return Directory(p.join(await anchor.resolveSymbolicLinks(),
        p.relative(restore.absolute.path, from: anchor.path)));
  }

  static Future<Directory> _existingPrefix(Directory directory) async {
    var anchor = directory;
    while (await FileSystemEntity.type(anchor.path, followLinks: false) ==
            FileSystemEntityType.notFound &&
        !p.equals(anchor.path, anchor.parent.path)) {
      anchor = anchor.parent;
    }
    return anchor;
  }

  static Future<Directory> createDirectory(
      Directory root, String operationId) async {
    final staging = Directory(p.join(root.path, 'staging'));
    if (!await _plainRoot(await _existingPrefix(staging)) ||
        !RegExp(r'^[A-Za-z0-9_-]{1,100}$').hasMatch(operationId)) {
      throw const BackupException(BackupFailure.storageUnavailable);
    }
    await staging.create(recursive: true);
    return staging.createTemp('$operationId-');
  }

  static Future<void> checkJournalLocation(Directory root) async {
    final journal = Directory(p.join(root.path, 'journal'));
    final existing = await _existingPrefix(journal);
    if (!await _plainRoot(existing)) {
      throw const BackupException(BackupFailure.journalInvalid);
    }
    if (p.equals(existing.path, journal.path)) {
      await for (final entry in journal.list(followLinks: false)) {
        final name = p.basename(entry.path);
        if ((_journalFiles.contains(name) || _journalTemps.contains(name)) &&
            !_plain(entry)) {
          throw const BackupException(BackupFailure.journalInvalid);
        }
      }
    }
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
        _deletePlainEntry(_receipt.parent.parent, _receipt);
      } catch (_) {
        // Startup can remove a released receipt after its stage is gone.
      }
    }
  }

  static String _key(File file) => Platform.isWindows
      ? p.normalize(file.absolute.path).toLowerCase()
      : p.normalize(file.absolute.path);

  static bool _plain(FileSystemEntity entry) =>
      entry is! Link && !WindowsReparsePointProbe.isReparsePoint(entry.path);

  /// Called only by startup, while its exclusive B0 gate is quiescent.
  static Future<void> reclaim(Directory root,
      {Future<void> Function()? beforeDelete}) async {
    if (!await _plainRoot(root)) return;
    await _requireAbsentJournal(root);
    final staging = Directory(p.join(root.path, 'staging'));
    if (!await _plainRoot(staging)) return;
    await for (final entry in staging.list(followLinks: false)) {
      final match = _receiptName.firstMatch(p.basename(entry.path));
      if (match == null || entry is! File || !_plain(entry)) continue;
      if (await FileSystemEntity.type(entry.path, followLinks: false) !=
          FileSystemEntityType.file) {
        continue;
      }
      // Never open another isolate's lock in the same process. Closing that
      // second descriptor could release its POSIX lock.
      if (match[1] == '$pid' && match[2] != _session) continue;
      final key = _key(entry);
      if (!_held.add(key)) continue;
      try {
        final stage = Directory(p.join(entry.parent.path, match[3]!));
        try {
          await _reclaimReceipt(root, entry, stage, beforeDelete);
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
  }

  static Future<bool> _plainRoot(Directory directory) async {
    final kind =
        await FileSystemEntity.type(directory.path, followLinks: false);
    if (kind == FileSystemEntityType.notFound) {
      try {
        await directory.list(followLinks: false).drain<void>();
      } on PathNotFoundException {
        return false;
      }
      throw const BackupException(BackupFailure.storageUnavailable);
    }
    return kind == FileSystemEntityType.directory &&
        _plain(directory) &&
        p.equals(
            await directory.resolveSymbolicLinks(), directory.absolute.path);
  }

  static Future<void> _requireAbsentJournal(Directory root) async {
    final journal = Directory(p.join(root.path, 'journal'));
    try {
      final type =
          await FileSystemEntity.type(journal.path, followLinks: false);
      if (type != FileSystemEntityType.notFound &&
          (type != FileSystemEntityType.directory || !_plain(journal))) {
        throw const BackupException(BackupFailure.journalInvalid);
      }
      await for (final entry in journal.list(followLinks: false)) {
        final name = p.basename(entry.path);
        if (_journalFiles.contains(name)) {
          throw const BackupException(BackupFailure.journalInvalid);
        }
        if (_journalTemps.contains(name)) {
          throw const BackupException(BackupFailure.storageUnavailable);
        }
      }
    } on PathNotFoundException {
      // A fresh environment has no journal directory.
    } on FileSystemException {
      throw const BackupException(BackupFailure.journalInvalid);
    }
  }

  static Future<bool> _missingChild(Directory parent, String name) async {
    if (!await _plainRoot(parent)) return false;
    return !(await parent
        .list(followLinks: false)
        .any((e) => p.basename(e.path) == name));
  }

  static Future<void> _reclaimReceipt(Directory root, File receipt,
      Directory stage, Future<void> Function()? beforeDelete) async {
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
      await _requireAbsentJournal(root);
      final kind = await FileSystemEntity.type(stage.path, followLinks: false);
      if (kind != FileSystemEntityType.notFound) {
        if (kind != FileSystemEntityType.directory || !_plain(stage)) return;
        if (!await _deletePreview(root, stage, digest, beforeDelete)) return;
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
    _deletePlainEntry(root, receipt);
  }

  static Future<bool> _deletePreview(Directory root, Directory stage,
      String digest, Future<void> Function()? beforeDelete) async {
    final manifestFile =
        File(p.join(stage.path, BackupValues.manifestArchivePath));
    final kind =
        await FileSystemEntity.type(manifestFile.path, followLinks: false);
    if (kind == FileSystemEntityType.notFound) {
      if (!await stage.list(followLinks: false).isEmpty) return false;
      _deletePlainEntry(root, stage);
      return true;
    }
    if (kind != FileSystemEntityType.file ||
        !_plain(manifestFile) ||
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
        if (!_plain(entry)) return false;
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
      _deletePlainEntry(root, entry);
    }
    return true;
  }

  static void _deletePlainEntry(Directory root, FileSystemEntity entry) {
    final path = entry.absolute.path;
    final base = root.absolute.path;
    final expected = entry is Directory
        ? FileSystemEntityType.directory
        : FileSystemEntityType.file;
    final type = FileSystemEntity.typeSync(path, followLinks: false);
    if (!p.isWithin(base, path) ||
        type != expected ||
        !_plain(entry) ||
        !p.equals(entry.resolveSymbolicLinksSync(), path)) {
      throw const BackupException(BackupFailure.storageUnavailable);
    }
    // Recheck the parent chain immediately before a non-recursive unlink.
    // No Dart callback can run between this check and deletion.
    for (var parent = entry.parent;; parent = parent.parent) {
      if (FileSystemEntity.typeSync(parent.path, followLinks: false) !=
              FileSystemEntityType.directory ||
          !_plain(parent)) {
        throw const BackupException(BackupFailure.storageUnavailable);
      }
      if (p.equals(parent.absolute.path, base)) break;
    }
    entry.deleteSync();
  }
}
