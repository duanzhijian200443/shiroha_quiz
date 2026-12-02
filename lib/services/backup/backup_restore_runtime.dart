import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../../application/backup/backup_contracts.dart';
import '../../application/content/content_asset_authority.dart';
import '../../core/observability/trace_context.dart';
import '../../data/repositories/backup_snapshot_repository.dart';
import '../../domain/backup/backup_failure.dart';
import '../../domain/backup/backup_manifest.dart';
import '../../domain/backup/backup_values.dart';
import '../../domain/backup/restore_journal.dart';
import '../file_library/managed_file_storage.dart';
import 'backup_archive_io.dart';
import 'backup_disk_space.dart';
import 'backup_filesystem.dart';
import 'backup_journal_store.dart';

/// Thrown by fault hooks to simulate a process crash: the runtime must NOT
/// roll back on this signal; the journal remains for startup recovery.
final class BackupCrashSimulation implements Exception {
  const BackupCrashSimulation();
}

/// Fault hooks used by deterministic restore tests. Production wiring passes
/// a no-op injector.
class BackupFaultInjector {
  const BackupFaultInjector();

  Future<void> beforeExportPublish() async {}
  Future<void> beforeRollbackSnapshot() async {}
  Future<void> beforeRollbackManagedFileCopy() async {}
  Future<void> beforePreparedJournalWrite() async {}
  Future<void> afterJournalPrepared() async {}
  Future<void> afterJournalSwapping() async {}
  Future<void> afterLiveDbReplaced() async {}
  Future<void> afterLiveFilesDeleted() async {}
  Future<void> afterLiveFilesReplaced() async {}
  Future<void> beforePostSwapValidation() async {}
  Future<void> beforeReopenProduction() async {}
  Future<void> beforeCommittedCleanup() async {}
  Future<void> beforeRollbackDbRestore() async {}
  Future<void> beforeRollbackFilesRestore() async {}
  Future<void> failRollbackPermanently() async {}
}

enum _RestoreCommitPhase { preJournal, prepared, swapping }

final class BackupRestoreRuntime implements BackupRestoreOperations {
  BackupRestoreRuntime({
    required BackupDatabaseAuthority databaseAuthority,
    required BackupSnapshotRepository snapshotRepository,
    required ManagedFileStorage managedFileStorage,
    ContentAssetStore? contentAssetStore,
    required Directory restoreRoot,
    required Directory managedFilesRoot,
    BackupDiskSpaceProbe diskSpaceProbe = const PlatformDiskSpaceProbe(),
    BackupFaultInjector faultInjector = const BackupFaultInjector(),
    String Function()? operationIdFactory,
  })  : _database = databaseAuthority,
        _snapshots = snapshotRepository,
        _managedFiles = managedFileStorage,
        _contentAssets = contentAssetStore,
        _restoreRoot = restoreRoot,
        _managedFilesRoot = managedFilesRoot,
        _diskSpaceProbe = diskSpaceProbe,
        _faultInjector = faultInjector,
        _operationIdFactory = operationIdFactory ?? _uuid.v4;

  static const Uuid _uuid = Uuid();

  final BackupDatabaseAuthority _database;
  final BackupSnapshotRepository _snapshots;
  final ManagedFileStorage _managedFiles;
  final ContentAssetStore? _contentAssets;
  final Directory _restoreRoot;
  final Directory _managedFilesRoot;
  final BackupDiskSpaceProbe _diskSpaceProbe;
  final BackupFaultInjector _faultInjector;
  final String Function() _operationIdFactory;

  StagedRestore? _staged;
  String? _stagedPackagePath;
  BackupJournalStore? _journalStore;

  BackupJournalStore get _journalStoreOrCreate {
    return _journalStore ??= BackupJournalStore(keyRoot: _restoreRoot);
  }

  @override
  PreparedRestoreState? get preparedRestore {
    final staged = _staged;
    if (staged == null) return null;
    final manifest = staged.manifest;
    return PreparedRestoreState(
      packageVersion: manifest.packageVersion,
      schemaVersion: manifest.schemaVersion,
      createdAtUtc: manifest.createdAtUtc,
      fileCount: manifest.managedFileCount,
      totalSizeBytes: manifest.totalDeclaredBytes,
    );
  }

