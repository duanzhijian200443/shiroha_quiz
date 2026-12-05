import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

import '../../application/backup/backup_contracts.dart';
import '../../core/database/answer_completion_v28_schema.dart';
import '../../core/database/database_helper.dart';
import '../../core/database/training_content_v29_schema.dart';
import '../../core/database/study_activity_v30_schema.dart';
import '../../core/database/formal_practice_v40_schema.dart';
import '../../core/database/snapshot_receipt_v39_schema.dart';
import 'batch_practice_backup_validator.dart';
import 'backup_recovery_schema_inspection.dart';
import '../../core/database/practice_confirmation_v37_schema.dart';
import '../../core/database/import_task_v31_schema.dart';
import '../../core/database/generated_proposal_schema.dart';
import '../../core/database/external_authorization_schema.dart';
import '../../core/database/external_access_v35_schema.dart';
import 'generated_proposal_reader.dart';
import '../../domain/study_activity/study_activity_values.dart';
import '../../domain/backup/backup_failure.dart';
import '../../domain/backup/backup_manifest.dart';
import '../../domain/content/content_node.dart';
import '../../domain/content/rich_content.dart';
import '../../domain/question/question_draft_v2.dart';
import '../../domain/question/question_draft_v2_codec.dart';

/// B0 data authority for consistent SQLite snapshots and staged DB
/// validation/scrub. Raw SQL and sqflite imports are intentionally confined
/// to this repository (architecture boundary: data/repositories).
final class BackupSnapshotRepository {
  BackupSnapshotRepository({DatabaseHelper? databaseHelper})
      : _databaseHelper = databaseHelper ?? DatabaseHelper.instance;

  final DatabaseHelper _databaseHelper;

  Future<BackupSnapshot> createSanitizedSnapshot(
    String snapshotPath,
  ) async {
    await createRawConsistentSnapshot(snapshotPath);
    try {
      return await _sanitizeAndRead(snapshotPath);
    } catch (_) {
      await _deleteIfExists(snapshotPath);
      rethrow;
    }
  }

  /// Creates a transactionally consistent, unsanitized snapshot through
  /// SQLite `VACUUM INTO`. Used by export sanitization and by the restore
  /// rollback baseline; never a bare file copy of an open WAL database.
  Future<void> createRawConsistentSnapshot(String snapshotPath) async {
    final snapshot = File(snapshotPath);
    if (await snapshot.exists()) {
      throw const BackupException(BackupFailure.snapshotUnavailable);
    }
    await snapshot.parent.create(recursive: true);

    final db = await _databaseHelper.database;
    final quoted = snapshotPath.replaceAll("'", "''");
    try {
      await db.execute("VACUUM INTO '$quoted'");
    } catch (_) {
      throw const BackupException(BackupFailure.snapshotUnavailable);
    }
    if (!await snapshot.exists()) {
      throw const BackupException(BackupFailure.snapshotUnavailable);
    }
  }

  Future<BackupSnapshot> _sanitizeAndRead(String snapshotPath) async {
    final Database candidate;
    try {
      candidate = await databaseFactory.openDatabase(snapshotPath);
    } catch (_) {
      throw const BackupException(BackupFailure.databaseInvalid);
    }
    try {
      await candidate.execute('PRAGMA foreign_keys = ON');
      try {
        await candidate.transaction((txn) async {
          await validateStudyActivityV30Schema(txn);
          await interruptStudyActivitySessions(
              txn, StudyActivityEndReason.snapshotInterrupted);
        });
      } catch (_) {
        throw const BackupException(BackupFailure.databaseInvalid);
      }
      await _scrub(candidate);
      await validateScrubInvariantsOn(candidate);

      final versionRows = await candidate.rawQuery('PRAGMA user_version');
      final schemaVersion = versionRows.single['user_version'] as int;
      return BackupSnapshot(
        databasePath: snapshotPath,
        schemaVersion: schemaVersion,
        files: await _readLibraryFiles(candidate),
      );
    } finally {
      await candidate.close();
    }
  }

