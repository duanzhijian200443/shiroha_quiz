import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:shiroha_quiz/application/backup/backup_contracts.dart';
import 'package:shiroha_quiz/application/backup/backup_restore_coordinator.dart';
import 'package:shiroha_quiz/application/backup/backup_restore_gate.dart';
import 'package:shiroha_quiz/core/database/database_helper.dart';
import 'package:shiroha_quiz/data/repositories/backup_database_authority.dart';
import 'package:shiroha_quiz/data/repositories/backup_snapshot_repository.dart';
import 'package:shiroha_quiz/domain/backup/backup_failure.dart';
import 'package:shiroha_quiz/domain/backup/backup_manifest.dart';
import 'package:shiroha_quiz/services/backup/backup_archive_io.dart';
import 'package:shiroha_quiz/services/backup/android_backup_directory_export.dart';
import 'package:shiroha_quiz/services/backup/backup_disk_space.dart';
import 'package:shiroha_quiz/services/backup/backup_restore_runtime.dart';
import 'package:shiroha_quiz/services/file_library/managed_file_storage_adapter.dart';

final class _InfiniteDisk implements BackupDiskSpaceProbe {
  const _InfiniteDisk();
  @override
  Future<int?> availableBytes(String path) async => 1 << 40;
}

final class _PublishFailureFaults extends BackupFaultInjector {
  _PublishFailureFaults(this.expectedTempPath);

  final String expectedTempPath;
  bool observedVerifiedSibling = false;

  @override
  Future<void> beforeExportPublish() async {
    observedVerifiedSibling = File(expectedTempPath).existsSync();
    throw StateError('synthetic publish failure');
  }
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
  late BackupRestoreRuntime runtime;