  @override
  Future<BackupExportSummary> exportTo(String destinationPath) async {
    final destination = File(p.normalize(p.absolute(destinationPath)));
    await destination.parent.create(recursive: true);
    final operationId = _operationIdFactory();
    final workspace = await Directory(
      p.join(_restoreRoot.path, 'export', operationId),
    ).create(recursive: true);
    final tempPackage = p.join(
      destination.parent.path,
      '${p.basename(destination.path)}.$operationId.tmp',
    );
    String? publishBackupPath;
    var preservePublishBackup = false;
    try {
      final snapshotPath = p.join(
        workspace.path,
        'database',
        'shiroha.db',
      );
      final snapshot = await _snapshots.createSanitizedSnapshot(snapshotPath);
      final referencedAssetIdentities =
          await _snapshots.readReferencedContentAssetIdentities(snapshotPath);

      final copiedFiles = <ArchiveSourceFile>[];
      final copiedContentAssets = <BackupContentAssetEntry>[];
      var managedBytes = 0;
      for (final file in snapshot.files) {
        final source = _managedFiles.resolveManagedFile(file.storageKey);
        if (!await source.exists()) {
          throw const BackupException(BackupFailure.integrityMismatch);
        }
        final targetPath = p.join(
          workspace.path,
          'files',
          'library',
          file.fileId,
        );
        final measured = await BackupFilesystem.copyAndMeasure(
          sourcePath: source.path,
          targetPath: targetPath,
        );
        if (measured.sizeBytes != file.sizeBytes ||
            measured.sha256 != file.sha256) {
          throw const BackupException(BackupFailure.integrityMismatch);
        }
        managedBytes += measured.sizeBytes;
        copiedFiles.add(
          ArchiveSourceFile(fileId: file.fileId, path: targetPath),
        );
      }

      if (referencedAssetIdentities.isNotEmpty && _contentAssets == null) {
        throw const BackupException(BackupFailure.integrityMismatch);
      }
      final contentRecords = _contentAssets == null
          ? const <ContentAssetRecord>[]
          : await _contentAssets.listAssets();
      final recordsByIdentity = <(String, String), ContentAssetRecord>{
        for (final record in contentRecords)
          (record.sourceId, record.localAssetId): record,
      };
      final orderedAssetIdentities = referencedAssetIdentities.toList()
        ..sort((a, b) {
          final source = a.$1.compareTo(b.$1);
          return source == 0 ? a.$2.compareTo(b.$2) : source;
        });
      for (final identity in orderedAssetIdentities) {
        final record = recordsByIdentity[identity];
        final store = _contentAssets;
        if (record == null || store == null) {
          throw const BackupException(BackupFailure.integrityMismatch);
        }
        final sourceBytes = store.readAssetBytes(
          sourceId: identity.$1,
          localAssetId: identity.$2,
        );
        if (sourceBytes == null || sourceBytes.isEmpty) {
          throw const BackupException(BackupFailure.integrityMismatch);
        }
        final targetPath = p.join(
          workspace.path,
          'files',
          'content_assets',
          identity.$1,
          identity.$2,
        );
        await File(targetPath).parent.create(recursive: true);
        await File(targetPath).writeAsBytes(sourceBytes, flush: true);
        final measured = (
          sizeBytes: sourceBytes.length,
          sha256: BackupFilesystem.sha256File(targetPath),
        );
        if (measured.sizeBytes != record.sizeBytes ||
            measured.sha256 != record.sha256) {
          throw const BackupException(BackupFailure.integrityMismatch);
        }
        managedBytes += measured.sizeBytes;
        copiedFiles.add(
          ArchiveSourceFile(
            fileId: identity.$2,
            path: targetPath,
            archivePath: BackupValues.contentAssetArchivePath(
              sourceId: identity.$1,
              localAssetId: identity.$2,
            ),
          ),
        );
        copiedContentAssets.add(
          BackupContentAssetEntry(
            sourceId: identity.$1,
            localAssetId: identity.$2,
            storageKey: record.storageKey,
            archivePath: BackupValues.contentAssetArchivePath(
              sourceId: identity.$1,
              localAssetId: identity.$2,
            ),
            sizeBytes: measured.sizeBytes,
            sha256: measured.sha256,
          ),
        );
      }

      final durableBytes = File(snapshotPath).lengthSync() + managedBytes;
      if (snapshot.files.length + copiedContentAssets.length + 2 >
              BackupValues.maxArchiveEntries ||
          durableBytes > BackupValues.packageMaxDeclaredUncompressedBytes) {
        throw const BackupException(BackupFailure.resourceLimitExceeded);
      }
      await BackupFreeSpacePolicy.ensureAvailable(
        probe: _diskSpaceProbe,
        path: destinationPath,
        durableBytes: durableBytes * 2,
      );

      final manifest = BackupManifest(
        packageVersion: BackupValues.currentPackageVersion,
        schemaVersion: snapshot.schemaVersion,
        createdAtUtc: DateTime.now().toUtc(),
        database: BackupDatabaseEntry(
          archivePath: BackupValues.databaseArchivePath,
          sizeBytes: File(snapshotPath).lengthSync(),
          sha256: BackupFilesystem.sha256File(snapshotPath),
        ),
        managedFiles: <BackupManagedFileEntry>[
          for (var index = 0; index < snapshot.files.length; index++)
            BackupManagedFileEntry(
              fileId: snapshot.files[index].fileId,
              storageKey: snapshot.files[index].storageKey,
              archivePath: BackupValues.managedArchivePath(
                snapshot.files[index].fileId,
              ),
              sizeBytes: snapshot.files[index].sizeBytes,
              sha256: snapshot.files[index].sha256,
            ),
        ],
        contentAssets: copiedContentAssets,
      );
      if (manifest.encode().length > BackupValues.manifestEntryMaxBytes) {
        throw const BackupException(BackupFailure.resourceLimitExceeded);
      }
      final manifestPath = p.join(workspace.path, 'manifest.json');
      await File(manifestPath).writeAsString(
        manifest.encode(),
        flush: true,
      );

      await BackupArchiveIo.writeStoredPackage(
        packagePath: tempPackage,
        manifestPath: manifestPath,
        databasePath: snapshotPath,
        files: copiedFiles,
      );
      await BackupArchiveIo.verifyPackage(
        packagePath: tempPackage,
        manifest: manifest,
      );

      if (await destination.exists()) {
        publishBackupPath = p.join(
          destination.parent.path,
          '${p.basename(destination.path)}.$operationId.bak',
        );
        await destination.rename(publishBackupPath);
        try {
          await _faultInjector.beforeExportPublish();
          await File(tempPackage).rename(destination.path);
        } catch (_) {
          try {
            if (!await destination.exists() &&
                await File(publishBackupPath).exists()) {
              await File(publishBackupPath).rename(destination.path);
            } else {
              preservePublishBackup = true;
            }
          } catch (_) {
            preservePublishBackup = true;
          }
          rethrow;
        }
        try {
          await File(publishBackupPath).delete();
        } catch (_) {
          // A verified new package is already published. Retaining the
          // sibling old copy is safer than turning cleanup into failure.
        }
      } else {
        await _faultInjector.beforeExportPublish();
        await File(tempPackage).rename(destination.path);
      }

      return BackupExportSummary(
        fileName: p.basename(destinationPath),
        schemaVersion: snapshot.schemaVersion,
        fileCount: snapshot.files.length,
        databaseSizeBytes: manifest.database.sizeBytes,
        managedBytes: managedBytes,
      );
    } finally {
      await _deleteIfExists(workspace);
      await _deleteIfExists(File(tempPackage));
      if (!preservePublishBackup && publishBackupPath != null) {
        await _deleteIfExists(File(publishBackupPath));
      }
    }
  }