  Future<Set<(String, String)>> readReferencedContentAssetIdentities(
    String snapshotPath,
  ) async {
    final Database db;
    try {
      db = await databaseFactory.openDatabase(snapshotPath);
    } catch (_) {
      throw const BackupException(BackupFailure.databaseInvalid);
    }
    try {
      return await _readReferencedContentAssetIdentities(db);
    } finally {
      await db.close();
    }
  }

  Future<Set<(String, String)>> _readReferencedContentAssetIdentities(
    Database db,
  ) async {
    if (!await _tableExists(db, 'question_v2_payloads')) {
      return <(String, String)>{};
    }
    final identities = <(String, String)>{};
    void collectRow(Map<String, Object?> row) {
      final schemaVersion = row['payload_schema_version'];
      final payloadJson = row['payload_json'];
      if (schemaVersion != QuestionDraftV2Codec.schemaVersion) {
        throw const BackupException(BackupFailure.databaseInvalid);
      }
      if (payloadJson is! String || payloadJson.isEmpty) {
        throw const BackupException(BackupFailure.databaseInvalid);
      }
      try {
        final draft =
            const QuestionDraftV2Codec().decode(jsonDecode(payloadJson));
        final inventory = <(String, String)>{
          for (final asset in draft.assetRefs)
            (asset.sourceId, asset.localAssetId),
        };
        void collect(RichContent content) {
          for (final image in reachableImageNodes(content)) {
            final identity = (image.sourceId, image.localAssetId);
            if (!inventory.contains(identity)) {
              throw const BackupException(BackupFailure.databaseInvalid);
            }
            identities.add(identity);
          }
        }

        collect(draft.stem);
        for (final option in draft.options) {
          collect(option.content);
        }
        if (draft.answer case ContentAnswer(:final content)) {
          collect(content);
        }
        if (draft.explanation != null) {
          collect(draft.explanation!);
        }
      } on BackupException {
        rethrow;
      } catch (_) {
        throw const BackupException(BackupFailure.databaseInvalid);
      }
    }

    // Each caller owns an isolated copy. Seek on its non-null primary key so
    // each result holds at most one page of sidecar bodies.
    const pageSize = 64;
    Object? afterQuestionId;
    while (true) {
      final rows = await db.query(
        'question_v2_payloads',
        columns: const [
          'question_id',
          'payload_schema_version',
          'payload_json'
        ],
        where: afterQuestionId == null ? null : 'question_id > ?',
        whereArgs: afterQuestionId == null ? null : [afterQuestionId],
        orderBy: 'question_id',
        limit: pageSize,
      );
      for (final row in rows) {
        collectRow(row);
      }
      if (rows.length < pageSize) break;
      afterQuestionId = rows.last['question_id'] ??
          (throw const BackupException(BackupFailure.databaseInvalid));
    }
    return Set<(String, String)>.unmodifiable(identities);
  }

  Future<void> _scrub(Database db) async {
    // Validate before deleting: corrupt authority must not be hidden by scrub.
    try {
      await validateExternalAuthorizationSchema(db);
      await validateExternalAuthorizationData(db);
      await validateExternalAccessV35Schema(db);
      await validateSnapshotReceiptSchema(db);
    } catch (_) {
      throw const BackupException(BackupFailure.databaseInvalid);
    }
    await db.delete(externalAccessPreferencesTable);
    for (final table in externalAuthorizationTables.reversed) {
      await db.delete(table);
    }
    await db.execute("UPDATE ai_engines SET api_key = ''");
    await db.execute(
      'UPDATE ai_profiles SET text_api_key = NULL, vision_api_key = NULL',
    );

    await db.delete('parsed_artifacts');
    await db.delete('parsed_artifact_heads');

    await db.delete('retrieval_index_heads');
    await db.delete('retrieval_index_builds');
    await db.delete('retrieval_chunks');
    if (await _tableExists(db, 'questions_fts')) {
      await db.delete('questions_fts');
    }

    await db.delete(snapshotReceiptTable);
    await db.delete('import_tasks');
    await db.delete('content_asset_reclamation_observations');
    if (await _tableExists(db, 'app_settings')) {
      await db.delete(
        'app_settings',
        where: 'key = ?',
        whereArgs: <Object?>['app_theme'],
      );
      await db.delete(
        'app_settings',
        where: 'key = ?',
        whereArgs: <Object?>['app_appearance'],
      );
    }
  }

