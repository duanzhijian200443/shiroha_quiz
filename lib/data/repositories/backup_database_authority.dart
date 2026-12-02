import '../../application/backup/backup_contracts.dart';
import '../../core/database/database_helper.dart';
import '../../domain/backup/backup_failure.dart';
import '../../domain/backup/backup_manifest.dart';
import 'backup_snapshot_repository.dart';

final class SqliteBackupDatabaseAuthority implements BackupDatabaseAuthority {
  SqliteBackupDatabaseAuthority({
    DatabaseHelper? databaseHelper,
    BackupSnapshotRepository? snapshotRepository,
    Future<void> Function()? beforeClose,
  })  : _databaseHelper = databaseHelper ?? DatabaseHelper.instance,
        _beforeClose = beforeClose,
        _snapshots = snapshotRepository ??
            BackupSnapshotRepository(databaseHelper: databaseHelper);

  final DatabaseHelper _databaseHelper;
  final BackupSnapshotRepository _snapshots;
  final Future<void> Function()? _beforeClose;

  @override
  Future<String> productionDatabasePath() =>
      _databaseHelper.getProductionDatabasePath();

  @override
  Future<void> closeProduction() async {
    await _beforeClose?.call();
    await _databaseHelper.close();
  }

  @override
  Future<void> reopenProduction() async {
    try {
      await _snapshots.verifyExistingIdentity(await productionDatabasePath());
      await _databaseHelper.database;
    } on BackupException {
      rethrow;
    } catch (_) {
      throw const BackupException(BackupFailure.storageUnavailable);
    }
  }

  @override
  Future<void> validateDatabaseFile(String path) =>
      _snapshots.openStagedAndValidate(path);

  @override
  Future<RecoveryFileInventory> inspectRecoveryDatabase(String path,
          {required String scratchDirectory}) =>
      _snapshots.inspectRecoveryDatabase(path,
          scratchDirectory: scratchDirectory);

  @override
  Future<void> validateOpenProduction() async {
    final db = await _databaseHelper.database;
    await DatabaseHelper.validateStagedBackupSchema(db);
  }

  @override
  Future<void> validateRestoredData(
      {required bool requirePortableState}) async {
    final db = await _databaseHelper.database;
    if (requirePortableState) {
      await _snapshots.validateScrubInvariantsOn(db);
    } else {
      await _snapshots.validateLiveInvariantsOn(db);
    }
  }

  @override
  Future<List<SnapshotLibraryFile>> readOpenProductionLibraryFiles() async {
    final db = await _databaseHelper.database;
    final rows = await db.query('library_files', orderBy: 'file_id');
    return <SnapshotLibraryFile>[
      for (final row in rows)
        SnapshotLibraryFile(
          fileId: row['file_id']! as String,
          storageKey: row['storage_key']! as String,
          sizeBytes: row['size_bytes']! as int,
          sha256: row['sha256']! as String,
        ),
    ];
  }
}