  @override
  Future<BackupRestorePreview> inspectPackage(String packagePath) async {
    final manifest = await BackupArchiveIo.readManifestOnly(packagePath);
    if (manifest.schemaVersion > BackupValues.currentSchemaVersion) {
      throw const BackupException(BackupFailure.unsupportedSchemaVersion);
    }
    return BackupRestorePreview(
      packageVersion: manifest.packageVersion,
      schemaVersion: manifest.schemaVersion,
      createdAtUtc: manifest.createdAtUtc,
      fileCount: manifest.managedFileCount,
      totalSizeBytes: manifest.totalDeclaredBytes,
    );
  }

  @override
  Future<BackupRestorePreview> prepareRestore(String packagePath) async {
    if (_staged != null) {
      throw const BackupException(BackupFailure.restoreBusy);
    }
    await _ensureNoPendingJournal();
    final manifest = await BackupArchiveIo.readManifestOnly(packagePath);
    if (manifest.packageVersion > BackupValues.currentPackageVersion) {
      throw const BackupException(BackupFailure.unsupportedPackageVersion);
    }
    if (manifest.schemaVersion > BackupValues.currentSchemaVersion) {
      throw const BackupException(BackupFailure.unsupportedSchemaVersion);
    }

    await BackupFreeSpacePolicy.ensureAvailable(
      probe: _diskSpaceProbe,
      path: _restoreRoot.path,
      durableBytes: manifest.totalDeclaredBytes,
    );

    final operationId = _operationIdFactory();
    final stagingRoot = Directory(
      p.join(_restoreRoot.path, 'staging', operationId),
    );
    await stagingRoot.create(recursive: true);
    try {
      final extracted = await BackupArchiveIo.extractAndValidate(
        packagePath: packagePath,
        stagingRoot: stagingRoot.path,
      );
      if (manifest.contentAssets.isNotEmpty && _contentAssets == null) {
        throw const BackupException(BackupFailure.integrityMismatch);
      }
      await _snapshots.openStagedAndValidate(extracted.databasePath);
      final staged = StagedRestore(
        stagingPath: stagingRoot.path,
        databasePath: extracted.databasePath,
        managedFilesPath: extracted.managedFilesRoot,
        contentAssetsPath: extracted.contentAssetsRoot,
        manifest: manifest,
      );
      await _verifyStagedLibraryFiles(staged);
      await _verifyStagedContentAssets(staged);
      _staged = staged;
      _stagedPackagePath = packagePath;
      return BackupRestorePreview(
        packageVersion: manifest.packageVersion,
        schemaVersion: manifest.schemaVersion,
        createdAtUtc: manifest.createdAtUtc,
        fileCount: manifest.managedFileCount,
        totalSizeBytes: manifest.totalDeclaredBytes,
      );
    } catch (_) {
      await _deleteIfExists(stagingRoot);
      rethrow;
    }
  }