  /// Integrity and durable relationships that must also hold after normal use.
  Future<void> validateLiveInvariantsOn(Database db) async {
    try {
      await _validateDurableRelations(db);
    } on BackupException {
      rethrow;
    } catch (_) {
      throw const BackupException(BackupFailure.databaseInvalid);
    }
  }

  Future<void> _validateDurableRelations(Database db) async {
    final quick = await db.rawQuery('PRAGMA quick_check');
    if (quick.isEmpty || quick.single.values.single != 'ok') {
      throw const BackupException(BackupFailure.databaseInvalid);
    }
    final foreignKeyIssues = await db.rawQuery('PRAGMA foreign_key_check');
    if (foreignKeyIssues.isNotEmpty) {
      throw const BackupException(BackupFailure.databaseInvalid);
    }
    await _validateQuestionSetPortableData(db);
    try {
      await validateGeneratedProposalSchema(db);
      await validateGeneratedProposalData(db);
      await validateExternalAuthorizationSchema(db);
      await validateExternalAuthorizationData(db);
      await validateExternalAccessV35Schema(db);
      await validateSnapshotReceiptSchema(db);
      await validateTrainingContentV29Schema(db);
      await validatePracticeConfirmationSchema(db);
      await validatePracticeConfirmationData(db);
      await validateFormalPracticeSchema(db);
      await validateBatchPracticeData(db);
      await validateTrainingContentV29Data(db);
      await validateImportTaskV31Schema(db);
      await validateStudyActivityV30Schema(db);
      await validateStudyActivityV30Data(db);
    } on FormatException {
      // A persisted value was read successfully and rejected by its decoder.
      throw const BackupException(BackupFailure.databaseInvalid);
    }
  }

  /// A portable snapshot or a freshly installed copy has additional exclusions.
  Future<void> validateScrubInvariantsOn(Database db) async {
    await validateLiveInvariantsOn(db);
    if ((await db.query(studyActivitySessionsTable,
            where: "lifecycle_status IN ('active','paused')", limit: 1))
        .isNotEmpty) {
      throw const BackupException(BackupFailure.databaseInvalid);
    }
    final excludedTables = <String>[
      ...externalAuthorizationTables,
      externalAccessPreferencesTable,
      'parsed_artifacts',
      'parsed_artifact_heads',
      'retrieval_index_builds',
      'retrieval_index_heads',
      'retrieval_chunks',
      'retrieval_chunks_fts',
      snapshotReceiptTable,
      'import_tasks',
      'content_asset_reclamation_observations',
      'questions_fts',
    ];
    for (final table in excludedTables) {
      if (!await _tableExists(db, table)) continue;
      final count = Sqflite.firstIntValue(
            await db.rawQuery('SELECT COUNT(*) FROM $table'),
          ) ??
          0;
      if (count != 0) {
        throw const BackupException(BackupFailure.databaseInvalid);
      }
    }

    final engineKeys = Sqflite.firstIntValue(
          await db.rawQuery(
            "SELECT COUNT(*) FROM ai_engines WHERE api_key IS NOT NULL AND api_key <> ''",
          ),
        ) ??
        0;
    final profileKeys = Sqflite.firstIntValue(
          await db.rawQuery(
            "SELECT COUNT(*) FROM ai_profiles WHERE "
            "(text_api_key IS NOT NULL AND text_api_key <> '') OR "
            "(vision_api_key IS NOT NULL AND vision_api_key <> '')",
          ),
        ) ??
        0;
    if (engineKeys != 0 || profileKeys != 0) {
      throw const BackupException(BackupFailure.databaseInvalid);
    }
  }

