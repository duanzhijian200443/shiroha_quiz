import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:shiroha_quiz/application/backup/backup_contracts.dart';
import 'package:shiroha_quiz/application/backup/backup_restore_coordinator.dart';
import 'package:shiroha_quiz/application/backup/backup_restore_gate.dart';
import 'package:shiroha_quiz/application/projects/project_service.dart';
import 'package:shiroha_quiz/application/retrieval/retrieval_service.dart';
import 'package:shiroha_quiz/application/retrieval/semantic_embedding.dart';
import 'package:shiroha_quiz/application/retrieval/semantic_request.dart';
import 'package:shiroha_quiz/core/database/database_helper.dart';
import 'package:shiroha_quiz/core/database/study_activity_v30_schema.dart';
import 'package:shiroha_quiz/core/observability/log_writer.dart';
import 'package:shiroha_quiz/core/observability/trace_context.dart';
import 'package:shiroha_quiz/data/repositories/backup_database_authority.dart';
import 'package:shiroha_quiz/data/repositories/backup_recovery_schema_inspection.dart';
import 'package:shiroha_quiz/data/repositories/backup_snapshot_repository.dart';
import 'package:shiroha_quiz/data/repositories/import_task_repository.dart';
import 'package:shiroha_quiz/data/repositories/library_file_repository.dart';
import 'package:shiroha_quiz/data/repositories/parsed_artifact_repository.dart';
import 'package:shiroha_quiz/data/repositories/project_repository.dart';
import 'package:shiroha_quiz/data/repositories/question_repository.dart';
import 'package:shiroha_quiz/data/repositories/retrieval_index_repository.dart';
import 'package:shiroha_quiz/domain/backup/backup_failure.dart';
import 'package:shiroha_quiz/domain/backup/backup_manifest.dart';
import 'package:shiroha_quiz/domain/backup/backup_values.dart';
import 'package:shiroha_quiz/domain/backup/restore_journal.dart';
import 'package:shiroha_quiz/services/backup/backup_disk_space.dart';
import 'package:shiroha_quiz/services/backup/backup_archive_io.dart';
import 'package:shiroha_quiz/services/backup/backup_filesystem.dart';
import 'package:shiroha_quiz/services/backup/backup_journal_store.dart';
import 'package:shiroha_quiz/services/backup/backup_preview_staging.dart';
import 'package:shiroha_quiz/services/backup/backup_native_files.dart';
import 'package:shiroha_quiz/services/backup/backup_restore_runtime.dart';
import 'package:shiroha_quiz/services/file_library/managed_artifact_storage_adapter.dart';
import 'package:shiroha_quiz/services/file_library/managed_file_storage_adapter.dart';
import 'package:shiroha_quiz/services/import_review/local_snapshot_import_service.dart';
import 'package:shiroha_quiz/services/parsed_artifacts/deterministic_parsed_artifact_generation_adapter.dart';
import 'package:shiroha_quiz/services/parsed_artifacts/parsed_artifact_lifecycle_service.dart';
import 'package:shiroha_quiz/services/retrieval/deterministic_source_chunker.dart';
import 'package:shiroha_quiz/services/retrieval/parsed_artifact_retrieval_source.dart';
import 'package:shiroha_quiz/services/task_manager.dart';
import '../services/import_pipeline/local_question_snapshot_fixture.dart'
    as fixture;

final class _InfiniteDisk implements BackupDiskSpaceProbe {
  const _InfiniteDisk();
  @override
  Future<int?> availableBytes(String path) async => 1 << 40;
}

final class _CommitFreeSpaceFailure implements BackupDiskSpaceProbe {
  int calls = 0;

  @override
  Future<int?> availableBytes(String path) async {
    calls++;
    return calls == 1 ? 1 << 40 : 0;
  }
}

final class _Faults extends BackupFaultInjector {
  _Faults({
    this.onPrepared,
    this.onDbReplaced,
    this.onFilesReplaced,
    this.onBeforeRollbackDb,
    this.onBeforeRollbackFiles,
    this.onBeforeRollbackSnapshot,
    this.onBeforeRollbackManagedFileCopy,
    this.onBeforePreparedJournalWrite,
    this.onPermanentRollbackFailure,
    this.onBeforeCleanup,
    this.onBeforePreviewDelete,
    this.onBeforePostSwapValidation,
  });

  Future<void> Function()? onPrepared;
  Future<void> Function()? onDbReplaced;
  Future<void> Function()? onFilesReplaced;
  Future<void> Function()? onBeforeRollbackDb;
  Future<void> Function()? onBeforeRollbackFiles;
  Future<void> Function()? onBeforeRollbackSnapshot;
  Future<void> Function()? onBeforeRollbackManagedFileCopy;
  Future<void> Function()? onBeforePreparedJournalWrite;
  Future<void> Function()? onPermanentRollbackFailure;
  Future<void> Function()? onBeforeCleanup;
  Future<void> Function()? onBeforePreviewDelete;
  Future<void> Function()? onBeforePostSwapValidation;

  @override
  Future<void> afterJournalPrepared() => onPrepared?.call() ?? Future.value();
  @override
  Future<void> afterLiveDbReplaced() => onDbReplaced?.call() ?? Future.value();
  @override
  Future<void> afterLiveFilesReplaced() =>
      onFilesReplaced?.call() ?? Future.value();
  @override
  Future<void> beforeRollbackDbRestore() =>
      onBeforeRollbackDb?.call() ?? Future.value();
  @override
  Future<void> beforeRollbackFilesRestore() =>
      onBeforeRollbackFiles?.call() ?? Future.value();
  @override
  Future<void> beforeRollbackSnapshot() =>
      onBeforeRollbackSnapshot?.call() ?? Future.value();
  @override
  Future<void> beforeRollbackManagedFileCopy() =>
      onBeforeRollbackManagedFileCopy?.call() ?? Future.value();
  @override
  Future<void> beforePreparedJournalWrite() =>
      onBeforePreparedJournalWrite?.call() ?? Future.value();
  @override
  Future<void> failRollbackPermanently() =>
      onPermanentRollbackFailure?.call() ?? Future.value();
  @override
  Future<void> beforeCommittedCleanup() =>
      onBeforeCleanup?.call() ?? Future.value();
  @override
  Future<void> beforeAbandonedPreviewEntryDelete() =>
      onBeforePreviewDelete?.call() ?? Future.value();
  @override
  Future<void> beforePostSwapValidation() =>
      onBeforePostSwapValidation?.call() ?? Future.value();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory temp;
  late Directory dbDir;
  late Directory managedRoot;
  late Directory restoreRoot;
  late ManagedFileStorageAdapter storage;
  late DatabaseHelper helper;
  late BackupSnapshotRepository snapshots;
  late String sourceHash;

  BackupRestoreRuntime runtime({
    BackupFaultInjector faults = const BackupFaultInjector(),
    BackupDiskSpaceProbe diskSpaceProbe = const _InfiniteDisk(),
    Directory? environmentRestoreRoot,
    bool admitLive = false,
  }) {
    return BackupRestoreRuntime(
      databaseAuthority: SqliteBackupDatabaseAuthority(
        databaseHelper: helper,
        snapshotRepository: snapshots,
      ),
      snapshotRepository: snapshots,
      managedFileStorage: storage,
      restoreRoot: environmentRestoreRoot ?? restoreRoot,
      admitLiveOnStartup: admitLive,
      managedFilesRoot: managedRoot,
      diskSpaceProbe: diskSpaceProbe,
      faultInjector: faults,
    );
  }

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('b0_restore_');
    dbDir = Directory(p.join(temp.path, 'db'))..createSync(recursive: true);
    managedRoot = Directory(p.join(temp.path, 'managed'))
      ..createSync(recursive: true);
    restoreRoot = Directory(p.join(temp.path, 'restore'))
      ..createSync(recursive: true);
    await databaseFactory.setDatabasesPath(dbDir.path);
    DatabaseHelper.configureRuntimeProfile(
      DatabaseRuntimeProfile.explicitFile,
      databasePath: dbDir.path,
    );
    storage = ManagedFileStorageAdapter(managedRoot: managedRoot);
    helper = DatabaseHelper.instance;
    snapshots = BackupSnapshotRepository(databaseHelper: helper);
    final source = File(p.join(temp.path, 'source.txt'));
    final bytes = 'original-bytes'.codeUnits;
    await source.writeAsBytes(bytes, flush: true);
    await storage.copyIntoManagedStorage(
      externalPath: source.path,
      storageKey: 'library/file-1',
    );
    sourceHash = BackupFilesystem.sha256File(
      storage.resolveManagedFile('library/file-1').path,
    );