  @override
  Future<void> cancelPreparedRestore() async {
    final journal = await _journalStoreOrCreate.read();
    if (journal != null && journal.state != RestoreJournalState.prepared) {
      throw const BackupException(BackupFailure.restoreBusy);
    }
    final staged = _staged;
    _staged = null;
    _stagedPackagePath = null;
    if (staged != null) {
      await _deleteIfExists(Directory(staged.stagingPath));
    }
    if (journal != null) {
      await _deleteKey(journal.stagingKey);
      await _deleteKey(journal.rollbackDbKey);
      await _deleteKey(journal.rollbackFilesKey);
      await _journalStoreOrCreate.clear();
    }
  }

  @override
  Future<BackupRestoreSuccess> commitPreparedRestore({
    Future<void> Function()? beforeCommitted,
  }) async {
    final staged = _staged;
    if (staged == null) {
      throw const BackupException(BackupFailure.invalidPackage);
    }
    final packagePath = _stagedPackagePath;
    if (packagePath == null) {
      throw const BackupException(BackupFailure.invalidPackage);
    }

    await _ensureNoPendingJournal();
    final operationId = _operationIdFactory();
    final journalStore = _journalStoreOrCreate;
    final stagingKey = _relativeKey(staged.stagingPath);
    final rollbackKey = 'rollback/$operationId';
    final rollbackDbKey = '$rollbackKey/db';
    final rollbackFilesKey = '$rollbackKey/files';
    final rollbackDbPath = journalStore.resolveKey(rollbackDbKey);
    final rollbackFilesPath = journalStore.resolveKey(rollbackFilesKey);

    final liveDbPath = await _database.productionDatabasePath();
    final liveManaged = _managedFilesRoot;

    var phase = _RestoreCommitPhase.preJournal;
    try {
      await _copyLiveToRollback(
        liveDbPath: liveDbPath,
        liveManaged: liveManaged,
        rollbackDbPath: rollbackDbPath,
        rollbackFilesPath: rollbackFilesPath,
      );
      final packageDigest = BackupFilesystem.sha256File(packagePath);
      var journal = RestoreJournal(
        version: 1,
        operationId: operationId,
        format: BackupValues.format,
        packageVersion: staged.manifest.packageVersion,
        schemaVersion: staged.manifest.schemaVersion,
        packageDigest: packageDigest,
        state: RestoreJournalState.prepared,
        updatedAtUtc: DateTime.now().toUtc(),
        stagingKey: stagingKey,
        rollbackDbKey: rollbackDbKey,
        rollbackFilesKey: rollbackFilesKey,
        fileCount: staged.manifest.managedFileCount,
        databaseSizeBytes: staged.manifest.database.sizeBytes,
        managedBytes: staged.manifest.managedFiles.fold<int>(
          0,
          (sum, file) => sum + file.sizeBytes,
        ),
      );
      await _faultInjector.beforePreparedJournalWrite();
      await journalStore.write(journal);
      phase = _RestoreCommitPhase.prepared;
      await _faultInjector.afterJournalPrepared();

      journal = journal.copyWithState(RestoreJournalState.swapping);
      try {
        await journalStore.write(journal);
        phase = _RestoreCommitPhase.swapping;
      } catch (_) {
        final observed = await _readJournalOrNull(journalStore);
        if (observed?.state == RestoreJournalState.swapping ||
            observed?.state == RestoreJournalState.rollingBack ||
            observed?.state == RestoreJournalState.rollbackFailed) {
          phase = _RestoreCommitPhase.swapping;
        }
        rethrow;
      }
      await _faultInjector.afterJournalSwapping();

      await _swapLiveState(
        staged: staged,
        liveDbPath: liveDbPath,
        liveManaged: liveManaged,
      );
      await _faultInjector.beforePostSwapValidation();

      await _faultInjector.beforeReopenProduction();
      await _database.reopenProduction();
      await _database.validateOpenProduction();
      await _database.validateRestoredData(requirePortableState: true);
      await _verifyLiveLibraryState(staged.manifest);
      await _verifyLiveContentAssets(staged.manifest);

      // B0 §14: authoritative in-memory invalidation/recomposition must
      // complete BEFORE COMMITTED can be published or success reported.
      await beforeCommitted?.call();

      journal = journal.copyWithState(RestoreJournalState.committed);
      await journalStore.write(journal);
      _staged = null;
      _stagedPackagePath = null;
      await _cleanupBestEffort(
        journalStore,
        stagingPath: staged.stagingPath,
        rollbackDbPath: rollbackDbPath,
        rollbackFilesPath: rollbackFilesPath,
      );
      return BackupRestoreSuccess(
        schemaVersion: staged.manifest.schemaVersion,
        fileCount: staged.manifest.managedFileCount,
      );
    } on BackupCrashSimulation {
      rethrow;
    } catch (_) {
      switch (phase) {
        case _RestoreCommitPhase.preJournal:
          await _cleanupPreJournalFailure(
            journalStore: journalStore,
            rollbackDbPath: rollbackDbPath,
            rollbackFilesPath: rollbackFilesPath,
          );
        case _RestoreCommitPhase.prepared:
          await _cleanupPreparedFailure(
            journalStore: journalStore,
            stagingPath: staged.stagingPath,
            rollbackDbPath: rollbackDbPath,
            rollbackFilesPath: rollbackFilesPath,
          );
          _staged = null;
          _stagedPackagePath = null;
        case _RestoreCommitPhase.swapping:
          // This stage is spent. Keep its files under journal ownership.
          _staged = null;
          _stagedPackagePath = null;
          await _rollbackFromJournalStore(
            journalStore: journalStore,
            liveDbPath: liveDbPath,
            liveManaged: liveManaged,
            rollbackDbPath: rollbackDbPath,
            rollbackFilesPath: rollbackFilesPath,
            stagingPath: staged.stagingPath,
          );
      }
      rethrow;
    }
  }