  Future<void> _validateQuestionSetPortableData(Database db) async {
    final emptySets = await db.rawQuery('''
        SELECT 1 FROM $importedQuestionSetsTable AS s
        WHERE NOT EXISTS (
          SELECT 1 FROM $importedQuestionSetItemsTable AS i
          WHERE i.set_id = s.set_id
        )
        LIMIT 1
      ''');
    final invalidMembers = await db.rawQuery('''
        SELECT 1 FROM $importedQuestionSetItemsTable AS i
        LEFT JOIN $importedQuestionSetsTable AS s ON s.set_id = i.set_id
        LEFT JOIN questions AS q ON q.id = i.question_storage_id
        WHERE s.set_id IS NULL OR q.id IS NULL
          OR s.bank_name IS NOT q.bank_name
        LIMIT 1
      ''');
    final duplicateQuestions = await db.rawQuery('''
        SELECT 1 FROM $importedQuestionSetItemsTable
        GROUP BY question_storage_id HAVING COUNT(*) > 1
        LIMIT 1
      ''');
    final duplicatePositions = await db.rawQuery('''
        SELECT 1 FROM $importedQuestionSetItemsTable
        GROUP BY set_id, position HAVING COUNT(*) > 1
        LIMIT 1
      ''');
    if (emptySets.isNotEmpty ||
        invalidMembers.isNotEmpty ||
        duplicateQuestions.isNotEmpty ||
        duplicatePositions.isNotEmpty) {
      throw const BackupException(BackupFailure.databaseInvalid);
    }
  }

  Future<bool> _tableExists(Database db, String table) async {
    final rows = await db.rawQuery(
      'SELECT COUNT(*) AS count FROM sqlite_master WHERE type = ? AND name = ?',
      <Object?>['table', table],
    );
    return (rows.single['count'] as int) > 0;
  }

  Future<void> openRollbackAndValidateSchema(
      String rollbackDatabasePath) async {
    await inspectRecoveryDatabase(rollbackDatabasePath,
        scratchDirectory: p.dirname(rollbackDatabasePath));
  }

  /// Read the original with no creation, migration or onOpen callbacks.
  /// The full schema authority uses write probes, so run it on a consistent
  /// SQLite snapshot. VACUUM INTO includes committed WAL frames.
  Future<RecoveryFileInventory> inspectRecoveryDatabase(String path,
      {required String scratchDirectory}) async {
    Directory? workspace;
    try {
      try {
        if (await File(path).length() == 0) {
          throw const BackupException(BackupFailure.databaseInvalid);
        }
      } on PathNotFoundException {
        throw const BackupException(BackupFailure.databaseInvalid);
      }
      await Directory(scratchDirectory).create(recursive: true);
      workspace = await Directory(scratchDirectory).createTemp('inspect-');
      final snapshot = p.join(workspace.path, 'snapshot.db');
      final original = await databaseFactory.openDatabase(path,
          options: OpenDatabaseOptions(readOnly: true, singleInstance: false));
      final int version;
      try {
        version = await _existingSchemaVersion(original);
        final quick = await original.rawQuery('PRAGMA quick_check');
        if (quick.length != 1 || quick.single.values.single != 'ok') {
          throw const BackupException(BackupFailure.databaseInvalid);
        }
        if ((await original.rawQuery('PRAGMA foreign_key_check')).isNotEmpty) {
          throw const BackupException(BackupFailure.databaseInvalid);
        }
        // This statement reads the original and writes only the destination.
        await original.execute('VACUUM INTO ?', [snapshot]);
      } finally {
        await original.close();
      }
      final copy = version == DatabaseHelper.databaseVersion
          ? await databaseFactory.openDatabase(snapshot,
              options: OpenDatabaseOptions(singleInstance: false))
          : await _databaseHelper.openPathForStagedMigration(snapshot);
      try {
        await copy.execute('PRAGMA foreign_keys = ON');
        return await BackupRecoverySchemaInspection(copy).inspect((db) async {
          await DatabaseHelper.validateStagedBackupSchema(db);
          await _validateDurableRelations(db);
          return (
            libraryFiles: await _readLibraryFiles(db),
            contentAssets: await _readReferencedContentAssetIdentities(db),
            hasLocalAssetRoots: (await db.rawQuery(
              'SELECT 1 FROM import_tasks UNION ALL SELECT 1 FROM parsed_artifacts LIMIT 1',
            ))
                .isNotEmpty,
          );
        });
      } finally {
        await copy.close();
      }
    } on BackupException {
      rethrow;
    } on FormatException {
      // A persisted value was read successfully and rejected by its decoder.
      throw const BackupException(BackupFailure.databaseInvalid);
    } on DatabaseException catch (error) {
      // SQLite extended result codes retain the primary code in the low byte.
      final code = (error.getResultCode() ?? 0) & 0xff;
      if (code == 11 || code == 26) {
        // SQLITE_CORRUPT, SQLITE_NOTADB
        throw const BackupException(BackupFailure.databaseInvalid);
      }
      throw const BackupException(BackupFailure.storageUnavailable);
    } catch (_) {
      // An opaque schema probe, I/O or platform failure cannot authorize an overwrite.
      throw const BackupException(BackupFailure.storageUnavailable);
    } finally {
      await workspace?.delete(recursive: true);
    }
  }