  BackupRestoreRuntime buildRuntime({
    BackupFaultInjector faultInjector = const BackupFaultInjector(),
    String Function()? operationIdFactory,
  }) {
    final helper = DatabaseHelper.instance;
    final snapshots = BackupSnapshotRepository(databaseHelper: helper);
    return BackupRestoreRuntime(
      databaseAuthority: SqliteBackupDatabaseAuthority(
        databaseHelper: helper,
        snapshotRepository: snapshots,
      ),
      snapshotRepository: snapshots,
      managedFileStorage: storage,
      restoreRoot: restoreRoot,
      managedFilesRoot: managedRoot,
      diskSpaceProbe: const _InfiniteDisk(),
      faultInjector: faultInjector,
      operationIdFactory: operationIdFactory,
    );
  }

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('b0_export_');
    dbDir = Directory(p.join(temp.path, 'db'))..createSync(recursive: true);
    managedRoot = Directory(p.join(temp.path, 'managed'))
      ..createSync(recursive: true);
    restoreRoot = Directory(p.join(temp.path, 'restore'))
      ..createSync(recursive: true);
    await databaseFactory.setDatabasesPath(dbDir.path);
    storage = ManagedFileStorageAdapter(managedRoot: managedRoot);
    runtime = buildRuntime();
  });

  tearDown(() async {
    await DatabaseHelper.instance.close();
    if (await temp.exists()) {
      await temp.delete(recursive: true);
    }
  });

  Future<void> populate({required String apiKeySentinel}) async {
    final db = await DatabaseHelper.instance.database;
    await db.insert('ai_engines', <String, Object?>{
      'id': 'engine-1',
      'engine_type': 'text',
      'name': 'engine',
      'api_key': apiKeySentinel,
      'base_url': 'https://example.invalid',
      'model_name': 'm',
      'temperature': 0.7,
      'reasoning_effort': '',
      'is_active': 0,
    });
    await db.insert('library_files', <String, Object?>{
      'file_id': 'file-1',
      'display_name': 'notes.txt',
      'mime_type': 'text/plain',
      'size_bytes': 6,
      'sha256':
          '6ca13d52ca70c883e0f0bb101e425a89e8624de51db2d2392593af6a84118090',
      'storage_key': 'library/file-1',
      'created_at': 1,
    });
    await db.insert('parsed_artifact_heads', <String, Object?>{
      'file_id': 'file-1',
      'last_revision': 1,
    });
    await db.insert('parsed_artifacts', <String, Object?>{
      'file_id': 'file-1',
      'artifact_id': 'artifact-1',
      'revision': 1,
      'source_sha256':
          '6ca13d52ca70c883e0f0bb101e425a89e8624de51db2d2392593af6a84118090',
      'cache_key_version': 1,
      'cache_fingerprint': 'fp',
      'parser_route': 'txt',
      'parser_version': '1',
      'options_schema_version': 1,
      'payload_schema_version': 1,
      'storage_key': 'artifacts/artifact-1',
      'payload_sha256': 'a' * 64,
      'size_bytes': 2,
      'published_at': 1,
    });
    await db.insert('retrieval_index_builds', <String, Object?>{
      'build_id': 'build-1',
      'file_id': 'file-1',
      'artifact_id': 'artifact-1',
      'revision': 1,
      'payload_digest': 'b' * 64,
      'chunker_version': '1',
      'lexical_projection_version': '1',
      'chunk_count': 1,
      'chunk_digest': 'c' * 64,
    });
    await db.insert('retrieval_index_heads', <String, Object?>{
      'file_id': 'file-1',
      'build_id': 'build-1',
    });
    await db.insert('retrieval_chunks', <String, Object?>{
      'chunk_id': 'chunk-1',
      'build_id': 'build-1',
      'ordinal': 0,
      'kind': 'paragraph',
      'locator': '0',
      'safe_heading': 'h',
      'heading': 'h',
      'body': 'body',
      'safe_content': 'safe',
      'content_hash': 'd' * 64,
      'part_ordinal': 0,
      'window_ordinal': 0,
    });
    await db.insert('import_tasks', <String, Object?>{
      'id': 'import-1',
      'title': 'task',
      'status': 1,
      'progress_text': 'progress',
      'percent': 0.5,
      'error_msg': 'err',
      'parsed_data': 'parsedData sentinel',
      'bank_name': '默认题库',
      'folder_name': null,
      'created_at': 1,
      'completed_at': null,
      'source_type': 'txt',
      'pending_chunks': 'pending sentinel',
      'failed_chunks': 'failed sentinel',
      'warnings': 'warn',
      'diagnostics': 'diagnostic sentinel',
    });
  }

  test('export produces sanitized package and leaves live DB unchanged',
      () async {
    const apiKeySentinel = 'SECRET_API_KEY_SENTINEL';
    await populate(apiKeySentinel: apiKeySentinel);

    final sourceBytes = 'abc123'.codeUnits;
    final source = File(p.join(temp.path, 'source.txt'));
    await source.writeAsBytes(sourceBytes, flush: true);
    await storage.copyIntoManagedStorage(
      externalPath: source.path,
      storageKey: 'library/file-1',
    );

    final packagePath = p.join(temp.path, 'out', 'backup.shiroha');
    final summary = await runtime.exportTo(packagePath);

    expect(summary.fileName, 'backup.shiroha');
    expect(summary.fileCount, 1);

    final manifest = await BackupArchiveIo.readManifestOnly(packagePath);
    expect(manifest.managedFiles.single.fileId, 'file-1');
    expect(manifest.managedFiles.single.sizeBytes, 6);

    final extracted = await BackupArchiveIo.extractAndValidate(
      packagePath: packagePath,
      stagingRoot: p.join(temp.path, 'verify'),
    );
    expect(
      File(p.join(extracted.managedFilesRoot, 'file-1')).readAsBytesSync(),
      sourceBytes,
    );

    final probe = await databaseFactory.openDatabase(extracted.databasePath);
    try {
      final engine = (await probe.query('ai_engines')).single;
      expect(engine['api_key'], '');

      final scrubbedTables = <String>[
        'parsed_artifacts',
        'parsed_artifact_heads',
        'retrieval_index_builds',
        'retrieval_index_heads',
        'retrieval_chunks',
        'retrieval_chunks_fts',
        'import_tasks',
      ];
      for (final table in scrubbedTables) {
        final rows = await probe.query(table);
        expect(rows, isEmpty, reason: table);
      }
      final library = (await probe.query('library_files')).single;
      expect(library['storage_key'], 'library/file-1');
    } finally {
      await probe.close();
    }

    final live = await DatabaseHelper.instance.database;
    final liveEngine = (await live.query('ai_engines')).single;
    expect(liveEngine['api_key'], apiKeySentinel);
  });

  test(
      'Android keeps the verified B0 copy across cancellation, lost receipt and manual retry',
      () async {
    await populate(apiKeySentinel: 'SYNTHETIC_B0_KEY');
    final original = File(p.join(temp.path, 'source'))
      ..writeAsStringSync('abc123');
    await storage.copyIntoManagedStorage(
        externalPath: original.path, storageKey: 'library/file-1');
    const channel = MethodChannel('shiroha/backup_directory_export');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const id = '00000000-0000-4000-8000-000000000001';
    final privateFile = File(p.join(temp.path, 'private', '$id.shiroha'));
    const nextId = '00000000-0000-4000-8000-000000000009';
    final nextPrivateFile =
        File(p.join(temp.path, 'private', '$nextId.shiroha'));
    const first = 'shiroha_backup_00000000-0000-4000-8000-000000000002.shiroha';
    const second =
        'shiroha_backup_00000000-0000-4000-8000-000000000003 (1).shiroha';
    var state = 'generated';
    var sealed = false;
    var picked = false;
    var attempts = 0;
    var preparations = 0;
    final publishedNames = <String>[];
    Map<String, Object?> view() => {
          'id': id,
          'state': state,
          'name': state == 'confirmed' ? second : null
        };
    messenger.setMockMethodCallHandler(channel, (call) async {
      final args = call.arguments as Map;
      expect(args['profile'], 'development');
      switch (call.method) {
        case 'status':
          return privateFile.existsSync() ? view() : null;
        case 'reserve':
          expect(BackupRestoreMutationGate.instance.isMaintenance, isTrue);
          if (args['id'] == null && state == 'confirmed') {
            return {
              'id': nextId,
              'state': 'generated',
              'path': nextPrivateFile.path,
              'exists': false,
              'sealed': false,
            };
          }
          if (privateFile.existsSync()) expect(args['id'], id);
          return {
            ...view(),
            'path': privateFile.path,
            'exists': privateFile.existsSync(),
            'sealed': sealed
          };
        case 'prepared':
          preparations++;
          sealed = true;
          return true;
        case 'select':
          expect(BackupRestoreMutationGate.instance.isMaintenance, isFalse);
          return picked;
        case 'publish':
          final size = await privateFile.length();
          expect(args.keys,
              unorderedEquals(['token', 'size', 'requiredSpace', 'profile']));
          expect(args['size'], size);
          expect(args['requiredSpace'],
              size + BackupFreeSpacePolicy.workingReserve(size));
          state = 'unconfirmed';
          final name = attempts++ == 0 ? first : second;
          await privateFile.copy(p.join(temp.path, name));
          publishedNames.add(name);
          if (name == first) throw PlatformException(code: 'unconfirmed');
          return name;
        case 'confirm':
          state = 'confirmed';
          return view();
        case 'close':
          return null;
      }
      fail('unexpected native action');
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    BackupRestoreCoordinator reopen() => BackupRestoreCoordinator(
        operations: runtime,
        createDirectoryExport: () =>
            AndroidBackupDirectoryExport(profile: 'development'));
    final generation = reopen().beginDirectoryExport()!;
    expect(
        (await generation.prepare(null)).stage, DirectoryBackupStage.generated);
    expect(await generation.select(), isFalse);
    await generation.close();
    expect(publishedNames, isEmpty);
    final bytes = await privateFile.readAsBytes();
    // Any regeneration from LIVE would now fail B0's managed-file integrity check.
    await storage.resolveManagedFile('library/file-1').delete();
    picked = true;
    final interrupted = reopen().beginDirectoryExport()!;
    await interrupted.prepare(id);
    expect(await interrupted.select(), isTrue);
    await expectLater(
        interrupted.deliver(),
        throwsA(isA<BackupException>().having(
            (e) => e.failure, 'failure', BackupFailure.exportUnconfirmed)));
    await interrupted.close();
    final resumedCoordinator = reopen();
    final saved = await resumedCoordinator.retainedDirectoryBackup();
    expect(saved?.id, id);
    expect(saved?.stage, DirectoryBackupStage.unconfirmed);
    expect(await privateFile.readAsBytes(), bytes);
    final retry = resumedCoordinator.beginDirectoryExport()!;
    await retry.prepare(saved!.id);
    expect(await retry.select(), isTrue);
    final delivered = await retry.deliver();
    await retry.close();
    expect(delivered.stage, DirectoryBackupStage.confirmed);
    expect(delivered.fileName, second);
    expect(preparations, 1);
    expect(publishedNames, [first, second]);
    expect(await File(p.join(temp.path, first)).readAsBytes(), bytes);
    expect(await privateFile.readAsBytes(), bytes);
    final fresh = reopen().beginDirectoryExport()!;
    await expectLater(
        fresh.prepare(null),
        throwsA(isA<BackupException>().having(
            (e) => e.failure, 'failure', BackupFailure.integrityMismatch)));
    await fresh.close();
    expect(nextPrivateFile.existsSync(), isFalse);
    expect((await reopen().retainedDirectoryBackup())?.id, id);
    expect(await privateFile.readAsBytes(), bytes);
    expect(preparations, 1);
    expect(publishedNames, [first, second]);
    final decoded = await BackupArchiveIo.extractAndValidate(
        packagePath: p.join(temp.path, second),
        stagingRoot: p.join(temp.path, 'verify'));
    expect(File(p.join(decoded.managedFilesRoot, 'file-1')).readAsStringSync(),
        'abc123');
    final db = await databaseFactory.openDatabase(decoded.databasePath);
    try {
      expect((await db.query('ai_engines')).single['api_key'], '');
      expect(await db.query('import_tasks'), isEmpty);
    } finally {
      await db.close();
    }
    final live = await DatabaseHelper.instance.database;
    expect(
        (await live.query('ai_engines')).single['api_key'], 'SYNTHETIC_B0_KEY');
  });

  test('existing destination survives a verified sibling publish failure',
      () async {
    await populate(apiKeySentinel: 'SECRET_API_KEY_SENTINEL');
    final source = File(p.join(temp.path, 'source.txt'));
    await source.writeAsBytes('abc123'.codeUnits, flush: true);
    await storage.copyIntoManagedStorage(
      externalPath: source.path,
      storageKey: 'library/file-1',
    );

    final destination = p.join(temp.path, 'out', 'backup.shiroha');
    await File(destination).parent.create(recursive: true);
    await File(destination).writeAsString('OLD_SENTINEL', flush: true);
    final expectedTemp = p.join(
      p.dirname(destination),
      'backup.shiroha.publish-test.tmp',
    );
    final faults = _PublishFailureFaults(expectedTemp);
    final publishing = buildRuntime(
      faultInjector: faults,
      operationIdFactory: () => 'publish-test',
    );

    await expectLater(
      publishing.exportTo(destination),
      throwsA(isA<StateError>()),
    );
    expect(await File(destination).readAsString(), 'OLD_SENTINEL');
    expect(faults.observedVerifiedSibling, isTrue);
    expect(p.dirname(expectedTemp), p.dirname(destination));
    expect(File(expectedTemp).existsSync(), isFalse);
    expect(
      File('$destination.publish-test.bak').existsSync(),
      isFalse,
    );
  });

  test('missing managed original fails export with no final package', () async {
    await populate(apiKeySentinel: 'SECRET_API_KEY_SENTINEL');
    final packagePath = p.join(temp.path, 'out', 'backup.shiroha');
    await expectLater(
      runtime.exportTo(packagePath),
      throwsA(isA<BackupException>().having(
        (e) => e.failure,
        'failure',
        BackupFailure.integrityMismatch,
      )),
    );
    expect(File(packagePath).existsSync(), isFalse);
  });

  test('mutated managed original fails export', () async {
    await populate(apiKeySentinel: 'SECRET_API_KEY_SENTINEL');
    final source = File(p.join(temp.path, 'source.txt'));
    await source.writeAsBytes('abc123'.codeUnits, flush: true);
    await storage.copyIntoManagedStorage(
      externalPath: source.path,
      storageKey: 'library/file-1',
    );
    await storage.resolveManagedFile('library/file-1').writeAsBytes(
          'mutated'.codeUnits,
          flush: true,
        );

    await expectLater(
      runtime.exportTo(p.join(temp.path, 'backup.shiroha')),
      throwsA(isA<BackupException>().having(
        (e) => e.failure,
        'failure',
        BackupFailure.integrityMismatch,
      )),
    );
  });
}