  Future<void> _copyLiveToRollback({
    required String liveDbPath,
    required Directory liveManaged,
    required String rollbackDbPath,
    required String rollbackFilesPath,
  }) async {
    await BackupFreeSpacePolicy.ensureAvailable(
      probe: _diskSpaceProbe,
      path: _restoreRoot.path,
      durableBytes: (await File(liveDbPath).exists()
              ? File(liveDbPath).lengthSync()
              : 0) +
          await _directorySize(liveManaged),
    );
    await Directory(rollbackDbPath).create(recursive: true);
    final rollbackDbFile = p.join(rollbackDbPath, 'shiroha_core_v1.db');
    await _faultInjector.beforeRollbackSnapshot();
    await _snapshots.createRawConsistentSnapshot(rollbackDbFile);
    await _database.validateRollbackDatabaseFile(rollbackDbFile);
    await _faultInjector.beforeRollbackManagedFileCopy();
    await Directory(rollbackFilesPath).create(recursive: true);
    await BackupFilesystem.copyDirectoryContents(
      source: liveManaged,
      target: Directory(rollbackFilesPath),
    );
    await _verifyDirectoryCopy(
      source: liveManaged,
      copy: Directory(rollbackFilesPath),
    );
  }

  Future<void> _ensureNoPendingJournal() async {
    final journal = await _journalStoreOrCreate.read();
    if (journal != null) {
      throw BackupException(journal.state == RestoreJournalState.rollbackFailed
          ? BackupFailure.rollbackFailed
          : BackupFailure.restoreBusy);
    }
  }

  Future<RestoreJournal?> _readJournalOrNull(
    BackupJournalStore journalStore,
  ) async {
    try {
      return await journalStore.read();
    } catch (_) {
      return null;
    }
  }

  Future<void> _cleanupPreJournalFailure({
    required BackupJournalStore journalStore,
    required String rollbackDbPath,
    required String rollbackFilesPath,
  }) async {
    await _deleteIfExists(Directory(rollbackDbPath));
    await _deleteIfExists(Directory(rollbackFilesPath));
    try {
      await journalStore.clear();
    } catch (_) {}
  }

  Future<void> _cleanupPreparedFailure({
    required BackupJournalStore journalStore,
    required String stagingPath,
    required String rollbackDbPath,
    required String rollbackFilesPath,
  }) async {
    await _deleteIfExists(Directory(stagingPath));
    await _deleteIfExists(Directory(rollbackDbPath));
    await _deleteIfExists(Directory(rollbackFilesPath));
    try {
      await journalStore.clear();
    } catch (_) {}
  }

  Future<void> _verifyLiveLibraryState(BackupManifest manifest) async {
    final rows = await _database.readOpenProductionLibraryFiles();
    final byId = <String, SnapshotLibraryFile>{
      for (final row in rows) row.fileId: row,
    };
    if (byId.length != manifest.managedFileCount) {
      throw const BackupException(BackupFailure.integrityMismatch);
    }
    for (final entry in manifest.managedFiles) {
      final row = byId[entry.fileId];
      if (row == null ||
          row.storageKey != entry.storageKey ||
          row.sizeBytes != entry.sizeBytes ||
          row.sha256 != entry.sha256) {
        throw const BackupException(BackupFailure.integrityMismatch);
      }
      final file = _managedFiles.resolveManagedFile(entry.storageKey);
      if (!await file.exists() ||
          file.lengthSync() != entry.sizeBytes ||
          BackupFilesystem.sha256File(file.path) != entry.sha256) {
        throw const BackupException(BackupFailure.integrityMismatch);
      }
    }
  }

  Future<void> _verifyLiveContentAssets(BackupManifest manifest) async {
    for (final entry in manifest.contentAssets) {
      final file = _managedFiles.resolveManagedFile(entry.storageKey);
      if (!await file.exists() ||
          file.lengthSync() != entry.sizeBytes ||
          BackupFilesystem.sha256File(file.path) != entry.sha256) {
        throw const BackupException(BackupFailure.integrityMismatch);
      }
      final store = _contentAssets;
      if (store != null &&
          store.readAssetBytes(
                sourceId: entry.sourceId,
                localAssetId: entry.localAssetId,
              ) ==
              null) {
        throw const BackupException(BackupFailure.integrityMismatch);
      }
    }
  }

