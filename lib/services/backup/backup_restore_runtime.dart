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
import 'backup_preview_staging.dart';
import 'backup_profile_access.dart';
import 'backup_journal_store.dart';
import 'backup_rollback_files.dart';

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
  Future<void> beforeAbandonedPreviewEntryDelete() async {}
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
    bool admitLiveOnStartup = false,
    BackupDiskSpaceProbe diskSpaceProbe = const PlatformDiskSpaceProbe(),
    BackupFaultInjector faultInjector = const BackupFaultInjector(),
    String Function()? operationIdFactory,
  })  : _database = databaseAuthority,
        _snapshots = snapshotRepository,
        _managedFiles = managedFileStorage,
        _contentAssets = contentAssetStore,
        _restoreRoot = restoreRoot,
        _access = BackupProfileAccess(restoreRoot),
        _admitLiveOnStartup = admitLiveOnStartup,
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
  final BackupProfileAccess _access;
  final bool _admitLiveOnStartup;
  final Directory _managedFilesRoot;
  final BackupDiskSpaceProbe _diskSpaceProbe;
  final BackupFaultInjector _faultInjector;
  final String Function() _operationIdFactory;

  StagedRestore? _staged;
  BackupPreviewStaging? _previewOwner;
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
    final tempPackage = File(p.join(
      destination.parent.path,
      '${p.basename(destination.path)}.$operationId.tmp',
    ));
    final workspace = await Directory(
      p.join(_restoreRoot.path, 'export', operationId),
    ).create(recursive: true);
    File? supersededBackup;
    late final BackupExportSummary summary;
    (Object, StackTrace)? failure;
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
      final contentRecords = referencedAssetIdentities.isEmpty
          ? const <ContentAssetRecord>[]
          : await _contentAssets!
              .listAssets(identities: referencedAssetIdentities);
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
          requirePlainFile: true,
        );
        if (sourceBytes == null ||
            sourceBytes.isEmpty ||
            sourceBytes.length != record.sizeBytes) {
          throw const BackupException(BackupFailure.integrityMismatch);
        }
        final targetPath = p.join(
          workspace.path,
          'files',
          'content_assets',
          identity.$1,
          identity.$2,
        );
        final target = File(targetPath);
        await target.parent.create(recursive: true);
        await target.writeAsBytes(sourceBytes, flush: true);
        final measured = (
          sizeBytes: await target.length(),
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
        packagePath: tempPackage.path,
        manifestPath: manifestPath,
        databasePath: snapshotPath,
        files: copiedFiles,
      );
      await BackupArchiveIo.verifyPackage(
        packagePath: tempPackage.path,
        manifest: manifest,
      );

      if (await destination.exists()) {
        final previous = await destination.rename(p.join(
          destination.parent.path,
          '${p.basename(destination.path)}.$operationId.bak',
        ));
        try {
          await _faultInjector.beforeExportPublish();
          await tempPackage.rename(destination.path);
        } catch (_) {
          try {
            if (!await destination.exists() && await previous.exists()) {
              await previous.rename(destination.path);
            }
          } catch (_) {
            // The prior package remains recoverable at its sibling path.
          }
          rethrow;
        }
        supersededBackup = previous;
        try {
          await previous.delete();
        } catch (_) {
          // Retry an interrupted deletion during export cleanup.
        }
      } else {
        await _faultInjector.beforeExportPublish();
        await tempPackage.rename(destination.path);
      }

      summary = BackupExportSummary(
        fileName: p.basename(destinationPath),
        schemaVersion: snapshot.schemaVersion,
        fileCount: snapshot.files.length,
        databaseSizeBytes: manifest.database.sizeBytes,
        managedBytes: managedBytes,
      );
    } catch (error, stack) {
      failure = (error, stack);
    } finally {
      for (final entry in <FileSystemEntity>[
        workspace,
        tempPackage,
        if (supersededBackup != null) supersededBackup,
      ]) {
        try {
          await _deleteIfExists(entry);
        } catch (error, stack) {
          failure ??= (error, stack);
        }
      }
    }
    if (failure != null) Error.throwWithStackTrace(failure.$1, failure.$2);
    return summary;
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
    await _access.withJournal(_ensureNoPendingJournal);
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
    final stagingRoot =
        await BackupPreviewStaging.createDirectory(_restoreRoot, operationId);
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
      _previewOwner =
          await BackupPreviewStaging.hold(stagingRoot, staged.manifest);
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
  Future<void> cancelPreparedRestore() =>
      _access.withJournal(_cancelPreparedRestore);

  Future<void> _cancelPreparedRestore() async {
    final journal = await _journalStoreOrCreate.read();
    if (journal != null && journal.state != RestoreJournalState.prepared) {
      throw const BackupException(BackupFailure.restoreBusy);
    }
    final staged = _staged;
    _staged = null;
    _stagedPackagePath = null;
    if (staged != null) {
      var deleted = false;
      try {
        await _deleteIfExists(Directory(staged.stagingPath));
        deleted = true;
      } finally {
        await _releasePreviewOwner(forget: deleted);
      }
    }
    if (journal != null) {
      await _deleteKey(journal.stagingKey);
      await _deleteKey(journal.rollbackDbKey);
      await _deleteKey(journal.rollbackFilesKey);
      await _journalStoreOrCreate.clear();
    }
  }

  Future<void> _releasePreviewOwner({required bool forget}) async {
    await _previewOwner?.release(forget: forget);
    _previewOwner = null;
  }

  /// Simulates losing only the process's volatile preview and open descriptor.
  /// The next runtime sees the exact durable bytes left by a pre-commit exit.
  Future<void> simulatePreviewProcessExitForTesting() async {
    _staged = null;
    _stagedPackagePath = null;
    await _releasePreviewOwner(forget: false);
    _access.releaseLive();
  }

  @override
  Future<BackupRestoreSuccess> commitPreparedRestore({
    Future<void> Function()? beforeCommitted,
  }) =>
      _access.withJournal(() => _access
          .withExclusiveLive(() => _commitPreparedRestore(beforeCommitted)));

  Future<BackupRestoreSuccess> _commitPreparedRestore(
      Future<void> Function()? beforeCommitted) async {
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
    final rollbackDbKey = '$rollbackKey/db-with-digest';
    final rollbackFilesKey = '$rollbackKey/files';
    final rollbackDbPath = journalStore.resolveKey(rollbackDbKey);
    final rollbackFilesPath = journalStore.resolveKey(rollbackFilesKey);

    final liveDbPath = await _database.productionDatabasePath();
    final liveManaged = _managedFilesRoot;

    var phase = _RestoreCommitPhase.preJournal;
    try {
      await _copyLiveToRollback(
        operationId: operationId,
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
      await _releasePreviewOwner(forget: true);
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
    required String operationId,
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
    final inventory = await _inspectRollbackDatabase(rollbackDbFile,
        scratchDirectory: rollbackDbPath);
    await _faultInjector.beforeRollbackManagedFileCopy();
    final source =
        await BackupRollbackFiles.measure(liveManaged, allowMissingRoot: true);
    await Directory(rollbackFilesPath).create(recursive: true);
    await BackupFilesystem.copyDirectoryContents(
      source: liveManaged,
      target: Directory(rollbackFilesPath),
    );
    final copy =
        await BackupRollbackFiles.measure(Directory(rollbackFilesPath));
    copy.verifyInventory(inventory);
    final dbHash = BackupFilesystem.sha256File(rollbackDbFile);
    final dbKey = _relativeKey(rollbackDbPath);
    final filesKey = _relativeKey(rollbackFilesPath);
    final digest = source.digest(operationId, dbKey, filesKey, dbHash);
    if (copy.digest(operationId, dbKey, filesKey, dbHash) != digest) {
      throw const BackupException(BackupFailure.integrityMismatch);
    }
    await File(p.join(rollbackDbPath, 'rollback.sha256'))
        .writeAsString(digest, flush: true);
  }

  Future<RecoveryFileInventory> _inspectRollbackDatabase(String path,
      {required String scratchDirectory}) async {
    // The installed VACUUM INTO copy must be self-contained. A non-empty
    // sidecar can belong to a live writer; wait for a verifiable main file.
    for (final suffix in ['-wal', '-journal']) {
      try {
        if (await File('$path$suffix').length() > 0) {
          throw const BackupException(BackupFailure.storageUnavailable);
        }
      } on PathNotFoundException {
        continue;
      } on FileSystemException {
        throw const BackupException(BackupFailure.storageUnavailable);
      }
    }
    return _database.inspectRecoveryDatabase(path,
        scratchDirectory: scratchDirectory);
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
    final journal = await _readJournalOrNull(journalStore);
    if (journal == null) {
      throw BackupException(BackupFailure.rollbackFailed, _diagnosticId());
    }
    try {
      await _restoreRollbackOnly(
        journal: journal,
        journalStore: journalStore,
        liveDbPath: liveDbPath,
        liveManaged: liveManaged,
        rollbackDbPath: rollbackDbPath,
        rollbackFilesPath: rollbackFilesPath,
        stagingPath: stagingPath,
      );
    } on BackupException catch (error) {
      if (error.failure != BackupFailure.storageUnavailable) rethrow;
      // The in-process swap already failed. Keep business writes blocked
      // even when the original durable journal can be retried on restart.
      throw BackupException(BackupFailure.rollbackFailed, _diagnosticId());
    }
    await _cleanupBestEffort(journalStore,
        stagingPath: stagingPath,
        rollbackDbPath: rollbackDbPath,
        rollbackFilesPath: rollbackFilesPath);
  }

  @override
  Future<BackupStartupRecovery> recoverStartupIfNeeded() async {
    final store = _journalStoreOrCreate;
    try {
      final clean = await _access
          .withJournal(() => _checkReleasedPreviews(store), exclusive: false);
      if (clean != null) return clean;
      return await _access.withJournal(() async {
        // Another startup may have recovered, or consumed a clear marker,
        // between the shared probe and this exclusive journal acquisition.
        var journal = await store.read();
        if (journal == null) {
          final clean = await _checkReleasedPreviews(store);
          if (clean != null) return clean;
          journal = await store.read();
        }
        if (journal == null) {
          throw const BackupException(BackupFailure.journalInvalid);
        }
        final current = journal;
        final result = await _access
            .withExclusiveLive(() => _recoverJournal(store, current));
        if (!result.blocked && _admitLiveOnStartup) _access.admitLive();
        return result;
      });
    } on BackupCrashSimulation {
      rethrow;
    } catch (error) {
      return BackupStartupRecovery(
          blocked: true,
          diagnosticId: error is BackupException
              ? error.diagnosticId ?? _diagnosticId()
              : _diagnosticId(),
          failure: error is BackupException
              ? error.failure
              : BackupFailure.journalInvalid);
    }
  }

  Future<BackupStartupRecovery?> _checkReleasedPreviews(
      BackupJournalStore store) async {
    if (await store.hasDurableEvidence()) return null;
    BackupFailure? deferred;
    try {
      if (_staged == null) {
        await BackupPreviewStaging.reclaim(_restoreRoot,
            beforeDelete: _faultInjector.beforeAbandonedPreviewEntryDelete);
      }
    } catch (error) {
      deferred = error is BackupException &&
              error.failure == BackupFailure.journalInvalid
          ? BackupFailure.journalInvalid
          : BackupFailure.storageUnavailable;
    }
    // Re-establish journal authority after successful and deferred cleanup.
    if (await store.hasDurableEvidence()) return null;
    if (deferred == BackupFailure.journalInvalid) {
      throw const BackupException(BackupFailure.journalInvalid);
    }
    try {
      await store.requireAbsent();
    } on BackupException catch (error) {
      if (error.failure != BackupFailure.storageUnavailable) rethrow;
      deferred = error.failure;
    }
    // Production holds shared LIVE access from here through first database
    // open and normal use. The journal lock still excludes a publisher.
    if (_admitLiveOnStartup) _access.admitLive();
    return BackupStartupRecovery(
        blocked: false, diagnosticId: _diagnosticId(), failure: deferred);
  }

  Future<BackupStartupRecovery> _recoverJournal(
      BackupJournalStore journalStore, RestoreJournal journal) async {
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
          break;
        case RestoreJournalState.rolledBack:
          final inventory = await _database.inspectRecoveryDatabase(liveDbPath,
              scratchDirectory: stagingPath);
          (await BackupRollbackFiles.measure(liveManaged,
                  allowMissingRoot: true))
              .verifyInventory(inventory);
          await _database.reopenProduction();
          break;
        case RestoreJournalState.committed:
          try {
            await _database.inspectRecoveryDatabase(liveDbPath,
                scratchDirectory: stagingPath);
          } on BackupException catch (error) {
            if (error.failure == BackupFailure.databaseInvalid) break;
            rethrow;
          }
          // Reopen errors after a successful read-only inspection are retryable.
          await _database.reopenProduction();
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
      if (journal.state != RestoreJournalState.rolledBack) {
        await _restoreRollbackOnly(
          journal: journal,
          journalStore: journalStore,
          liveDbPath: liveDbPath,
          liveManaged: liveManaged,
          rollbackDbPath: rollbackDbPath,
          rollbackFilesPath: rollbackFilesPath,
          stagingPath: stagingPath,
        );
      }
      final cleaned = await _cleanupBestEffort(journalStore,
          stagingPath: stagingPath,
          rollbackDbPath: rollbackDbPath,
          rollbackFilesPath: rollbackFilesPath);
      return BackupStartupRecovery(
          blocked: !cleaned,
          diagnosticId: _diagnosticId(),
          failure: cleaned ? null : BackupFailure.storageUnavailable,
          recoveredJournalState: RestoreJournalState.rolledBack);
    } on BackupCrashSimulation {
      rethrow;
    } catch (error) {
      final failure = error is BackupException
          ? error.failure
          : BackupFailure.storageUnavailable;
      final recorded = await _readJournalOrNull(journalStore);
      return BackupStartupRecovery(
        blocked: true,
        diagnosticId: _diagnosticId(),
        failure: failure,
        recoveredJournalState: recorded?.state ?? journal.state,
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
    final rollbackFile = p.join(rollbackDbPath, 'shiroha_core_v1.db');
    var installing = false;
    try {
      final inventory = await _inspectRollbackDatabase(rollbackFile,
          scratchDirectory: stagingPath);
      final originals =
          await BackupRollbackFiles.measure(Directory(rollbackFilesPath));
      final dbHash = BackupFilesystem.sha256File(rollbackFile);
      final digest = originals.digest(journal.operationId,
          journal.rollbackDbKey, journal.rollbackFilesKey, dbHash);
      String? witness;
      try {
        final receipt = File(p.join(rollbackDbPath, 'rollback.sha256'));
        if (await receipt.length() != digest.length) {
          throw const BackupException(BackupFailure.integrityMismatch);
        }
        witness = String.fromCharCodes(await receipt.readAsBytes());
      } on PathNotFoundException {
        // Only the original private directory layout predates this receipt.
        // A missing receipt from a newer operation never downgrades its proof.
        if (journal.rollbackDbKey != 'rollback/${journal.operationId}/db' ||
            journal.rollbackFilesKey !=
                'rollback/${journal.operationId}/files') {
          throw const BackupException(BackupFailure.integrityMismatch);
        }
      }
      if (witness != null && witness != digest) {
        throw const BackupException(BackupFailure.integrityMismatch);
      }
      originals.verifyInventory(inventory, libraryOnly: witness == null);
      await journalStore
          .write(journal.copyWithState(RestoreJournalState.rollingBack));
      await _database.closeProduction();
      await _faultInjector.beforeRollbackDbRestore();
      installing = true;
      for (final suffix in ['-wal', '-shm', '-journal']) {
        await _deleteIfExists(File('$liveDbPath$suffix'));
      }
      final installed = await BackupFilesystem.copyAndMeasure(
          sourcePath: rollbackFile, targetPath: liveDbPath);
      if (installed.sha256 != dbHash) {
        throw const BackupException(BackupFailure.integrityMismatch);
      }
      await _faultInjector.beforeRollbackFilesRestore();
      await BackupFilesystem.deleteDirectoryContents(liveManaged);
      await BackupFilesystem.copyDirectoryContents(
          source: Directory(rollbackFilesPath), target: liveManaged);
      final restored = await BackupRollbackFiles.measure(liveManaged);
      if (restored.digest(journal.operationId, journal.rollbackDbKey,
              journal.rollbackFilesKey, installed.sha256) !=
          digest) {
        throw const BackupException(BackupFailure.integrityMismatch);
      }
      await _faultInjector.failRollbackPermanently();
      await _database.reopenProduction();
      await _database.validateOpenProduction();
      await journalStore
          .write(journal.copyWithState(RestoreJournalState.rolledBack));
    } on BackupCrashSimulation {
      rethrow;
    } catch (error) {
      if (installing) {
        // Atomic publication can succeed before removal of its backup
        // generation fails. The completed rollback already owns cleanup.
        final recorded = await _readJournalOrNull(journalStore);
        if (recorded?.operationId == journal.operationId &&
            recorded?.state == RestoreJournalState.rolledBack) {
          return;
        }
      }
      if (!installing &&
          !(error is BackupException &&
              (error.failure == BackupFailure.databaseInvalid ||
                  error.failure == BackupFailure.integrityMismatch))) {
        // No LIVE rollback write started. A later startup can inspect the
        // same inputs in COMMITTED, SWAPPING or ROLLING_BACK.
        throw const BackupException(BackupFailure.storageUnavailable);
      }
      try {
        await journalStore
            .write(journal.copyWithState(RestoreJournalState.rollbackFailed));
      } catch (_) {
        // Preserve the last durable generation if the terminal write fails.
      }
      throw BackupException(BackupFailure.rollbackFailed, _diagnosticId());
    }
  }

  Future<bool> _cleanupBestEffort(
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
      return true;
    } catch (_) {
      return false;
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