    final db = await helper.database;
    await db.insert('questions', <String, Object?>{
      'id': 'q-1',
      'type': 0,
      'content': 'question sentinel',
      'options': '[]',
      'standard_answer': 'answer',
      'explanation': null,
      'raw_explanation': null,
      'created_at': 1,
      'bank_name': '默认题库',
    });
    await db.insert('review_states', <String, Object?>{
      'id': 1,
      'question_id': 'q-1',
      'state': 2,
      'next_review_time': 99,
      'lapses': 1,
      'difficulty': 5.0,
      'stability': 1.0,
      'reps': 3,
      'last_lapse_time': 1,
      'last_review_time': 1,
    });
    await db.insert('library_files', <String, Object?>{
      'file_id': 'file-1',
      'display_name': 'secret-filename.txt',
      'mime_type': 'text/plain',
      'size_bytes': bytes.length,
      'sha256': sourceHash,
      'storage_key': 'library/file-1',
      'created_at': 1,
    });
    await db.insert('ai_engines', <String, Object?>{
      'id': 'engine-1',
      'engine_type': 'text',
      'name': 'engine',
      'api_key': 'SECRET_API_KEY_SENTINEL',
      'base_url': 'https://example.invalid',
      'model_name': 'm',
      'temperature': 0.7,
      'reasoning_effort': '',
      'is_active': 0,
    });
  });

  tearDown(() async {
    BackupRestoreMutationGate.resetForTesting();
    await DatabaseHelper.resetRuntimeProfileForTesting();
    if (await temp.exists()) {
      await temp.delete(recursive: true);
    }
  });

  Future<String> exportPackage() async {
    final package = p.join(temp.path, 'package.shiroha');
    await runtime().exportTo(package);
    return package;
  }

  Future<void> mutateLive() async {
    final db = await helper.database;
    await db.delete('questions', where: 'id = ?', whereArgs: <Object?>['q-1']);
    await storage
        .resolveManagedFile('library/file-1')
        .writeAsBytes('mutated'.codeUnits, flush: true);
    final file = storage.resolveManagedFile('library/file-1');
    await db.update(
        'library_files',
        {
          'size_bytes': await file.length(),
          'sha256': BackupFilesystem.sha256File(file.path),
        },
        where: 'file_id = ?',
        whereArgs: ['file-1']);
  }

  Future<void> expectLiveMutated() async {
    final db = await helper.database;
    expect((await db.query('questions')), isEmpty);
    expect(
      storage.resolveManagedFile('library/file-1').readAsBytesSync(),
      'mutated'.codeUnits,
    );
  }

  Future<void> expectLiveRestored() async {
    final db = await helper.database;
    expect((await db.query('questions')).single['id'], 'q-1');
    expect(
      storage.resolveManagedFile('library/file-1').readAsBytesSync(),
      'original-bytes'.codeUnits,
    );
  }

  Future<BackupJournalStore> retainedCommit(
      {Future<void> Function()? beforeRestore}) async {
    final package = await exportPackage();
    Future<void> addQuestion(String id) async {
      final db = await helper.database;
      await db.insert(
          'questions', {...(await db.query('questions')).single, 'id': id});
    }

    await addQuestion('before-restore-only');
    await beforeRestore?.call();
    final committing = runtime(
        faults: _Faults(
            onBeforeCleanup: () async =>
                throw const FileSystemException('cleanup')));
    await committing.prepareRestore(package);
    await committing.commitPreparedRestore();
    await addQuestion('after-restore-only');
    await helper.close();
    final store = BackupJournalStore(keyRoot: restoreRoot);
    expect((await store.read())!.state, RestoreJournalState.committed);
    return store;
  }

  Future<void> corruptLivePreference() async {
    await (await helper.database).insert(
        'app_settings', {'key': 'practice_mode_v1', 'value': 'corrupt'});
    await helper.close();
  }

  Future<List<Object?>> questionIds() async =>
      (await (await helper.database).query('questions', orderBy: 'id'))
          .map((q) => q['id'])
          .toList();

  test('PREPARED rejects an inconsistent original before touching LIVE',
      () async {
    final package = await exportPackage();
    final db = await helper.database;
    await db.insert('questions',
        {...(await db.query('questions')).single, 'id': 'old-only'});
    final live = storage.resolveManagedFile('library/file-1');
    final wrong = List.filled(await live.length(), 42);
    await live.writeAsBytes(wrong, flush: true);
    var prepared = false;
    var swapped = false;
    final coordinator = BackupRestoreCoordinator(
        operations: runtime(
            faults: _Faults(
      onPrepared: () async {
        prepared = true;
      },
      onDbReplaced: () async {
        swapped = true;
        throw const FileSystemException('swap');
      },
    )));
    await coordinator.prepareRestore(package);
    final dbPath = await helper.getProductionDatabasePath();
    final before = BackupFilesystem.sha256File(dbPath);
    await expectLater(
        coordinator.commitPreparedRestore(),
        throwsA(isA<BackupException>().having((e) => e.failure,
            'unusable rollback', BackupFailure.integrityMismatch)));
    expect(prepared, isFalse);
    expect(swapped, isFalse);
    expect(await BackupJournalStore(keyRoot: restoreRoot).read(), isNull);
    expect(BackupFilesystem.sha256File(dbPath), before);
    expect(await questionIds(), ['old-only', 'q-1']);
    expect(await live.readAsBytes(), wrong);
    expect(BackupRestoreMutationGate.instance.isMaintenance, isFalse);
    await coordinator.cancelPreparedRestore();
  });

  for (final (table, column) in [
    ('library_files', 'display_name'),
    ('study_activity_sessions', 'started_at_utc_ms'),
    ('question_v2_payloads', 'payload_json'),
  ]) {
    test('COMMITTED recovers a confirmed current-schema mismatch in $table',
        () async {
      final store = await retainedCommit();
      await (await helper.database).execute(
          'ALTER TABLE $table RENAME COLUMN $column TO unexpected_column');
      await helper.close();
      final result = await runtime().recoverStartupIfNeeded();
      expect(result.blocked, isFalse);
      expect(result.recoveredJournalState, RestoreJournalState.rolledBack);
      expect(await questionIds(), ['before-restore-only', 'q-1']);
      final columns =
          await (await helper.database).rawQuery('PRAGMA table_info($table)');
      expect(columns.map((row) => row['name']), contains(column));
      expect(await store.read(), isNull);
    });
  }

  test('COMMITTED retains LIVE after an inconclusive write probe', () async {
    final store = await retainedCommit();
    final owner = (await store.read())!;
    final db = await helper.database;
    await db
        .execute("""CREATE TRIGGER block_inspection BEFORE INSERT ON questions
      WHEN NEW.id LIKE 'r6b_v15_probe_parent_%'
      BEGIN SELECT RAISE(ABORT, 'probe unavailable'); END""");
    await helper.close();
    final result = await runtime().recoverStartupIfNeeded();
    expect(result.blocked, isTrue);
    expect(result.failure, BackupFailure.storageUnavailable);
    expect((await store.read())!.encode(), owner.encode());
    final raw = await databaseFactory.openDatabase(
        await helper.getProductionDatabasePath(),
        options: OpenDatabaseOptions(singleInstance: false));
    try {
      expect(
          await raw.query('questions',
              where: 'id=?', whereArgs: ['after-restore-only']),
          hasLength(1));
      await raw.execute('DROP TRIGGER block_inspection');
    } finally {
      await raw.close();
    }
    expect((await runtime().recoverStartupIfNeeded()).blocked, isFalse);
    expect(await questionIds(), ['after-restore-only', 'q-1']);
    expect(await store.read(), isNull);
  });

  test('a schema owner that redacts SQLITE_BUSY cannot authorize replacement',
      () async {
    final path = await helper.getProductionDatabasePath();
    await helper.close();
    final reader = await databaseFactory.openDatabase(path,
        options: OpenDatabaseOptions(singleInstance: false));
    final locker = await databaseFactory.openDatabase(path,
        options: OpenDatabaseOptions(singleInstance: false));
    try {
      await locker.rawQuery('PRAGMA journal_mode=DELETE');
      await locker.execute('BEGIN EXCLUSIVE');
      try {
        await expectLater(validateStudyActivityV30Schema(reader),
            throwsA(isA<StudyActivitySchemaException>()));
        await expectLater(
            BackupRecoverySchemaInspection(reader)
                .inspect(validateStudyActivityV30Schema),
            throwsA(isA<BackupException>().having((e) => e.failure,
                'read unavailable', BackupFailure.storageUnavailable)));
      } finally {
        await locker.execute('ROLLBACK');
      }
      await BackupRecoverySchemaInspection(reader)
          .inspect(validateStudyActivityV30Schema);
    } finally {
      await locker.close();
      await reader.close();
    }
  });

  test(
      'COMMITTED retains an unsupported future schema for a compatible runtime',
      () async {
    final store = await retainedCommit();
    final owner = (await store.read())!;
    await (await helper.database)
        .setVersion(DatabaseHelper.databaseVersion + 1);
    await helper.close();
    final path = await helper.getProductionDatabasePath();
    final before = BackupFilesystem.sha256File(path);
    final result = await runtime().recoverStartupIfNeeded();
    expect(result.blocked, isTrue);
    expect(result.failure, BackupFailure.unsupportedSchemaVersion);
    expect((await store.read())!.encode(), owner.encode());
    expect(BackupFilesystem.sha256File(path), before);
  });

  Future<Database> lockRollback(BackupJournalStore store) async {
    final journal = (await store.read())!;
    final path = p.join(store.resolveKey(journal.rollbackDbKey),
        DatabaseHelper.databaseFileName);
    final locker = await databaseFactory.openDatabase(path,
        options: OpenDatabaseOptions(singleInstance: false));
    await locker.execute('BEGIN EXCLUSIVE');
    return locker;
  }

  for (final phase in [
    RestoreJournalState.swapping,
    RestoreJournalState.rollingBack
  ]) {
    test('startup retries a locked rollback database from ${phase.wireName}',
        () async {
      final package = await exportPackage();
      await mutateLive();
      final crashing = runtime(
          faults: _Faults(
              onDbReplaced: () async {
                if (phase == RestoreJournalState.swapping) {
                  throw const BackupCrashSimulation();
                }
                throw const FileSystemException('swap');
              },
              onBeforeRollbackDb: () async =>
                  throw const BackupCrashSimulation()));
      await crashing.prepareRestore(package);
      await expectLater(crashing.commitPreparedRestore(),
          throwsA(isA<BackupCrashSimulation>()));
      final store = BackupJournalStore(keyRoot: restoreRoot);
      final original = (await store.read())!;
      expect(original.state, phase);
      final path = await helper.getProductionDatabasePath();
      final dbBefore = BackupFilesystem.sha256File(path);
      final locker = await lockRollback(store);
      try {
        if (phase == RestoreJournalState.rollingBack) {
          await locker.rawUpdate(
              'UPDATE library_files SET display_name=?', ['pending']);
        }
        final result = await runtime().recoverStartupIfNeeded();
        expect(result.blocked, isTrue);
        expect(result.failure, BackupFailure.storageUnavailable);
        expect((await store.read())!.encode(), original.encode());
        expect(BackupFilesystem.sha256File(path), dbBefore);
      } finally {
        await locker.execute('ROLLBACK');
        await locker.close();
      }
      final retry = await runtime().recoverStartupIfNeeded();
      expect(retry.blocked, isFalse);
      expect(retry.recoveredJournalState, RestoreJournalState.rolledBack);
      expect(await store.read(), isNull);
      await expectLiveMutated();
    });
  }

  test('an in-process swap failure with locked rollback isolates until restart',
      () async {
    final package = await exportPackage();
    await mutateLive();
    final store = BackupJournalStore(keyRoot: restoreRoot);
    late Database locker;
    final coordinator =
        BackupRestoreCoordinator(operations: runtime(faults: _Faults(
      onDbReplaced: () async {
        locker = await lockRollback(store);
        throw const FileSystemException('swap');
      },
    )));
    await coordinator.prepareRestore(package);
    try {
      await expectLater(
          coordinator.commitPreparedRestore(),
          throwsA(isA<BackupException>().having((e) => e.failure,
              'in-process rollback', BackupFailure.rollbackFailed)));
      expect(BackupRestoreMutationGate.instance.isMaintenance, isTrue);
      expect((await store.read())!.state, RestoreJournalState.swapping);
    } finally {
      await locker.execute('ROLLBACK');
      await locker.close();
    }
    BackupRestoreMutationGate.resetForTesting();
    final retry = await BackupRestoreCoordinator(operations: runtime())
        .recoverStartupIfNeeded();
    expect(retry.blocked, isFalse);
    expect(await store.read(), isNull);
    await expectLiveMutated();
  });

  test('COMMITTED retains healthy locked LIVE and retries after unlock',
      () async {
    final store = await retainedCommit();
    final journal = (await store.read())!;
    final path = await helper.getProductionDatabasePath();
    final locker = await databaseFactory.openDatabase(path,
        options: OpenDatabaseOptions(singleInstance: false));
    var held = true;
    Future<void> unlock() async {
      if (!held) return;
      await locker.execute('ROLLBACK');
      held = false;
    }

    try {
      await locker.rawQuery('PRAGMA journal_mode=DELETE');
      await locker.execute('BEGIN EXCLUSIVE');
      // If recovery mistakenly starts a rollback, release the actual lock so
      // an OS sharing violation cannot mask the destructive overwrite.
      final result = await runtime(faults: _Faults(onBeforeRollbackDb: unlock))
          .recoverStartupIfNeeded();
      expect(result.blocked, isTrue);
      expect(result.recoveredJournalState, RestoreJournalState.committed);
      expect((await store.read())!.encode(), journal.encode());
      expect(held, isTrue);
    } finally {
      await unlock();
      await locker.close();
    }
    expect((await runtime().recoverStartupIfNeeded()).blocked, isFalse);
    expect(await store.read(), isNull);
    expect(await questionIds(), ['after-restore-only', 'q-1']);
  });

  test('COMMITTED zero-byte LIVE restores the complete old database', () async {
    final store = await retainedCommit();
    await File(await helper.getProductionDatabasePath())
        .writeAsBytes([], flush: true);
    final result = await runtime().recoverStartupIfNeeded();
    expect(result.blocked, isFalse);
    expect(result.recoveredJournalState, RestoreJournalState.rolledBack);
    expect(await store.read(), isNull);
    expect(await questionIds(), ['before-restore-only', 'q-1']);
    expect(
        BackupFilesystem.sha256File(
            storage.resolveManagedFile('library/file-1').path),
        sourceHash);
  });

  test('first installation rejects a truncated database before initialization',
      () async {
    await (await helper.database).delete('library_files');
    final package = await exportPackage();
    final live = await helper.getProductionDatabasePath();
    final installing = runtime(faults: _Faults(
      onBeforePostSwapValidation: () async {
        await File(live).writeAsBytes([], flush: true);
      },
    ));
    await installing.prepareRestore(package);
    await expectLater(
        installing.commitPreparedRestore(), throwsA(isA<BackupException>()));
    expect(await questionIds(), ['q-1']);
    expect(await BackupJournalStore(keyRoot: restoreRoot).read(), isNull);
  });

  test('COMMITTED inspects the committed WAL before deciding to roll back',
      () async {
    final store = await retainedCommit();
    final path = await helper.getProductionDatabasePath();
    final writer = await databaseFactory.openDatabase(path,
        options: OpenDatabaseOptions(singleInstance: false));
    try {
      await writer.rawQuery('PRAGMA journal_mode=WAL');
      await writer.rawQuery('PRAGMA wal_autocheckpoint=0');
      await writer.insert(
          'app_settings', {'key': 'practice_mode_v1', 'value': 'corrupt'});
      expect(await File('$path-wal').length(), greaterThan(32));
      final result =
          await runtime(faults: _Faults(onBeforeRollbackDb: writer.close))
              .recoverStartupIfNeeded();
      expect(result.recoveredJournalState, RestoreJournalState.rolledBack);
      expect(await store.read(), isNull);
      expect(await questionIds(), ['before-restore-only', 'q-1']);
    } finally {
      if (writer.isOpen) await writer.close();
    }
  });

  for (final defect in [
    'zero-byte database',
    'missing registered original',
    'same-size damaged original',
    'missing whole-tree receipt'
  ]) {
    test('COMMITTED rejects rollback with $defect before replacing LIVE',
        () async {
      final store = await retainedCommit();
      final journal = (await store.read())!;
      await corruptLivePreference();
      final live = await helper.getProductionDatabasePath();
      final liveHash = BackupFilesystem.sha256File(live);
      final copy = File(p.join(store.resolveKey(journal.rollbackDbKey),
          DatabaseHelper.databaseFileName));
      final original = File(p.join(
          store.resolveKey(journal.rollbackFilesKey), 'library', 'file-1'));
      switch (defect) {
        case 'zero-byte database':
          await copy.writeAsBytes([], flush: true);
        case 'missing registered original':
          await original.delete();
        case 'missing whole-tree receipt':
          await File(p.join(copy.parent.path, 'rollback.sha256')).delete();
        default:
          await original.writeAsBytes(List.filled(await original.length(), 0),
              flush: true);
      }
      final copyHash = BackupFilesystem.sha256File(copy.path);
      final result = await runtime().recoverStartupIfNeeded();
      expect(result.blocked, isTrue);
      expect((await store.read())!.state, RestoreJournalState.rollbackFailed);
      expect(BackupFilesystem.sha256File(copy.path), copyHash);
      expect(BackupFilesystem.sha256File(live), liveHash);
      expect(await questionIds(), ['after-restore-only', 'q-1']);
      expect(
          BackupFilesystem.sha256File(
              storage.resolveManagedFile('library/file-1').path),
          sourceHash);
      expect(await Directory(store.resolveKey(journal.stagingKey)).exists(),
          isTrue);
    });
  }

  for (final contents in [
    'registered library',
    'older supported database',
    'empty tree',
    'unproven local file',
    'wrong registered digest'
  ]) {
    test('legacy rollback without receipt checks $contents', () async {
      final store = await retainedCommit(beforeRestore: () async {
        if (contents == 'empty tree') {
          await (await helper.database).delete('library_files');
          await storage.resolveManagedFile('library/file-1').delete();
        } else if (contents == 'unproven local file') {
          await File(p.join(managedRoot.path, 'local-only'))
              .writeAsBytes([1], flush: true);
        }
      });
      final journal = (await store.read())!;
      final dbKey = 'rollback/${journal.operationId}/db';
      final legacyDb = await Directory(store.resolveKey(journal.rollbackDbKey))
          .rename(store.resolveKey(dbKey));
      await File(p.join(legacyDb.path, 'rollback.sha256')).delete();
      if (contents == 'older supported database') {
        final path = p.join(legacyDb.path, DatabaseHelper.databaseFileName);
        final old = await databaseFactory.openDatabase(path);
        await old.execute('DROP TABLE snapshot_receipts');
        await old.setVersion(38);
        await old.close();
        final bytesBefore = BackupFilesystem.sha256File(path);
        await snapshots.openRollbackAndValidateSchema(path);
        expect(BackupFilesystem.sha256File(path), bytesBefore);
      }
      await store.write(RestoreJournal.fromJson(
          {...journal.toJson(), 'rollbackDbKey': dbKey}));
      if (contents == 'wrong registered digest') {
        final original = File(p.join(
            store.resolveKey(journal.rollbackFilesKey), 'library', 'file-1'));
        await original.writeAsBytes(List.filled(await original.length(), 42),
            flush: true);
      }
      await corruptLivePreference();
      final live = await helper.getProductionDatabasePath();
      final before = BackupFilesystem.sha256File(live);
      final result = await runtime().recoverStartupIfNeeded();
      if (contents == 'registered library' ||
          contents == 'older supported database' ||
          contents == 'empty tree') {
        expect(result.blocked, isFalse);
        expect(result.recoveredJournalState, RestoreJournalState.rolledBack);
        expect(await questionIds(), ['before-restore-only', 'q-1']);
        expect(await storage.resolveManagedFile('library/file-1').exists(),
            contents != 'empty tree');
        expect(await store.read(), isNull);
      } else {
        expect(result.blocked, isTrue);
        expect((await store.read())!.state, RestoreJournalState.rollbackFailed);
        expect(BackupFilesystem.sha256File(live), before);
        expect(await questionIds(), ['after-restore-only', 'q-1']);
      }
    });
  }

  test('ROLLED_BACK cleanup obstruction retains journal and retries on startup',
      () async {
    final store = await retainedCommit();
    await corruptLivePreference();
    final obstruction = Directory('${store.journalPath}.tombstone.tmp');
    await obstruction.create();
    final first = await runtime().recoverStartupIfNeeded();
    expect(first.recoveredJournalState, RestoreJournalState.rolledBack);
    final journal = (await store.read())!;
    expect(journal.state, RestoreJournalState.rolledBack);
    expect(await questionIds(), ['before-restore-only', 'q-1']);
    await helper.close();
    final retry = await runtime().recoverStartupIfNeeded();
    expect(retry.recoveredJournalState, RestoreJournalState.rolledBack);
    expect((await store.read())!.encode(), journal.encode());
    await obstruction.delete();
    expect((await runtime().recoverStartupIfNeeded()).blocked, isFalse);
    expect(await store.read(), isNull);
    expect(await questionIds(), ['before-restore-only', 'q-1']);
  });

  test(
      'whole restore replaces DB and managed files, second restore is identical',
      () async {
    // Older v40 packages predate the optional QuestionList index.
    await (await helper.database).execute('DROP INDEX idx_questions_bank_page');
    final package = await exportPackage();
    final archived = await BackupArchiveIo.extractAndValidate(
        packagePath: package,
        stagingRoot: p.join(temp.path, 'inspect-package'));
    expect(archived.manifest.schemaVersion, 40);
    final source = await databaseFactory.openDatabase(archived.databasePath,
        options: OpenDatabaseOptions(readOnly: true));
    try {
      expect(
          (await source.rawQuery('PRAGMA index_list(questions)'))
              .map((r) => r['name']),
          isNot(contains('idx_questions_bank_page')));
    } finally {
      await source.close();
    }
    await mutateLive();
    final first = runtime();
    final preview = await first.prepareRestore(package);
    expect(preview.fileCount, 1);
    final result = await first.commitPreparedRestore();
    expect(result.fileCount, 1);
    await expectLiveRestored();
    final restored = await helper.database;
    expect(
        (await restored.rawQuery('PRAGMA index_list(questions)'))
            .map((r) => r['name']),
        contains('idx_questions_bank_page'));
    final page = await QuestionRepository(databaseHelper: helper)
        .readQuestionListPage('默认题库');
    expect(page.bankCount, 1);
    expect(page.questions.single.storageId, 'q-1');

    await mutateLive();
    final second = runtime();
    await second.prepareRestore(package);
    await second.commitPreparedRestore();
    await expectLiveRestored();
  });

  test(
      'PREPARED crash recovery performs zero live writes and clears transient state',
      () async {
    final package = await exportPackage();
    final beforeDb = File(
      p.join(dbDir.path, DatabaseHelper.databaseFileName),
    ).readAsBytesSync();
    final beforeFile =
        storage.resolveManagedFile('library/file-1').readAsBytesSync();

    final crashing = runtime(
      faults: _Faults(
        onPrepared: () async => throw const BackupCrashSimulation(),
      ),
    );
    await crashing.prepareRestore(package);
    await expectLater(
      crashing.commitPreparedRestore(),
      throwsA(isA<BackupCrashSimulation>()),
    );

    final recovery = await runtime().recoverStartupIfNeeded();
    expect(recovery.blocked, isFalse);
    expect(recovery.recoveredJournalState, RestoreJournalState.prepared);
    expect(
      File(p.join(dbDir.path, DatabaseHelper.databaseFileName))
          .readAsBytesSync(),
      beforeDb,
    );
    expect(
      storage.resolveManagedFile('library/file-1').readAsBytesSync(),
      beforeFile,
    );
    final journalFile =
        File(p.join(restoreRoot.path, 'journal', 'journal.json'));
    expect(journalFile.existsSync(), isFalse);
  });

  test('pre-PREPARED free-space failure keeps live state and avoids rollback',
      () async {
    final package = await exportPackage();
    final disk = _CommitFreeSpaceFailure();
    final restoring = runtime(diskSpaceProbe: disk);
    await restoring.prepareRestore(package);

    await expectLater(
      restoring.commitPreparedRestore(),
      throwsA(isA<BackupException>().having(
        (error) => error.failure,
        'failure',
        BackupFailure.resourceLimitExceeded,
      )),
    );
    expect(disk.calls, 2);
    expect(restoring.preparedRestore, isNotNull);
    await expectLiveRestored();
    expect(
      File(p.join(restoreRoot.path, 'journal', 'journal.json')).existsSync(),
      isFalse,
    );
    expect(
      Directory(p.join(restoreRoot.path, 'rollback')).existsSync()
          ? Directory(p.join(restoreRoot.path, 'rollback')).listSync()
          : const <FileSystemEntity>[],
      isEmpty,
    );
    await restoring.cancelPreparedRestore();
  });

  test('pre-PREPARED snapshot failure is not reported as rollbackFailed',
      () async {
    final package = await exportPackage();
    final restoring = runtime(
      faults: _Faults(
        onBeforeRollbackSnapshot: () async =>
            throw const BackupException(BackupFailure.databaseInvalid),
      ),
    );
    await restoring.prepareRestore(package);

    await expectLater(
      restoring.commitPreparedRestore(),
      throwsA(isA<BackupException>().having(
        (error) => error.failure,
        'failure',
        BackupFailure.databaseInvalid,
      )),
    );
    expect(restoring.preparedRestore, isNotNull);
    await expectLiveRestored();
    expect(
      File(p.join(restoreRoot.path, 'journal', 'journal.json')).existsSync(),
      isFalse,
    );
    await restoring.cancelPreparedRestore();
  });

  test('pre-PREPARED managed-file snapshot failure cleans partial rollback',
      () async {
    final package = await exportPackage();
    final restoring = runtime(
      faults: _Faults(
        onBeforeRollbackManagedFileCopy: () async =>
            throw const BackupException(BackupFailure.integrityMismatch),
      ),
    );
    await restoring.prepareRestore(package);

    await expectLater(
      restoring.commitPreparedRestore(),
      throwsA(isA<BackupException>().having(
        (error) => error.failure,
        'failure',
        BackupFailure.integrityMismatch,
      )),
    );
    expect(restoring.preparedRestore, isNotNull);
    await expectLiveRestored();
    expect(
      File(p.join(restoreRoot.path, 'journal', 'journal.json')).existsSync(),
      isFalse,
    );
    await restoring.cancelPreparedRestore();
  });

  test('PRE-JOURNAL failure does not enter rollbackFailed', () async {
    final package = await exportPackage();
    final restoring = runtime(
      faults: _Faults(
        onBeforePreparedJournalWrite: () async =>
            throw const BackupException(BackupFailure.databaseInvalid),
      ),
    );
    await restoring.prepareRestore(package);

    await expectLater(
      restoring.commitPreparedRestore(),
      throwsA(isA<BackupException>().having(
        (error) => error.failure,
        'failure',
        BackupFailure.databaseInvalid,
      )),
    );
    expect(restoring.preparedRestore, isNotNull);
    await expectLiveRestored();
    expect(
      File(p.join(restoreRoot.path, 'journal', 'journal.json')).existsSync(),
      isFalse,
    );
    await restoring.cancelPreparedRestore();
  });

  test(
      'SWAPPING crash after DB replacement restores complete old state on startup',
      () async {
    final package = await exportPackage();
    await mutateLive();
    final crashing = runtime(
      faults: _Faults(
        onDbReplaced: () async => throw const BackupCrashSimulation(),
      ),
    );
    await crashing.prepareRestore(package);
    await expectLater(
      crashing.commitPreparedRestore(),
      throwsA(isA<BackupCrashSimulation>()),
    );

    final recovery = await runtime().recoverStartupIfNeeded();
    expect(recovery.blocked, isFalse);
    expect(recovery.recoveredJournalState, RestoreJournalState.rolledBack);
    await expectLiveMutated();
  });

  test(
      'failed rollback blocks business writes and the spent stage until restart',
      () async {
    final package = await exportPackage();
    final before = await helper.database;
    await before.insert('questions',
        {...(await before.query('questions')).single, 'id': 'no-review-yet'});
    final faults = _Faults(
      onFilesReplaced: () async =>
          throw const BackupException(BackupFailure.integrityMismatch),
      onPermanentRollbackFailure: () async => throw StateError('permanent'),
    );
    final operations = runtime(faults: faults);
    String? diagnosticId;
    final failing = BackupRestoreCoordinator(
      operations: operations,
      onRollbackFailed: (id) => diagnosticId = id,
    );
    await failing.prepareRestore(package);
    await expectLater(
      failing.commitPreparedRestore(),
      throwsA(isA<BackupException>().having(
        (e) => e.failure,
        'failure',
        BackupFailure.rollbackFailed,
      )),
    );

    expect(TraceContext.isValidCorrelationId(diagnosticId!), isTrue);
    expect(BackupRestoreMutationGate.instance.isMaintenance, isTrue);
    expect(failing.preparedRestore, isNull);
    final journal = BackupJournalStore(keyRoot: restoreRoot);
    final original = (await journal.read())!;
    expect(original.state, RestoreJournalState.rollbackFailed);
    final blocked = throwsA(isA<BackupException>()
        .having((e) => e.failure, 'failure', BackupFailure.restoreBlocked));
    final live = await helper.database;
    Future<List<Map<String, Object?>>> missingReview() =>
        live.query('review_states',
            where: 'question_id=?', whereArgs: ['no-review-yet']);
    expect(await missingReview(), isEmpty);
    await expectLater(
        QuestionRepository.instance.getSubjectTreeIndex(), blocked);
    expect(await missingReview(), isEmpty);
    final projects = ProjectService(
        repository: SqliteProjectRepository(databaseHelper: helper));
    await expectLater(
        projects.createProject(displayName: 'blocked project'), blocked);
    expect(await projects.listProjects(), isEmpty);
    faults.onFilesReplaced = null;
    faults.onPermanentRollbackFailure = null;
    await expectLater(failing.commitPreparedRestore(), blocked);
    final other = BackupRestoreCoordinator(operations: runtime());
    await expectLater(other.prepareRestore(package), blocked);
    await expectLater(failing.cancelPreparedRestore(), blocked);
    expect((await journal.read())!.encode(), original.encode());
    for (final key in [
      original.stagingKey,
      original.rollbackDbKey,
      original.rollbackFilesKey
    ]) {
      expect(await Directory(journal.resolveKey(key)).exists(), isTrue);
    }
    BackupRestoreMutationGate.resetForTesting(); // Simulate a new process.
    final recovery = await other.recoverStartupIfNeeded();
    expect(recovery.blocked, isTrue);
    expect(recovery.failure, BackupFailure.rollbackFailed);
    await expectLater(
        projects.createProject(displayName: 'still blocked'), blocked);
    expect(
      File(p.join(restoreRoot.path, 'journal', 'journal.json')).existsSync(),
      isTrue,
    );
  });

  test('maintenance drains an admitted subject-tree review repair', () async {
    final db = await helper.database;
    await db.delete('review_states');
    final started = Completer<void>();
    final release = Completer<void>();
    final holding = db.transaction((txn) async {
      started.complete();
      await release.future;
    });
    await started.future;
    final gate = BackupRestoreMutationGate.instance;
    final read = QuestionRepository.instance.getSubjectTreeIndex();
    final draining = gate.enterQuiescence();
    try {
      expect(gate.activeMutationCount, 1);
      await expectLater(
          QuestionRepository.instance.getSubjectTreeIndex(),
          throwsA(isA<BackupException>().having(
              (e) => e.failure, 'failure', BackupFailure.restoreBlocked)));
    } finally {
      release.complete();
      await holding;
    }
    await read;
    await draining;
    expect(gate.activeMutationCount, 0);
    expect((await db.query('review_states')).single['question_id'], 'q-1');
  });

  test(
      'COMMITTED cleanup retries preserve new live work and original journal ownership',
      () async {
    final package = await exportPackage();
    await mutateLive();
    final faults = _Faults(
        onBeforeCleanup: () async =>
            throw const FileSystemException('cleanup'));
    final committing = runtime(faults: faults);
    await committing.prepareRestore(package);
    final otherStage = runtime();
    await otherStage.prepareRestore(package);
    final result = await committing.commitPreparedRestore();
    expect(result.fileCount, 1);
    final store = BackupJournalStore(keyRoot: restoreRoot);
    final committed = (await store.read())!;
    expect(committed.state, RestoreJournalState.committed);
    final db = await helper.database;
    await db.insert('questions', {
      ...(await db.query('questions')).single,
      'id': 'post-restore',
    });
    LocalSnapshotImportService imports() => LocalSnapshotImportService(
        questions: QuestionRepository(),
        manager: TaskManager.forTesting(repository: ImportTaskRepository()));
    final service = imports();
    final preview =
        service.inspect(fixture.pack(fixture.payload(fixture.sampleItems())));
    final pending = await service.adopt(preview, await service.target('默认题库'));
    await db.insert('study_activity_sessions', {
      'session_id': 'post-restore-activity',
      'scene': 'ordinaryPractice',
      'lifecycle_status': 'active',
      'started_at_utc_ms': 100,
      'last_checkpoint_at_utc_ms': 100,
      'checkpoint_sequence': 0,
      'revision': 1,
    });
    await helper.close();
    // Fail the second cleanup in the actual journal writer, after its
    // staging and rollback directories have already been removed.
    final obstruction = Directory('${store.journalPath}.tombstone.tmp');
    await obstruction.create();
    final retry = runtime();
    final first = await retry.recoverStartupIfNeeded();
    expect(first.blocked, isFalse);
    expect(first.recoveredJournalState, RestoreJournalState.committed);
    expect((await store.read())!.encode(), committed.encode());
    final busy = throwsA(isA<BackupException>().having(
        (e) => e.failure, 'pending cleanup', BackupFailure.restoreBusy));
    await expectLater(retry.prepareRestore(package), busy);
    await expectLater(otherStage.commitPreparedRestore(), busy);
    await expectLater(otherStage.cancelPreparedRestore(), busy);
    expect((await store.read())!.encode(), committed.encode());

    final projects = ProjectService(
        repository: SqliteProjectRepository(databaseHelper: helper));
    final project =
        await projects.createProject(displayName: 'between retries');
    await helper.close();
    await obstruction.delete();
    final cleaned = await runtime().recoverStartupIfNeeded();
    expect(cleaned.blocked, isFalse);
    expect(cleaned.recoveredJournalState, RestoreJournalState.committed);
    expect(await store.read(), isNull);
    final live = await helper.database;
    expect((await live.query('questions', orderBy: 'id')).map((r) => r['id']),
        ['post-restore', 'q-1']);
    expect((await live.query('import_tasks')).single['id'], pending.taskId);
    expect((await live.query('snapshot_receipts')).single['task_id'],
        pending.taskId);
    expect((await imports().open(pending.taskId)).revision, pending.revision);
    expect(
        (await live.query('study_activity_sessions'))
            .single['lifecycle_status'],
        'active');
    expect(await projects.getProject(project.projectId), isNotNull);
    expect(storage.resolveManagedFile('library/file-1').readAsBytesSync(),
        'original-bytes'.codeUnits);
    await otherStage.cancelPreparedRestore();
  });

  test('failed terminal journal write keeps the process blocked', () async {
    final package = await exportPackage();
    final store = BackupJournalStore(keyRoot: restoreRoot);
    final failing = BackupRestoreCoordinator(
        operations: runtime(
            faults: _Faults(
      onFilesReplaced: () async => throw StateError('swap'),
      onPermanentRollbackFailure: () async {
        // Exercise the actual journal writer on both Windows and POSIX.
        await Directory('${store.journalPath}.tmp').create();
        throw StateError('rollback');
      },
    )));
    await failing.prepareRestore(package);
    await expectLater(
        failing.commitPreparedRestore(),
        throwsA(isA<BackupException>().having(
            (e) => e.failure, 'failure', BackupFailure.rollbackFailed)));
    expect((await store.read())!.state, RestoreJournalState.rollingBack);
    expect(BackupRestoreMutationGate.instance.isMaintenance, isTrue);
    await expectLater(
        failing.commitPreparedRestore(),
        throwsA(isA<BackupException>().having(
            (e) => e.failure, 'failure', BackupFailure.restoreBlocked)));
  });

  for (final missingRollback in [false, true]) {
    test('COMMITTED corruption with missing rollback = $missingRollback',
        () async {
      final package = await exportPackage();
      await mutateLive();
      final committing = runtime(
          faults: _Faults(
              onBeforeCleanup: () async => throw StateError('cleanup')));
      await committing.prepareRestore(package);
      await committing.commitPreparedRestore();
      final journal = BackupJournalStore(keyRoot: restoreRoot);
      final committed = (await journal.read())!;
      // Structurally valid SQL, but an invalid durable practice preference.
      await (await helper.database).insert(
          'app_settings', {'key': 'practice_mode_v1', 'value': 'corrupt'});
      await helper.close();
      if (missingRollback) {
        await File(p.join(journal.resolveKey(committed.rollbackDbKey),
                'shiroha_core_v1.db'))
            .delete();
      }
      final result = await runtime().recoverStartupIfNeeded();
      expect(result.blocked, missingRollback);
      if (missingRollback) {
        expect(
            (await journal.read())!.state, RestoreJournalState.rollbackFailed);
        expect(result.failure, BackupFailure.rollbackFailed);
        await expectLiveRestored();
      } else {
        expect(result.recoveredJournalState, RestoreJournalState.rolledBack);
        await expectLiveMutated();
      }
    });
  }

  test('DB replacement failure rolls back original durable state', () async {
    final package = await exportPackage();
    await mutateLive();
    final failing = BackupRestoreCoordinator(
        operations: runtime(
      faults: _Faults(
        onDbReplaced: () async =>
            throw const BackupException(BackupFailure.databaseInvalid),
      ),
    ));
    await failing.prepareRestore(package);
    await expectLater(
      failing.commitPreparedRestore(),
      throwsA(isA<BackupException>()),
    );
    await expectLiveMutated();
    final projects = ProjectService(
        repository: SqliteProjectRepository(databaseHelper: helper));
    final created =
        await projects.createProject(displayName: 'after safe rollback');
    expect(await projects.getProject(created.projectId), isNotNull);
  });

  test('raw rollback drains an admitted request and cannot revive its callback',
      () async {
    final package = await exportPackage();
    await mutateLive();
    final artifacts = ParsedArtifactRepository(databaseHelper: helper);
    final lifecycle = ParsedArtifactLifecycleService(
        libraryFileRepository: LibraryFileRepository(databaseHelper: helper),
        artifactRepository: artifacts,
        artifactStorage:
            ManagedArtifactStorageAdapter(managedRoot: managedRoot),
        generationPort: DeterministicParsedArtifactGenerationAdapter(
            managedFileStorage: storage));
    final source = ParsedArtifactRetrievalSource(
        lifecycle: lifecycle, metadata: artifacts);
    final original = await source.loadCurrent('file-1');
    const chunker = DeterministicSourceChunker();
    final chunks = chunker.project(
        fileId: 'file-1',
        artifactId: original.identity.artifactId,
        revision: original.identity.revision,
        document: original.sourceDocument);
    await SqliteRetrievalIndexRepository(databaseHelper: helper).ensureBuild(
        snapshot: original.identity,
        chunkerVersion: chunker.version,
        lexicalProjectionVersion: RetrievalService.lexicalProjectionVersion,
        chunks: chunks.chunks);
    Future<String> readHead() async =>
        (await (await helper.database).query('retrieval_index_heads',
                columns: ['build_id'],
                where: 'file_id=?',
                whereArgs: ['file-1']))
            .single['build_id'] as String;
    final originalHead = await readHead();

    var swapped = 0;
    final backup = BackupRestoreCoordinator(
        operations: runtime(faults: _Faults(onDbReplaced: () async {
      swapped++;
      throw const BackupException(BackupFailure.databaseInvalid);
    })));
    await backup.prepareRestore(package);
    final request = SemanticRequest();
    final idleBeforeRestore = SemanticRequest();
    final transport = Completer<void>();
    var subsequentReads = 0;
    Future<String> retainedCallback() async {
      request.check();
      subsequentReads++;
      return readHead();
    }

    final cancelled = throwsA(isA<SemanticException>()
        .having((e) => e.failure, 'failure', SemanticFailure.cancelled));
    final work = expectLater(request.run(() async {
      await transport.future;
      return retainedCallback();
    }), cancelled);
    final restore = expectLater(
        backup.commitPreparedRestore(),
        throwsA(isA<BackupException>().having(
            (e) => e.failure, 'swap failure', BackupFailure.databaseInvalid)));
    expect(BackupRestoreMutationGate.instance.isMaintenance, isTrue);
    expect(request.check, cancelled);
    await Future<void>.delayed(Duration.zero);
    expect(swapped, 0);
    expect(BackupRestoreMutationGate.instance.activeMutationCount, 1);
    transport.complete();
    await work;
    await restore;
    expect(swapped, 1);
    await expectLiveMutated();
    final restored = await lifecycle.getCurrentArtifact('file-1');
    expect(restored.sourceDocument.documentRef.sourceId,
        original.identity.artifactId);
    expect(
        (await source.readCurrentIdentity('file-1'))!
            .sameGeneration(original.identity),
        isTrue);
    expect(await SemanticRequest().run(readHead), originalHead);
    await expectLater(retainedCallback(), cancelled);
    await expectLater(idleBeforeRestore.run(readHead), cancelled);
    expect(subsequentReads, 0);
  });

  test('post-swap validation failure rolls back original durable state',
      () async {
    final package = await exportPackage();
    await mutateLive();
    final failing = runtime(
      faults: _Faults(
        onBeforePostSwapValidation: () async =>
            throw const BackupException(BackupFailure.integrityMismatch),
      ),
    );
    await failing.prepareRestore(package);
    await expectLater(
      failing.commitPreparedRestore(),
      throwsA(isA<BackupException>()),
    );
    await expectLiveMutated();
  });

  test('composition reload runs before COMMITTED and failure rolls back',
      () async {
    final package = await exportPackage();
    final store = BackupJournalStore(keyRoot: restoreRoot);
    final restoring = runtime();
    await restoring.prepareRestore(package);

    RestoreJournalState? stateDuringReload;
    Future<void> beforeCommitted() async {
      final journal = await store.read();
      stateDuringReload = journal?.state;
    }

    await restoring.commitPreparedRestore(beforeCommitted: beforeCommitted);
    expect(stateDuringReload, RestoreJournalState.swapping);

    // A failed authoritative reload must roll back, not COMMIT.
    await mutateLive();
    final failingReload = runtime();
    await failingReload.prepareRestore(package);
    await expectLater(
      failingReload.commitPreparedRestore(
        beforeCommitted: () async => throw StateError('reload failed'),
      ),
      throwsA(isA<StateError>()),
    );
    await expectLiveMutated();
  });

  test('post-swap managed-file corruption is detected before COMMITTED',
      () async {
    final package = await exportPackage();
    final corrupting = runtime(
      faults: _Faults(
        onFilesReplaced: () async {
          await storage
              .resolveManagedFile('library/file-1')
              .writeAsBytes('corrupt'.codeUnits, flush: true);
        },
      ),
    );
    await corrupting.prepareRestore(package);
    await expectLater(
      corrupting.commitPreparedRestore(),
      throwsA(isA<BackupException>()),
    );
    await expectLiveRestored();
  });

  test('double crash during rollback resumes and ends ROLLED_BACK', () async {
    final package = await exportPackage();
    final firstCrash = runtime(
      faults: _Faults(
        onFilesReplaced: () async =>
            throw const BackupException(BackupFailure.integrityMismatch),
        onBeforeRollbackDb: () async => throw const BackupCrashSimulation(),
      ),
    );
    await firstCrash.prepareRestore(package);
    await expectLater(
      firstCrash.commitPreparedRestore(),
      throwsA(isA<BackupCrashSimulation>()),
    );

    final secondCrash = runtime(
      faults: _Faults(
        onBeforeRollbackFiles: () async => throw const BackupCrashSimulation(),
      ),
    );
    await expectLater(
      secondCrash.recoverStartupIfNeeded(),
      throwsA(isA<BackupCrashSimulation>()),
    );

    final recovery = await runtime().recoverStartupIfNeeded();
    expect(recovery.blocked, isFalse);
    expect(recovery.recoveredJournalState, RestoreJournalState.rolledBack);
  });

  test('journal keys resolve against restore root, not journal directory',
      () async {
    final store = BackupJournalStore(keyRoot: restoreRoot);
    final journal = RestoreJournal(
      version: 1,
      operationId: 'op-1',
      format: 'shiroha-backup',
      packageVersion: 1,
      schemaVersion: BackupValues.currentSchemaVersion,
      packageDigest: 'a' * 64,
      state: RestoreJournalState.prepared,
      updatedAtUtc: DateTime.utc(2026),
      stagingKey: 'staging/op-1',
      rollbackDbKey: 'rollback/op-1/db',
      rollbackFilesKey: 'rollback/op-1/files',
    );
    await store.write(journal);

    expect(
      store.resolveKey('staging/op-1'),
      p.join(restoreRoot.path, 'staging', 'op-1'),
    );

    // Simulate the crash window where the previous journal was renamed to
    // .bak before the replacement became visible.
    await File(store.journalPath).rename('${store.journalPath}.bak');
    final recovered = await store.read();
    expect(recovered?.state, RestoreJournalState.prepared);

    await store.clear();
    expect(File(store.journalPath).existsSync(), isFalse);
    expect(File('${store.journalPath}.bak').existsSync(), isFalse);
  });

  test('clear marker is consumed once and future swapping journal recovers',
      () async {
    final store = BackupJournalStore(keyRoot: restoreRoot);
    final stale = RestoreJournal(
      version: 1,
      operationId: 'op-stale',
      format: 'shiroha-backup',
      packageVersion: 1,
      schemaVersion: BackupValues.currentSchemaVersion,
      packageDigest: 'a' * 64,
      state: RestoreJournalState.swapping,
      updatedAtUtc: DateTime.utc(2026),
      stagingKey: 'staging/op-stale',
      rollbackDbKey: 'rollback/op-stale/db',
      rollbackFilesKey: 'rollback/op-stale/files',
    );
    await store.write(stale);
    await File(store.journalPath).rename('${store.journalPath}.bak');

    // Generation A: simulate the crash window after the clear marker became
    // durable while the stale .bak generation remained.
    final staleDigest = BackupFilesystem.sha256File(
      '${store.journalPath}.bak',
    );
    await BackupFilesystem.atomicWriteString(
      '${store.journalPath}.tombstone',
      jsonEncode(<String, Object?>{
        'version': 1,
        'journalSha256': null,
        'backupSha256': staleDigest,
      }),
    );
    expect(await store.read(), isNull);
    expect(File(store.journalPath).existsSync(), isFalse);
    expect(File('${store.journalPath}.bak').existsSync(), isFalse);
    expect(File('${store.journalPath}.tombstone').existsSync(), isFalse);

    // Generation B: a later restore must not be hidden by the consumed
    // marker. Use the real runtime crash seam so startup must recover the new
    // SWAPPING journal rather than merely returning it from read().
    final package = await exportPackage();
    await mutateLive();
    final crashing = runtime(
      faults: _Faults(
        onDbReplaced: () async => throw const BackupCrashSimulation(),
      ),
    );
    await crashing.prepareRestore(package);
    await expectLater(
      crashing.commitPreparedRestore(),
      throwsA(isA<BackupCrashSimulation>()),
    );

    final recovery = await runtime().recoverStartupIfNeeded();
    expect(recovery.blocked, isFalse);
    expect(recovery.recoveredJournalState, RestoreJournalState.rolledBack);
    await expectLiveMutated();
  });

  test('startup recovery diagnostic id is the active valid OBS correlation',
      () async {
    late String correlationId;
    final recovery = await TraceContext.runRoot<BackupStartupRecovery>(
      operationKind: TraceOperationKind.backupRestore,
      action: () {
        correlationId = TraceContext.correlationId!;
        return runtime().recoverStartupIfNeeded();
      },
    );
    expect(recovery.diagnosticId, correlationId);
    expect(
      TraceContext.isValidCorrelationId(recovery.diagnosticId),
      isTrue,
    );
    expect(recovery.diagnosticId, isNot('OBS-B0P0-SAFE'));
  });

  test('pre-commit cancel deletes staging and leaves live state unchanged',
      () async {
    final package = await exportPackage();
    final restoring = runtime();
    await restoring.prepareRestore(package);
    await restoring.cancelPreparedRestore();
    final db = await helper.database;
    expect((await db.query('questions')).single['id'], 'q-1');
    expect(
      storage.resolveManagedFile('library/file-1').readAsBytesSync(),
      'original-bytes'.codeUnits,
    );
    final staging = Directory(p.join(restoreRoot.path, 'staging'));
    expect(staging.existsSync() ? staging.listSync() : const [], isEmpty);
  });

  Directory previewParent() => Directory(p.join(restoreRoot.path, 'staging'));
  Directory previewDirectory() => previewParent()
      .listSync(followLinks: false)
      .whereType<Directory>()
      .single;

  test('startup reclaims a released pre-commit preview without touching LIVE',
      () async {
    final package = await exportPackage();
    await mutateLive();
    final content =
        File(p.join(managedRoot.path, 'content_assets', 'source', 'item'));
    await content.parent.create(recursive: true);
    await content.writeAsString('local content');
    await helper.close();
    final liveDb = File(p.join(dbDir.path, DatabaseHelper.databaseFileName));
    final sentinels = [
      liveDb,
      storage.resolveManagedFile('library/file-1'),
      content,
      File(package),
      for (final path in [
        p.join(temp.path, 'other-environment', 'runtime', 'restore', 'staging',
            'keep'),
        p.join(restoreRoot.path, 'export', 'keep'),
        p.join(restoreRoot.path, 'rollback', 'keep'),
      ])
        File(path)
          ..createSync(recursive: true)
          ..writeAsStringSync('keep')
    ];
    final digests =
        sentinels.map((f) => BackupFilesystem.sha256File(f.path)).toList();
    final preparing = runtime();
    await preparing.prepareRestore(package);
    final directory = previewDirectory();
    final stagedDb =
        File(p.join(directory.path, BackupValues.databaseArchivePath));
    expect(await stagedDb.exists(), isTrue);
    expect(await BackupJournalStore(keyRoot: restoreRoot).read(), isNull);
    expect((await preparing.recoverStartupIfNeeded()).blocked, isFalse);
    expect((await runtime().recoverStartupIfNeeded()).blocked, isFalse);
    expect(preparing.preparedRestore, isNotNull);
    expect(await stagedDb.exists(), isTrue);
    await preparing.simulatePreviewProcessExitForTesting();
    final legacy = Directory(
        p.join(previewParent().path, 'c8775349-9aee-48ba-82a3-986b5dbfdde6'));
    await BackupFilesystem.copyDirectoryContents(
        source: directory, target: legacy);
    final kept = File(p.join(previewParent().path, 'unrelated.txt'))
      ..writeAsStringSync('keep');

    final messages = <String>[];
    LogWriter.setRecordHandler((record) {
      if (record.message == 'B0 startup recovery') {
        messages.add(record.data['status'] as String);
      }
    });
    addTearDown(() => LogWriter.setRecordHandler(null));
    final restart = BackupRestoreCoordinator(operations: runtime());
    for (var i = 0; i < 2; i++) {
      final result = await restart.recoverStartupIfNeeded();
      expect(result.blocked, isFalse);
      expect(result.failure, isNull);
      expect(result.recoveredJournalState, isNull);
    }
    expect(messages, ['checked', 'checked']);
    expect(restart.preparedRestore, isNull);
    expect(await directory.exists(), isFalse);
    expect(
        await File(p.join(legacy.path, BackupValues.databaseArchivePath))
            .exists(),
        isTrue);
    expect(await kept.readAsString(), 'keep');
    expect(await BackupJournalStore(keyRoot: restoreRoot).read(), isNull);
    expect(sentinels.map((f) => BackupFilesystem.sha256File(f.path)), digests);
    await expectLiveMutated();
  });

  Future<Process> previewProcess([String? package]) {
    final parts =
        p.split(File(Platform.resolvedExecutable).resolveSymbolicLinksSync());
    final dart = p.joinAll([
      ...parts.take(parts.lastIndexOf('cache') + 1),
      'dart-sdk',
      'bin',
      Platform.isWindows ? 'dart.exe' : 'dart'
    ]);
    return Process.start(dart, [
      '--packages=.dart_tool/package_config.json',
      'test/backup/support/preview_owner_process.dart',
      restoreRoot.path,
      if (package != null) package,
    ]);
  }

  Future<Future<String> Function(String)> admissionProcess() async {
    final child = await previewProcess('--admission');
    final replies = StreamIterator(
        child.stdout.transform(utf8.decoder).transform(const LineSplitter()));
    final errors = child.stderr.transform(utf8.decoder).join();
    addTearDown(() async {
      child.stdin.writeln('exit');
      await child.stdin.close();
      try {
        expect(await child.exitCode.timeout(const Duration(seconds: 10)), 0);
        expect(await errors, isEmpty);
      } finally {
        child.kill();
        await replies.cancel();
      }
    });
    Future<String> read() async {
      expect(await replies.moveNext().timeout(const Duration(seconds: 30)),
          isTrue);
      return replies.current;
    }

    expect(await read(), 'ready');
    return (command) async {
      child.stdin.writeln(command);
      await child.stdin.flush();
      return read();
    };
  }

  test(
      'journal publication and shared LIVE admission exclude one another across processes',
      () async {
    final peer = await admissionProcess();
    expect(await peer('admit'), 'ok');
    final app = runtime(admitLive: true);
    addTearDown(app.simulatePreviewProcessExitForTesting);
    expect((await app.recoverStartupIfNeeded()).blocked, isFalse);
    await app.prepareRestore(await exportPackage());
    await expectLater(
        app.commitPreparedRestore(),
        throwsA(isA<BackupException>().having((e) => e.failure,
            'another admitted app', BackupFailure.restoreBusy)));
    expect(app.preparedRestore, isNotNull);
    expect(await BackupJournalStore(keyRoot: restoreRoot).read(), isNull);
    expect(await peer('release'), 'ok');
    // A refused upgrade must have handed the original shared admission back.
    expect(await peer('try-writer'), 'restoreBusy');
    var recomposed = false;
    await app.commitPreparedRestore(beforeCommitted: () async {
      expect((await BackupJournalStore(keyRoot: restoreRoot).read())!.state,
          RestoreJournalState.swapping);
      expect(await peer('try-writer'), 'restoreBusy');
      recomposed = true;
    });
    expect(recomposed, isTrue);
    expect(await peer('try-writer'), 'restoreBusy');
    await app.simulatePreviewProcessExitForTesting();
    expect(await peer('try-writer'), 'ok');
    expect(await peer('hold-swapping'), 'swapping');
    final result = await runtime().recoverStartupIfNeeded();
    expect(result.blocked, isTrue);
    expect(result.failure, BackupFailure.restoreBusy);
    expect((await BackupJournalStore(keyRoot: restoreRoot).read())!.state,
        RestoreJournalState.swapping);
  });

  test('engine group exit releases shared admission within the same OS process',
      () async {
    final peer = await admissionProcess();
    expect(await peer('engine-exit'), 'ok');
    expect(await peer('try-writer'), 'ok');
  });

  for (final defer in [false, true]) {
    test('startup checks SWAPPING at the end of a sweep (deferred=$defer)',
        () async {
      final owner = runtime();
      await owner.prepareRestore(await exportPackage());
      await owner.simulatePreviewProcessExitForTesting();
      final peer = await admissionProcess();
      var published = false;
      String? writerDuringSweep;
      final restarted = BackupRestoreCoordinator(
          operations: runtime(faults: _Faults(onBeforePreviewDelete: () async {
        if (published) return;
        // The cooperating writer cannot publish while the sweep holds journal access.
        writerDuringSweep = await peer('try-writer');
        published = await peer('legacy-swapping') == 'ok';
        if (defer) throw const FileSystemException('cleanup');
      })));
      final result = await restarted.recoverStartupIfNeeded();
      expect(writerDuringSweep, 'restoreBusy');
      expect(published, isTrue);
      expect(result.blocked, isTrue);
      expect(result.recoveredJournalState, isNotNull);
      expect(await BackupJournalStore(keyRoot: restoreRoot).read(), isNotNull);
      expect(BackupRestoreMutationGate.instance.isMaintenance, isTrue);
      await expectLiveRestored();
    });
  }

  test('fixed journal slots reject a wrong-type primary before backup fallback',
      () async {
    final owner = runtime();
    await owner.prepareRestore(await exportPackage());
    final stage = previewDirectory();
    await owner.simulatePreviewProcessExitForTesting();
    final store = BackupJournalStore(keyRoot: restoreRoot);
    final peer = await admissionProcess();
    expect(await peer('legacy-swapping'), 'ok');
    final backup =
        await File(store.journalPath).rename('${store.journalPath}.bak');
    final originalBackup = await backup.readAsString();
    final obstruction = Directory(p.join(backup.parent.path,
        Platform.isWindows ? 'JOURNAL.JSON' : 'journal.json'));
    await obstruction.create();
    await expectLater(
        store.read(),
        throwsA(isA<BackupException>().having((e) => e.failure,
            'invalid primary', BackupFailure.journalInvalid)));
    final rejected = await runtime().recoverStartupIfNeeded();
    expect(rejected.blocked, isTrue);
    expect(rejected.failure, BackupFailure.journalInvalid);
    expect(await obstruction.exists(), isTrue);
    expect(await backup.readAsString(), originalBackup);
    expect(await stage.exists(), isTrue);
    await backup.delete();
    expect((await runtime().recoverStartupIfNeeded()).blocked, isTrue);
    expect(await stage.exists(), isTrue);
    await obstruction.delete();
    final tempSlot = Directory(p.join(backup.parent.path,
        Platform.isWindows ? 'JOURNAL.JSON.TMP' : 'journal.json.tmp'));
    await tempSlot.create();
    expect((await runtime().recoverStartupIfNeeded()).blocked, isTrue);
    expect(await stage.exists(), isTrue);
  });

  test('removal uses the bound OS object after the entry name moves', () async {
    final root = Directory(p.join(temp.path, 'bound-stage'))..createSync();
    final parent = Directory(p.join(root.path, 'database'))..createSync();
    final original = File(p.join(parent.path, 'sample'))
      ..writeAsStringSync('original');
    final saved = Directory(p.join(root.path, 'bound-directory'));
    var crossedBarrier = false;
    await BackupNativeFiles.remove(root, original, afterBinding: () async {
      if (Platform.isWindows) {
        // Move the bound file, then replace its entire original parent. An
        // absolute-path delete would now address the replacement generation.
        await saved.create();
        await original.rename(p.join(saved.path, 'sample'));
        await parent.rename(p.join(root.path, 'retired-parent'));
      } else {
        // The transfer stays with the physical parent across its rename.
        await parent.rename(saved.path);
      }
      await parent.create();
      await original.writeAsString('replacement');
      crossedBarrier = true;
    });
    expect(crossedBarrier, isTrue);
    expect(await original.readAsString(), 'replacement');
    expect(await File(p.join(saved.path, 'sample')).exists(), isFalse);
  });

  final posix = Platform.isLinux || Platform.isAndroid;
  test('POSIX startup admits LIVE through a search-only support ancestor',
      () async {
    final ancestor = Directory(p.join(temp.path, 'search-only'))..createSync();
    final support = Directory(p.join(ancestor.path, 'private'))..createSync();
    expect((await Process.run('chmod', ['0111', ancestor.path])).exitCode, 0);
    addTearDown(() async {
      expect((await Process.run('chmod', ['0700', ancestor.path])).exitCode, 0);
    });
    // Establish the effective permissions of the running UID. A privileged
    // process that can still list the directory cannot prove this regression.
    await expectLater(
        ancestor.list().drain<void>(), throwsA(isA<FileSystemException>()));
    final root = await BackupPreviewStaging.resolveRestoreRoot(support,
        Directory(p.join(support.path, 'development', 'runtime', 'restore')));
    final app = runtime(environmentRestoreRoot: root, admitLive: true);
    addTearDown(app.simulatePreviewProcessExitForTesting);
    final admitted = await app.recoverStartupIfNeeded();
    expect(admitted.blocked, isFalse);
    expect(admitted.failure, isNull);
    expect(File(p.join(root.path, 'journal-access.lock')).existsSync(), isTrue);
    expect(
        () => BackupNativeFiles.lock(p.join(root.path, 'live-admission.lock'),
            exclusive: true),
        throwsA(isA<BackupException>().having(
            (e) => e.failure, 'LIVE admission', BackupFailure.restoreBusy)));
  }, skip: !posix);

  for (final reoccupied in [false, true]) {
    test(
        'POSIX leaf transfer preserves a replacement link (reoccupied=$reoccupied)',
        () async {
      final parent = Directory(p.join(restoreRoot.path, 'staging', 'fixture'))
        ..createSync(recursive: true);
      final original = File(p.join(parent.path, 'sample'))
        ..writeAsStringSync('original');
      final saved = File(p.join(temp.path, 'saved'));
      final target = File(p.join(temp.path, 'external'))
        ..writeAsStringSync('external');
      final link = Link(original.path);
      await expectLater(
          BackupNativeFiles.remove(restoreRoot, original,
              afterBinding: () async {
            await original.rename(saved.path);
            await link.create(target.path);
          }, afterClaim: () async {
            if (reoccupied) await original.writeAsString('second arrival');
          }),
          throwsA(isA<BackupException>().having((e) => e.failure,
              'changed leaf', BackupFailure.storageUnavailable)));
      final relative = p.relative(original.path, from: restoreRoot.path);
      Future<Set<String>> retry() => BackupNativeFiles.withPreviewCleanup(
          restoreRoot, (cleanup) => cleanup.restorePending());
      if (reoccupied) {
        expect(await original.readAsString(), 'second arrival');
        expect(await retry(), {relative});
        final held = parent.listSync().whereType<Directory>().single;
        expect(Link(p.join(held.path, 'entry')).targetSync(), target.path);
        final other = runtime();
        await other.prepareRestore(await exportPackage());
        await other.simulatePreviewProcessExitForTesting();
        final safeStage = previewParent()
            .listSync()
            .whereType<Directory>()
            .singleWhere((directory) => !p.equals(directory.path, parent.path));
        final partial = await runtime().recoverStartupIfNeeded();
        expect(partial.blocked, isFalse);
        expect(partial.failure, BackupFailure.storageUnavailable);
        expect(await safeStage.exists(), isFalse);
        expect(await original.readAsString(), 'second arrival');
        final moved = await parent.rename(p.join(temp.path, 'moved-parent'));
        await parent.create();
        expect(await retry(), {relative});
        expect(parent.listSync(), isEmpty);
        await parent.delete();
        await moved.rename(parent.path);
        await original.rename(p.join(temp.path, 'kept-second'));
      }
      expect(await retry(), isEmpty);
      expect(await link.target(), target.path);
      expect(await saved.readAsString(), 'original');
      expect(await target.readAsString(), 'external');
    }, skip: !posix);
  }

  for (final transfer in ['file', 'directory', 'published file']) {
    test(
        'POSIX startup returns an interrupted $transfer before reclaiming its preview',
        () async {
      final owner = runtime();
      await owner.prepareRestore(await exportPackage());
      final stage = previewDirectory();
      final database =
          File(p.join(stage.path, BackupValues.databaseArchivePath));
      final digest = BackupFilesystem.sha256File(database.path);
      await owner.simulatePreviewProcessExitForTesting();
      final isDirectory = transfer == 'directory';
      final child = await previewProcess(isDirectory
          ? '--exit-after-directory-claim'
          : '--exit-after-posix-claim');
      final errors = child.stderr.transform(utf8.decoder).join();
      expect(await child.exitCode.timeout(const Duration(seconds: 30)), 0);
      expect(await errors, isEmpty);
      expect(database.existsSync(), isFalse);
      expect(
          restoreRoot.listSync().where((entry) => entry.path.endsWith('.held')),
          hasLength(1));
      final original = isDirectory ? database.parent : database;
      final relative = p.relative(original.path, from: restoreRoot.path);
      final claim = original.parent
          .listSync(followLinks: false)
          .whereType<Directory>()
          .singleWhere(
              (d) => p.basename(d.path).startsWith('.preview-transfer-'));
      final captured = p.join(claim.path, 'entry');
      Future<Set<String>> handback() => BackupNativeFiles.withPreviewCleanup(
          restoreRoot, (cleanup) => cleanup.restorePending());
      if (isDirectory) {
        // Even an empty arriving directory must survive a no-replace return.
        await database.parent.create();
        expect(await handback(), {relative});
        expect(await database.parent.list().isEmpty, isTrue);
        expect(
            BackupFilesystem.sha256File(
                p.join(captured, p.basename(database.path))),
            digest);
        await database.parent.delete();
      } else if (transfer == 'published file') {
        // A link to the same target is still a different directory entry.
        final other = await Link(original.path).create(captured);
        expect(await handback(), {relative});
        expect(await other.target(), captured);
        await other.delete();
        // Exact durable state after the old linkat return and before unlinkat.
        expect(
            (await Process.run('ln', [captured, original.path])).exitCode, 0);
        expect(FileSystemEntity.identicalSync(captured, original.path), isTrue);
      }
      if (transfer != 'file') {
        expect(await handback(), isEmpty);
        expect(BackupFilesystem.sha256File(database.path), digest);
        expect(claim.existsSync(), isFalse);
      }
      final result = await runtime().recoverStartupIfNeeded();
      expect(result.blocked, isFalse);
      expect(result.failure, isNull);
      expect(await previewParent().list().isEmpty, isTrue);
      expect(restoreRoot.listSync().whereType<Link>(), isEmpty);
      await expectLiveRestored();
    }, skip: !posix);
  }

  for (final phase in ['scan', 'sweep']) {
    test(
        'POSIX engine group exit releases an active $phase while its host lives',
        () async {
      final owner = runtime();
      await owner.prepareRestore(await exportPackage());
      await owner.simulatePreviewProcessExitForTesting();
      final peer = await admissionProcess();
      expect(await peer('hold-engine-$phase'), 'sweeping');
      final competing = await runtime().recoverStartupIfNeeded();
      expect(competing.blocked, isFalse);
      expect(competing.failure, BackupFailure.storageUnavailable);
      expect(restoreRoot.listSync().whereType<Link>(),
          hasLength(phase == 'scan' ? 0 : 1));
      expect(await peer('end-sweep'), 'ok');
      final next = await runtime().recoverStartupIfNeeded();
      expect(next.failure, isNull);
      expect(await previewParent().list().isEmpty, isTrue);
      expect(restoreRoot.listSync().whereType<Link>(), isEmpty);
      expect(await peer('try-writer'), 'ok');
      await expectLiveRestored();
    }, skip: !posix);
  }

  test('a different OS process retains its preview until it exits', () async {
    final child = await previewProcess(await exportPackage());
    final errors = child.stderr.transform(utf8.decoder).join();
    try {
      expect(
          await child.stdout
              .transform(utf8.decoder)
              .transform(const LineSplitter())
              .first
              .timeout(const Duration(seconds: 30)),
          'ready');
      final stage = previewDirectory();
      final db = File(p.join(stage.path, BackupValues.databaseArchivePath));
      final active = await runtime().recoverStartupIfNeeded();
      expect(active.blocked, isFalse);
      expect(active.failure, isNull);
      expect(await db.exists(), isTrue);
      child.stdin.writeln('exit');
      await child.stdin.close();
      expect(await child.exitCode.timeout(const Duration(seconds: 30)), 0);
      expect(await errors, isEmpty);
      final released = await runtime().recoverStartupIfNeeded();
      expect(released.failure, isNull);
      expect(released.recoveredJournalState, isNull);
      expect(await previewParent().list().isEmpty, isTrue);
    } finally {
      child.kill();
    }
  });

  test('duplicate receipts retain the stage while its OS owner is active',
      () async {
    final child = await previewProcess(await exportPackage());
    final replies = StreamIterator(
        child.stdout.transform(utf8.decoder).transform(const LineSplitter()));
    final errors = child.stderr.transform(utf8.decoder).join();
    try {
      expect(await replies.moveNext().timeout(const Duration(seconds: 30)),
          isTrue);
      expect(replies.current, 'ready');
      final stage = previewDirectory();
      final id = p.basename(stage.path);
      final digest = BackupFilesystem.sha256File(
          p.join(stage.path, BackupValues.manifestArchivePath));
      final second = File(p.join(stage.parent.path,
          'preview-v1-0-11111111-1111-4111-8111-111111111111-$id.owner'));
      await second.writeAsString('shiroha-preview-v1 $id $digest\n',
          flush: true);
      final stagedDb =
          File(p.join(stage.path, BackupValues.databaseArchivePath));
      final expected = BackupFilesystem.sha256File(stagedDb.path);
      expect((await runtime().recoverStartupIfNeeded()).blocked, isFalse);
      expect(BackupFilesystem.sha256File(stagedDb.path), expected);
      child.stdin.writeln('exit');
      await child.stdin.close();
      expect(await child.exitCode.timeout(const Duration(seconds: 30)), 0);
      expect(await errors, isEmpty);
      expect((await runtime().recoverStartupIfNeeded()).blocked, isFalse);
      expect(BackupFilesystem.sha256File(stagedDb.path), expected);
      await second.delete();
      expect((await runtime().recoverStartupIfNeeded()).failure, isNull);
      expect(await previewParent().list().isEmpty, isTrue);
    } finally {
      child.kill();
      await replies.cancel();
    }
  });

  test('two startups finishing the same released preview keep retry evidence',
      () async {
    final owner = runtime();
    await owner.prepareRestore(await exportPackage());
    await owner.simulatePreviewProcessExitForTesting();
    final first = await previewProcess();
    final errors = first.stderr.transform(utf8.decoder).join();
    try {
      expect(
          await first.stdout
              .transform(utf8.decoder)
              .transform(const LineSplitter())
              .first
              .timeout(const Duration(seconds: 30)),
          'ready');
      final other = await runtime().recoverStartupIfNeeded();
      expect(other.blocked, isFalse);
      expect(other.recoveredJournalState, isNull);
      if (other.failure == null) {
        expect(await previewParent().list().isEmpty, isTrue);
      } else {
        expect(other.failure, BackupFailure.storageUnavailable);
        expect(await previewParent().list().isEmpty, isFalse);
      }
      first.stdin.writeln('continue');
      await first.stdin.close();
      expect(await first.exitCode.timeout(const Duration(seconds: 30)),
          anyOf(0, 2));
      expect(await errors, isEmpty);
      expect((await runtime().recoverStartupIfNeeded()).failure, isNull);
      expect(await previewParent().list().isEmpty, isTrue);
      await expectLiveRestored();
    } finally {
      first.kill();
    }
  });

  test(
      'partial orphan cleanup stays retryable without claiming recovery or blocking LIVE',
      () async {
    final preparing = runtime();
    await preparing.prepareRestore(await exportPackage());
    final stage = previewDirectory();
    await preparing.simulatePreviewProcessExitForTesting();
    var deletes = 0;
    final messages = <String>[];
    LogWriter.setRecordHandler((record) {
      if (record.message == 'B0 startup recovery') {
        messages.add(record.data['status'] as String);
      }
    });
    addTearDown(() => LogWriter.setRecordHandler(null));
    final interrupted = await BackupRestoreCoordinator(
        operations: runtime(faults: _Faults(onBeforePreviewDelete: () async {
      if (++deletes == 2) throw const FileSystemException('cleanup');
    }))).recoverStartupIfNeeded();
    expect(deletes, 2);
    expect(interrupted.blocked, isFalse);
    expect(interrupted.failure, BackupFailure.storageUnavailable);
    expect(interrupted.recoveredJournalState, isNull);
    expect(messages, ['deferred']);
    expect(BackupRestoreMutationGate.instance.isMaintenance, isFalse);
    expect(await stage.exists(), isTrue);
    expect(
        await File(p.join(stage.path, BackupValues.manifestArchivePath))
            .exists(),
        isTrue);
    expect(await BackupJournalStore(keyRoot: restoreRoot).read(), isNull);
    final retry = await runtime().recoverStartupIfNeeded();
    expect(retry.failure, isNull);
    expect(await previewParent().list().isEmpty, isTrue);
    await expectLiveRestored();
  });

  test(
      'malformed, unreadable and rollback-failed journals retain orphan evidence',
      () async {
    final preparing = runtime();
    final package = await exportPackage();
    await preparing.prepareRestore(package);
    final stage = previewDirectory();
    await preparing.simulatePreviewProcessExitForTesting();
    final store = BackupJournalStore(keyRoot: restoreRoot);
    final journalFile = File(store.journalPath);
    await journalFile.create(recursive: true);
    await journalFile.writeAsString('{"version":999}');
    expect((await runtime().recoverStartupIfNeeded()).blocked, isTrue);
    expect(await journalFile.readAsString(), '{"version":999}');
    expect(await stage.exists(), isTrue);
    await journalFile.delete();
    final unreadable = Directory(store.journalPath)..createSync();
    final blocked = await runtime().recoverStartupIfNeeded();
    expect(blocked.blocked, isTrue);
    expect(blocked.failure, BackupFailure.journalInvalid);
    expect(await stage.exists(), isTrue);
    await unreadable.delete();
    final failing = runtime(
        faults: _Faults(
            onFilesReplaced: () async => throw StateError('swap'),
            onPermanentRollbackFailure: () async =>
                throw StateError('rollback')));
    await failing.prepareRestore(package);
    await expectLater(
        failing.commitPreparedRestore(), throwsA(isA<BackupException>()));
    final original = (await store.read())!;
    expect(original.state, RestoreJournalState.rollbackFailed);
    final terminal = await runtime().recoverStartupIfNeeded();
    expect(terminal.blocked, isTrue);
    expect(terminal.recoveredJournalState, RestoreJournalState.rollbackFailed);
    expect((await store.read())!.encode(), original.encode());
    for (final dir in [
      stage,
      Directory(store.resolveKey(original.stagingKey)),
      Directory(store.resolveKey(original.rollbackFilesKey))
    ]) {
      expect(await dir.exists(), isTrue);
    }
  });

  test('foreign entries and directory links in a preview are left in place',
      () async {
    final preparing = runtime();
    await preparing.prepareRestore(await exportPackage());
    final stage = previewDirectory();
    await preparing.simulatePreviewProcessExitForTesting();
    final foreign =
        File(p.join(stage.path, 'files', 'library', 'not-in-manifest'));
    await foreign.writeAsString('foreign');
    final target = Directory(p.join(temp.path, 'other-environment'))
      ..createSync();
    final sentinel = File(p.join(target.path, 'outside'))
      ..writeAsStringSync('keep');
    Future<void> linkDirectory(String name, String destination) async {
      if (Platform.isWindows) {
        final result = await Process.run('powershell', [
          '-NoProfile',
          '-Command',
          r'New-Item -ItemType Junction -Path $env:B0_TEST_LINK -Target $env:B0_TEST_TARGET | Out-Null'
        ], environment: {
          'B0_TEST_LINK': name,
          'B0_TEST_TARGET': destination
        });
        expect(result.exitCode, 0);
      } else {
        await Link(name).create(destination);
      }
    }

    final original = File(p.join(stage.path, BackupValues.databaseArchivePath));
    await runtime().recoverStartupIfNeeded();
    expect(await foreign.readAsString(), 'foreign');
    expect(await original.exists(), isTrue);
    await foreign.delete();
    final assets = Directory(p.join(stage.path, 'files', 'content_assets'));
    await assets.delete();
    await linkDirectory(assets.path, target.path);
    await runtime().recoverStartupIfNeeded();
    expect(await original.exists(), isTrue);
    expect(await sentinel.readAsString(), 'keep');
    await Link(assets.path).delete();
    final database = original.parent;
    final moved = Directory(p.join(temp.path, 'saved-stage-database'));
    final externalDb = File(p.join(target.path, 'shiroha.db'))
      ..writeAsStringSync('external');
    var substituted = false;
    final raced =
        await runtime(faults: _Faults(onBeforePreviewDelete: () async {
      if (substituted) return;
      substituted = true;
      await database.rename(moved.path);
      await linkDirectory(database.path, target.path);
    })).recoverStartupIfNeeded();
    expect(substituted, isTrue);
    expect(raced.failure, BackupFailure.storageUnavailable);
    expect(await externalDb.readAsString(), 'external');
    await Link(database.path).delete();
    await moved.rename(database.path);
    final realStaging =
        await previewParent().rename(p.join(target.path, 'staging'));
    await linkDirectory(previewParent().path, realStaging.path);
    await runtime().recoverStartupIfNeeded();
    expect(await original.exists(), isTrue);
    expect(await sentinel.readAsString(), 'keep');
    await Link(previewParent().path).delete();
    // A platform support-directory alias is legitimate. All lower environment
    // paths retain their own identities and a redirect below it is rejected.
    final alias = Directory(p.join(temp.path, 'support-alias'));
    await linkDirectory(alias.path, target.path);
    final canonical = await BackupPreviewStaging.resolveRestoreRoot(alias,
        Directory(p.join(alias.path, 'development', 'runtime', 'restore')));
    expect(
        p.equals(canonical.path,
            p.join(target.path, 'development', 'runtime', 'restore')),
        isTrue);
    final aliased = runtime(environmentRestoreRoot: canonical);
    final copy = p.join(temp.path, 'package.shiroha');
    await aliased.prepareRestore(copy);
    await aliased.simulatePreviewProcessExitForTesting();
    expect(
        (await runtime(environmentRestoreRoot: canonical)
                .recoverStartupIfNeeded())
            .failure,
        isNull);
    expect(await Directory(p.join(canonical.path, 'staging')).list().isEmpty,
        isTrue);
    final changedEnvironment = Directory(p.join(target.path, 'production'));
    await linkDirectory(
        changedEnvironment.path, p.join(target.path, 'development'));
    final redirected = await BackupPreviewStaging.resolveRestoreRoot(alias,
        Directory(p.join(alias.path, 'production', 'runtime', 'restore')));
    await expectLater(
        runtime(environmentRestoreRoot: redirected).prepareRestore(copy),
        throwsA(isA<BackupException>().having((e) => e.failure,
            'redirected prepare', BackupFailure.journalInvalid)));
    final rejected = await runtime(environmentRestoreRoot: redirected)
        .recoverStartupIfNeeded();
    expect(rejected.blocked, isTrue);
    expect(rejected.failure, BackupFailure.journalInvalid);
    await Link(changedEnvironment.path).delete();
    await Link(alias.path).delete();
  });
}