  Future<void> _verifyDirectoryCopy({
    required Directory source,
    required Directory copy,
  }) async {
    if (!await source.exists()) {
      if (!await copy.exists()) return;
      final leftovers = await copy.list(recursive: true).length;
      if (leftovers != 0) {
        throw const BackupException(BackupFailure.integrityMismatch);
      }
      return;
    }
    final sourceFiles = <String>{};
    await for (final entity in source.list(recursive: true)) {
      if (entity is Link) {
        throw const BackupException(BackupFailure.unsafeArchivePath);
      }
      if (entity is! File) continue;
      final relative = p.relative(entity.path, from: source.path);
      sourceFiles.add(relative);
      final target = File(p.join(copy.path, relative));
      if (!await target.exists() ||
          await target.length() != await entity.length() ||
          BackupFilesystem.sha256File(target.path) !=
              BackupFilesystem.sha256File(entity.path)) {
        throw const BackupException(BackupFailure.integrityMismatch);
      }
    }
    final copyFiles = <String>{};
    if (await copy.exists()) {
      await for (final entity in copy.list(recursive: true)) {
        if (entity is File) {
          copyFiles.add(p.relative(entity.path, from: copy.path));
        }
      }
    }
    if (sourceFiles.length != copyFiles.length ||
        !sourceFiles.containsAll(copyFiles)) {
      throw const BackupException(BackupFailure.integrityMismatch);
    }
  }

  Future<void> _swapLiveState({
    required StagedRestore staged,
    required String liveDbPath,
    required Directory liveManaged,
  }) async {
    final dbDirectory = Directory(p.dirname(liveDbPath));
    await dbDirectory.create(recursive: true);
    await _database.closeProduction();

    await _deleteIfExists(File(liveDbPath));
    await _deleteIfExists(File('$liveDbPath-wal'));
    await _deleteIfExists(File('$liveDbPath-shm'));
    await File(staged.databasePath).copy(liveDbPath);
    await _faultInjector.afterLiveDbReplaced();

    await BackupFilesystem.deleteDirectoryContents(liveManaged);
    await _faultInjector.afterLiveFilesDeleted();
    for (final entry in staged.manifest.managedFiles) {
      final target = _managedFiles.resolveManagedFile(entry.storageKey);
      await BackupFilesystem.copyAndMeasure(
        sourcePath: p.join(staged.managedFilesPath, entry.fileId),
        targetPath: target.path,
      );
    }
    for (final entry in staged.manifest.contentAssets) {
      final target = _managedFiles.resolveManagedFile(entry.storageKey);
      await BackupFilesystem.copyAndMeasure(
        sourcePath: p.join(
          staged.contentAssetsPath,
          entry.sourceId,
          entry.localAssetId,
        ),
        targetPath: target.path,
      );
    }
    await _faultInjector.afterLiveFilesReplaced();
  }

  Future<void> _rollbackFromJournalStore({
    required BackupJournalStore journalStore,
    required String liveDbPath,
    required Directory liveManaged,
    required String rollbackDbPath,
    required String rollbackFilesPath,
    required String stagingPath,
  }) async {
    RestoreJournal? current;
    try {
      current = await journalStore.read();
      if (current == null) {
        throw const BackupException(BackupFailure.rollbackFailed);
      }
      final journal = current.copyWithState(RestoreJournalState.rollingBack);
      await journalStore.write(journal);
      await _database.closeProduction();
      await _faultInjector.beforeRollbackDbRestore();
      await BackupFilesystem.copyAndMeasure(
        sourcePath: p.join(rollbackDbPath, 'shiroha_core_v1.db'),
        targetPath: liveDbPath,
      );
      await _faultInjector.beforeRollbackFilesRestore();
      await BackupFilesystem.deleteDirectoryContents(liveManaged);
      await BackupFilesystem.copyDirectoryContents(
        source: Directory(rollbackFilesPath),
        target: liveManaged,
      );
      await _faultInjector.failRollbackPermanently();
      await _database.reopenProduction();
      await _database.validateOpenProduction();
      await journalStore
          .write(journal.copyWithState(RestoreJournalState.rolledBack));
      await _cleanupBestEffort(
        journalStore,
        stagingPath: stagingPath,
        rollbackDbPath: rollbackDbPath,
        rollbackFilesPath: rollbackFilesPath,
      );
    } on BackupCrashSimulation {
      rethrow;
    } catch (_) {
      try {
        if (current != null) {
          await journalStore.write(
            current.copyWithState(RestoreJournalState.rollbackFailed),
          );
        }
      } catch (_) {
        // Keep the last durable journal when the terminal write itself fails.
      }
      throw BackupException(BackupFailure.rollbackFailed, _diagnosticId());
    }
  }