  Future<int> _existingSchemaVersion(Database db) async {
    final version = await db.getVersion();
    if (version == 0) {
      throw const BackupException(BackupFailure.databaseInvalid);
    }
    if (version > DatabaseHelper.databaseVersion || version < 10) {
      throw const BackupException(BackupFailure.unsupportedSchemaVersion);
    }
    if (!await _tableExists(db, 'questions')) {
      throw const BackupException(BackupFailure.databaseInvalid);
    }
    return version;
  }

  Future<void> verifyExistingIdentity(String path) async {
    final existing = await databaseFactory.openDatabase(path,
        options: OpenDatabaseOptions(readOnly: true, singleInstance: false));
    try {
      await _existingSchemaVersion(existing);
    } finally {
      await existing.close();
    }
  }

  Future<void> openStagedAndValidate(String databasePath) async {
    if (await File(databasePath).exists() == false) {
      throw const BackupException(BackupFailure.databaseInvalid);
    }
    final Database migrated;
    try {
      await verifyExistingIdentity(databasePath);
      migrated = await _databaseHelper.openPathForStagedMigration(
        databasePath,
      );
    } on BackupException {
      rethrow;
    } catch (_) {
      throw const BackupException(BackupFailure.databaseInvalid);
    }
    try {
      final versionRows = await migrated.rawQuery('PRAGMA user_version');
      final version = versionRows.single['user_version'] as int;
      if (version > DatabaseHelper.databaseVersion) {
        throw const BackupException(BackupFailure.unsupportedSchemaVersion);
      }
      await DatabaseHelper.validateStagedBackupSchema(migrated);
      await validateScrubInvariantsOn(migrated);
    } on BackupException {
      rethrow;
    } catch (_) {
      throw const BackupException(BackupFailure.databaseInvalid);
    } finally {
      await migrated.close();
    }
  }

  Future<List<SnapshotLibraryFile>> readStagedLibraryFiles(
    String stagedDatabasePath,
  ) async {
    final Database db;
    try {
      db = await databaseFactory.openDatabase(stagedDatabasePath);
    } catch (_) {
      throw const BackupException(BackupFailure.databaseInvalid);
    }
    try {
      return await _readLibraryFiles(db);
    } finally {
      await db.close();
    }
  }

  Future<List<SnapshotLibraryFile>> _readLibraryFiles(Database db) async {
    final rows = await db.query('library_files', orderBy: 'file_id');
    return [
      for (final row in rows)
        SnapshotLibraryFile(
          fileId: row['file_id']! as String,
          storageKey: row['storage_key']! as String,
          sizeBytes: row['size_bytes']! as int,
          sha256: row['sha256']! as String,
        ),
    ];
  }

  Future<void> discardSnapshot(String snapshotPath) async {
    await _deleteIfExists(snapshotPath);
  }

  static Future<void> _deleteIfExists(String path) async {
    final file = File(path);
    if (await file.exists()) {
      await file.delete();
    }
  }

  static String nextSnapshotPath(String workspaceRoot) =>
      p.join(workspaceRoot, 'database', 'shiroha.db');
}