  @override
  Future<BackupStartupRecovery> recoverStartupIfNeeded() async {
    final journalStore = _journalStoreOrCreate;
    final RestoreJournal journal;
    try {
      final value = await journalStore.read();
      if (value == null) {
        return BackupStartupRecovery(
          blocked: false,
          diagnosticId: _diagnosticId(),
        );
      }
      journal = value;
    } catch (error) {
      return BackupStartupRecovery(
        blocked: true,
        diagnosticId: error is BackupException
            ? error.diagnosticId ?? _diagnosticId()
            : _diagnosticId(),
        failure: error is BackupException
            ? error.failure
            : BackupFailure.journalInvalid,
        recoveredJournalState: RestoreJournalState.rollbackFailed,
      );
    }
    try {
      final liveDbPath = await _database.productionDatabasePath();
      final liveManaged = _managedFilesRoot;
      final rollbackDbPath = journalStore.resolveKey(journal.rollbackDbKey);
      final rollbackFilesPath =
          journalStore.resolveKey(journal.rollbackFilesKey);
      final stagingPath = journalStore.resolveKey(journal.stagingKey);
      switch (journal.state) {
        case RestoreJournalState.prepared:
          await _deleteIfExists(Directory(stagingPath));
          await _deleteIfExists(Directory(rollbackDbPath));
          await _deleteIfExists(Directory(rollbackFilesPath));
          await journalStore.clear();
          return BackupStartupRecovery(
            blocked: false,
            diagnosticId: _diagnosticId(),
            recoveredJournalState: RestoreJournalState.prepared,
          );
        case RestoreJournalState.swapping:
        case RestoreJournalState.rollingBack:
          await _restoreRollbackOnly(
            journal: journal,
            journalStore: journalStore,
            liveDbPath: liveDbPath,
            liveManaged: liveManaged,
            rollbackDbPath: rollbackDbPath,
            rollbackFilesPath: rollbackFilesPath,
            stagingPath: stagingPath,
          );
          return BackupStartupRecovery(
            blocked: false,
            diagnosticId: _diagnosticId(),
            recoveredJournalState: RestoreJournalState.rolledBack,
          );
        case RestoreJournalState.rolledBack:
          await _database.reopenProduction();
          await _database.validateOpenProduction();
          await _deleteIfExists(Directory(stagingPath));
          await _deleteIfExists(Directory(rollbackDbPath));
          await _deleteIfExists(Directory(rollbackFilesPath));
          await journalStore.clear();
          return BackupStartupRecovery(
            blocked: false,
            diagnosticId: _diagnosticId(),
            recoveredJournalState: RestoreJournalState.rolledBack,
          );
        case RestoreJournalState.committed:
          try {
            if (!await File(liveDbPath).exists()) {
              throw const BackupException(BackupFailure.databaseInvalid);
            }
            await _database.reopenProduction();
            await _database.validateOpenProduction();
            await _database.validateRestoredData(requirePortableState: false);
          } catch (_) {
            // Partial cleanup may have removed the verified database copy.
            final rollbackFile = p.join(rollbackDbPath, 'shiroha_core_v1.db');
            if (!await Directory(rollbackFilesPath).exists() ||
                !await File(rollbackFile).exists()) {
              throw const BackupException(BackupFailure.rollbackFailed);
            }
            await _database.validateRollbackDatabaseFile(rollbackFile);
            await _restoreRollbackOnly(
              journal: journal,
              journalStore: journalStore,
              liveDbPath: liveDbPath,
              liveManaged: liveManaged,
              rollbackDbPath: rollbackDbPath,
              rollbackFilesPath: rollbackFilesPath,
              stagingPath: stagingPath,
            );
            return BackupStartupRecovery(
              blocked: false,
              diagnosticId: _diagnosticId(),
              recoveredJournalState: RestoreJournalState.rolledBack,
            );
          }
          await _cleanupBestEffort(
            journalStore,
            stagingPath: stagingPath,
            rollbackDbPath: rollbackDbPath,
            rollbackFilesPath: rollbackFilesPath,
          );
          return BackupStartupRecovery(
            blocked: false,
            diagnosticId: _diagnosticId(),
            recoveredJournalState: RestoreJournalState.committed,
          );
        case RestoreJournalState.rollbackFailed:
          return BackupStartupRecovery(
            blocked: true,
            diagnosticId: _diagnosticId(),
            failure: BackupFailure.rollbackFailed,
            recoveredJournalState: RestoreJournalState.rollbackFailed,
          );
      }
    } on BackupCrashSimulation {
      rethrow;
    } catch (error) {
      if (journal.state != RestoreJournalState.prepared) {
        try {
          await journalStore.write(
            journal.copyWithState(RestoreJournalState.rollbackFailed),
          );
        } catch (_) {}
      }
      return BackupStartupRecovery(
        blocked: true,
        diagnosticId: error is BackupException
            ? error.diagnosticId ?? _diagnosticId()
            : _diagnosticId(),
        failure: error is BackupException
            ? error.failure
            : BackupFailure.rollbackFailed,
        recoveredJournalState: RestoreJournalState.rollbackFailed,
      );
    }
  }

  Future<void> _restoreRollbackOnly({
    required RestoreJournal journal,
    required BackupJournalStore journalStore,
    required String liveDbPath,
    required Directory liveManaged,
    required String rollbackDbPath,
    required String rollbackFilesPath,
    required String stagingPath,
  }) async {
    await journalStore.write(
      journal.copyWithState(RestoreJournalState.rollingBack),
    );
    await _database.closeProduction();
    await _faultInjector.beforeRollbackDbRestore();
    await BackupFilesystem.copyAndMeasure(
      sourcePath: p.join(rollbackDbPath, 'shiroha_core_v1.db'),
      targetPath: liveDbPath,
    );
    await _faultInjector.beforeRollbackFilesRestore();
    await BackupFilesystem.deleteDirectoryContents(liveManaged);
    await BackupFilesystem.copyDirectoryContents(
      source: Directory(rollbackFilesPath),
      target: liveManaged,
    );
    await _faultInjector.failRollbackPermanently();
    await _database.reopenProduction();
    await _database.validateOpenProduction();
    await journalStore
        .write(journal.copyWithState(RestoreJournalState.rolledBack));
    await _deleteIfExists(Directory(stagingPath));
    await _deleteIfExists(Directory(rollbackDbPath));
    await _deleteIfExists(Directory(rollbackFilesPath));
    await journalStore.clear();
  }

  Future<void> _cleanupBestEffort(
    BackupJournalStore journalStore, {
    required String stagingPath,
    required String rollbackDbPath,
    required String rollbackFilesPath,
  }) async {
    try {
      await _faultInjector.beforeCommittedCleanup();
      await _deleteIfExists(Directory(stagingPath));
      await _deleteIfExists(Directory(rollbackDbPath));
      await _deleteIfExists(Directory(rollbackFilesPath));
      await journalStore.clear();
    } catch (_) {
      // Contract: COMMITTED cleanup is best effort and never inverts success.
    }
  }

  Future<void> _verifyStagedLibraryFiles(StagedRestore staged) async {
    final rows = await _snapshots.readStagedLibraryFiles(staged.databasePath);
    final byId = <String, SnapshotLibraryFile>{
      for (final row in rows) row.fileId: row,
    };
    if (byId.length != staged.manifest.managedFileCount) {
      throw const BackupException(BackupFailure.integrityMismatch);
    }
    for (final entry in staged.manifest.managedFiles) {
      final row = byId[entry.fileId];
      if (row == null ||
          row.storageKey != entry.storageKey ||
          row.sizeBytes != entry.sizeBytes ||
          row.sha256 != entry.sha256) {
        throw const BackupException(BackupFailure.integrityMismatch);
      }
      final file = File(p.join(staged.managedFilesPath, entry.fileId));
      if (!await file.exists() ||
          file.lengthSync() != entry.sizeBytes ||
          BackupFilesystem.sha256File(file.path) != entry.sha256) {
        throw const BackupException(BackupFailure.integrityMismatch);
      }
    }
  }

  Future<void> _verifyStagedContentAssets(StagedRestore staged) async {
    final referenced = await _snapshots
        .readReferencedContentAssetIdentities(staged.databasePath);
    final manifestIdentities = <(String, String)>{
      for (final entry in staged.manifest.contentAssets)
        (entry.sourceId, entry.localAssetId),
    };
    if (referenced.length != manifestIdentities.length ||
        !referenced.containsAll(manifestIdentities)) {
      throw const BackupException(BackupFailure.integrityMismatch);
    }
    for (final entry in staged.manifest.contentAssets) {
      final file = File(
        p.join(staged.contentAssetsPath, entry.sourceId, entry.localAssetId),
      );
      if (!await file.exists() ||
          file.lengthSync() != entry.sizeBytes ||
          BackupFilesystem.sha256File(file.path) != entry.sha256) {
        throw const BackupException(BackupFailure.integrityMismatch);
      }
    }
  }

  Future<int> _directorySize(Directory root) async {
    if (!await root.exists()) return 0;
    var total = 0;
    await for (final entity in root.list(recursive: true)) {
      if (entity is File) {
        total += await entity.length();
      }
    }
    return total;
  }

  Future<void> _deleteKey(String key) =>
      _deleteIfExists(Directory(_journalStoreOrCreate.resolveKey(key)));

  static Future<void> _deleteIfExists(FileSystemEntity entity) async {
    if (await entity.exists()) {
      await entity.delete(recursive: true);
    }
  }

  String _relativeKey(String path) =>
      p.relative(path, from: _restoreRoot.path).replaceAll(r'\', '/');

  static String _diagnosticId() {
    final current = TraceContext.correlationId;
    if (current != null && TraceContext.isValidCorrelationId(current)) {
      return current;
    }
    return TraceContext.createCorrelationId();
  }
}
