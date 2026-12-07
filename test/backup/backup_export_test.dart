import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:shiroha_quiz/application/backup/backup_contracts.dart';
import 'package:shiroha_quiz/application/backup/backup_restore_coordinator.dart';
import 'package:shiroha_quiz/application/backup/backup_restore_gate.dart';
import 'package:shiroha_quiz/core/database/database_helper.dart';
import 'package:shiroha_quiz/core/observability/log_record.dart';
import 'package:shiroha_quiz/core/observability/log_writer.dart';
import 'package:shiroha_quiz/core/observability/trace_context.dart';
import 'package:shiroha_quiz/data/repositories/backup_database_authority.dart';
import 'package:shiroha_quiz/data/repositories/backup_snapshot_repository.dart';
import 'package:shiroha_quiz/data/repositories/settings_repository.dart';
import 'package:shiroha_quiz/domain/backup/backup_failure.dart';
import 'package:shiroha_quiz/domain/backup/backup_manifest.dart';
import 'package:shiroha_quiz/services/backup/backup_archive_io.dart';
import 'package:shiroha_quiz/services/backup/android_backup_directory_export.dart';
import 'package:shiroha_quiz/services/backup/backup_disk_space.dart';
import 'package:shiroha_quiz/services/backup/backup_restore_runtime.dart';
import 'package:shiroha_quiz/services/file_library/managed_file_storage_adapter.dart';

import 'support/export_file_probe.dart';

final class _UndeletableWorkspace extends Fake implements Directory {
  _UndeletableWorkspace(this.directory);

  final Directory directory;
  final error = StateError('synthetic workspace deletion failure');
  var deleteAttempts = 0;

  @override
  String get path => directory.path;
  @override
  Future<Directory> create({bool recursive = false}) async {
    await directory.create(recursive: recursive);
    return this;
  }

  @override
  Future<bool> exists() => directory.exists();
  @override
  Future<FileSystemEntity> delete({bool recursive = false}) async {
    deleteAttempts++;
    throw error;
  }
}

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

final class _PrivateArchive {
  _PrivateArchive(this.id, Directory root)
      : file = File(p.join(root.path, '$id.shiroha')),
        candidate = File(p.join(root.path, '$id.building'));
  final String id;
  final File file;
  final File candidate;
  String stage = 'generated';
  String? name;
  Map<String, Object?> get view =>
      {'id': id, 'state': stage, 'name': name, 'createdAt': 42};
}

final class _HeldPrivateWriter extends BackupFaultInjector {
  final entered = Completer<void>();
  final finish = Completer<void>();
  @override
  Future<void> beforeExportPublish() async {
    entered.complete();
    await finish.future;
  }
}

final class _DirectoryPlatform {
  _DirectoryPlatform(this.root);
  final Directory root;
  final archives = <String, _PrivateArchive>{};
  final owners = <String, _PrivateArchive>{};
  final replacements = <String, String>{};
  final documents = <String>[];
  final confirms = <String>[];
  int created = 0;
  int reserved = 0;
  bool pick = true;
  bool failPublish = false;
  Completer<String>? withheldPublish;
  Completer<void>? enteredPublish;
  Completer<void>? allowDrain;
  Completer<void>? enteredDrain;
  Completer<void>? wrongProof;
  int closeCalls = 0;

  String id(int value) =>
      '00000000-0000-4000-8000-${value.toString().padLeft(12, '0')}';

  Future<Object?> handle(MethodCall call) async {
    final args = call.arguments as Map;
    final token = args['token'] as String;
    expect(args['profile'], 'development');
    switch (call.method) {
      case 'status':
        return [for (final archive in archives.values) archive.view];
      case 'reserve':
        expect(BackupRestoreMutationGate.instance.isMaintenance, isTrue);
        reserved++;
        final requested = args['id'];
        final archive = requested == null
            ? _PrivateArchive(id(++created), root)
            : archives[requested]!;
        owners[token] = archive;
        if (args['replace'] case final String oldId) {
          replacements[token] = oldId;
        }
        return {
          ...archive.view,
          'path': archive.file.path,
          'buildPath': archive.candidate.path,
          'exists': archive.file.existsSync(),
          'sealed': archive.file.existsSync()
        };
      case 'prepared':
        final archive = owners[token]!;
        await archive.candidate.rename(archive.file.path);
        archives[archive.id] = archive;
        if (replacements[token] case final String oldId) {
          await archives.remove(oldId)!.file.delete();
        }
        return true;
      case 'select':
        expect(BackupRestoreMutationGate.instance.isMaintenance, isFalse);
        return pick;
      case 'publish':
        final archive = owners[token]!;
        final size = await archive.file.length();
        expect(args.keys,
            unorderedEquals(['token', 'size', 'requiredSpace', 'profile']));
        expect(args['size'], size);
        expect(args['requiredSpace'],
            size + BackupFreeSpacePolicy.workingReserve(size));
        archive.stage = 'unconfirmed';
        final name = 'shiroha_backup_${id(documents.length + 100)} (1).shiroha';
        documents.add(name);
        await archive.file.copy(p.join(root.path, name));
        if (enteredPublish case final entered?) {
          enteredPublish = null;
          entered.complete();
        }
        final held = withheldPublish;
        if (held != null) return held.future;
        if (failPublish) throw PlatformException(code: 'unconfirmed');
        return name;
      case 'confirm':
        final archive = owners[token]!;
        confirms.add(token);
        archive.stage = 'confirmed';
        archive.name = documents.last;
        return archive.view;
      case 'close':
        closeCalls++;
        if (enteredDrain case final entered?) {
          enteredDrain = null;
          entered.complete();
        }
        final fence = allowDrain;
        if (fence != null) await fence.future;
        owners.remove(token);
        if (wrongProof case final mismatched?) {
          wrongProof = null;
          mismatched.complete();
          return {
            'token': 'wrong-owner',
            'profile': 'development',
            'drained': true
          };
        }
        return {'token': token, 'profile': 'development', 'drained': true};
    }
    fail('unexpected native action');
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

  const directoryChannel = MethodChannel('shiroha/backup_directory_export');
  void directoryHandler(Future<Object?> Function(MethodCall)? handler) {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(directoryChannel, handler);
    addTearDown(
        () => messenger.setMockMethodCallHandler(directoryChannel, null));
  }

  _DirectoryPlatform platform() {
    final backend = _DirectoryPlatform(temp);
    directoryHandler(backend.handle);
    return backend;
  }

  BackupRestoreCoordinator android() => BackupRestoreCoordinator(
      operations: runtime,
      createDirectoryExport: () =>
          AndroidBackupDirectoryExport(profile: 'development'));

  Matcher failsWith(BackupFailure failure) => throwsA(isA<BackupException>()
      .having((error) => error.failure, 'failure', failure));

  Future<void> checkPersistenceAndBackup(
      BackupRestoreCoordinator coordinator) async {
    await SettingsRepository().setAppTheme('dark');
    expect(await SettingsRepository().getAppTheme(), 'dark');
    final path = p.join(temp.path, 'after-reserve.shiroha');
    await coordinator.exportTo(path);
    expect((await coordinator.inspectPackage(path)).fileCount, 0);
  }

  test(
      'an unregistered initial MethodChannel releases B0 with its original failure',
      () async {
    directoryHandler(null);
    final coordinator = android();
    final request = coordinator.beginDirectoryExport()!;
    await expectLater(
        request.prepare(null), failsWith(BackupFailure.storageUnavailable));
    await request.close();
    expect(coordinator.isBusy, isFalse);
    expect(temp.listSync().whereType<File>(), isEmpty);
    await checkPersistenceAndBackup(coordinator);
    final backend = platform();
    expect(await coordinator.retainedDirectoryBackups(), isEmpty);
    expect(backend.closeCalls, 0);
    final unknownProfile = AndroidBackupDirectoryExport(profile: 'unknown');
    await expectLater(
        unknownProfile.prepare(null, (_) => fail('unexpected private writer')),
        failsWith(BackupFailure.canceled));
    await unknownProfile.close();
    expect(backend.reserved, 0);
  });

  test('a matching pre-owner rejection settles a concurrent close and reopen',
      () async {
    final entered = Completer<Map>();
    final reject = Completer<void>();
    final closing = Completer<void>();
    final lateClose = Completer<Object?>();
    var closeCalls = 0;
    directoryHandler((call) async {
      final args = call.arguments as Map;
      switch (call.method) {
        case 'reserve':
          entered.complete(args);
          await reject.future;
          throw PlatformException(code: 'unsupportedPlatform', details: {
            'token': args['token'],
            'profile': args['profile'],
            'reserve': 'notAdmitted',
          });
        case 'close':
          if (++closeCalls == 1) closing.complete();
          return lateClose.future;
        case 'status':
          return [];
      }
      fail('unexpected platform action');
    });
    final coordinator = android();
    final request = coordinator.beginDirectoryExport()!;
    final preparing = expectLater(request.prepare(null),
        failsWith(BackupFailure.unsupportedExportPlatform));
    final original = await entered.future;
    final firstClose = request.close();
    await closing.future;
    final reopening = coordinator.retainedDirectoryBackups();
    expect(coordinator.isBusy, isTrue);
    reject.complete();
    await preparing;
    await firstClose;
    expect(await reopening, isEmpty);
    expect(lateClose.isCompleted, isFalse);
    final settledCalls = closeCalls;
    await request.close();
    expect(await coordinator.retainedDirectoryBackups(), isEmpty);
    expect(closeCalls, settledCalls);
    lateClose.complete({
      'token': original['token'],
      'profile': original['profile'],
      'drained': true
    });
    await checkPersistenceAndBackup(coordinator);
  });

  test(
      'a matching settled provisional slot returns the capacity failure without another drain',
      () async {
    final calls = <String>[];
    directoryHandler((call) async {
      calls.add(call.method);
      final args = call.arguments as Map;
      if (call.method == 'reserve') {
        throw PlatformException(code: 'retentionFull', details: {
          'token': args['token'],
          'profile': args['profile'],
          'reserve': 'settled',
        });
      }
      fail('unexpected platform action');
    });
    final coordinator = android();
    final request = coordinator.beginDirectoryExport()!;
    await expectLater(
        request.prepare(null), failsWith(BackupFailure.exportRetentionFull));
    await request.close();
    expect(calls, ['reserve']);
    await checkPersistenceAndBackup(coordinator);
  });

  test('unqualified and mismatched reserve refusals require the original fence',
      () async {
    final coordinator = android();
    for (final (code, expected, mismatch) in [
      ('busy', BackupFailure.restoreBusy, ''),
      ('storage', BackupFailure.storageUnavailable, 'token'),
      ('canceled', BackupFailure.canceled, 'profile'),
      (
        'unsupportedPlatform',
        BackupFailure.unsupportedExportPlatform,
        'reserve'
      ),
    ]) {
      final closing = Completer<void>();
      final release = Completer<void>();
      directoryHandler((call) async {
        final args = call.arguments as Map;
        if (call.method == 'reserve') {
          throw PlatformException(
              code: code,
              details: mismatch.isEmpty
                  ? null
                  : {
                      'token': args['token'],
                      'profile': args['profile'],
                      'reserve': 'settled',
                      mismatch: 'wrong',
                    });
        }
        if (call.method == 'close') {
          closing.complete();
          await release.future;
          return {
            'token': args['token'],
            'profile': args['profile'],
            'drained': true
          };
        }
        fail('unexpected platform action');
      });
      final request = coordinator.beginDirectoryExport()!;
      final preparing = expectLater(request.prepare(null), failsWith(expected));
      await closing.future;
      await expectLater(SettingsRepository().setAppTheme('dark'),
          failsWith(BackupFailure.restoreBlocked));
      await expectLater(coordinator.inspectPackage('synthetic'),
          failsWith(BackupFailure.restoreBusy));
      release.complete();
      await preparing;
      await request.close();
    }
    await checkPersistenceAndBackup(coordinator);
  });

  test(
      'a lost initial reserve reply requires a matching drain and cannot start a late writer',
      () async {
    final backend = _DirectoryPlatform(temp);
    final entered = Completer<void>();
    final lateReserve = Completer<void>();
    directoryHandler((call) async {
      final reply = await backend.handle(call);
      if (call.method == 'reserve' && !entered.isCompleted) {
        entered.complete();
        await lateReserve.future;
      }
      return reply;
    });
    final coordinator = android();
    final first = coordinator.beginDirectoryExport()!;
    final preparing =
        expectLater(first.prepare(null), failsWith(BackupFailure.canceled));
    await entered.future;
    final wrong = backend.wrongProof = Completer<void>();
    final closing = first.close();
    await wrong.future;
    await expectLater(SettingsRepository().setAppTheme('dark'),
        failsWith(BackupFailure.restoreBlocked));
    await expectLater(coordinator.inspectPackage('synthetic'),
        failsWith(BackupFailure.restoreBusy));
    expect(await coordinator.retainedDirectoryBackups(), isEmpty);
    await preparing;
    await closing;
    expect(backend.closeCalls, 2);
    expect(lateReserve.isCompleted, isFalse);
    final next = coordinator.beginDirectoryExport()!;
    final fresh = await next.prepare(null);
    await expectLater(next.prepare(null), failsWith(BackupFailure.restoreBusy));
    expect(backend.reserved, 2);
    lateReserve.complete();
    await Future<void>.delayed(Duration.zero);
    expect(backend.archives.keys, [fresh.id]);
    expect(backend.owners.values.single.id, fresh.id);
    expect(
        temp.listSync().whereType<File>().map((file) => p.extension(file.path)),
        ['.shiroha']);
    await next.close();
    await checkPersistenceAndBackup(coordinator);
  });

  test(
      'a missing method after reserve keeps B0 until the original writer is drained',
      () async {
    final backend = _DirectoryPlatform(temp);
    directoryHandler((call) async {
      if (call.method == 'prepared') throw MissingPluginException();
      return backend.handle(call);
    });
    final reached = backend.enteredDrain = Completer<void>();
    final release = backend.allowDrain = Completer<void>();
    final coordinator = android();
    final request = coordinator.beginDirectoryExport()!;
    final preparing = expectLater(
        request.prepare(null), failsWith(BackupFailure.storageUnavailable));
    await reached.future;
    expect(backend.owners.values.single.candidate.existsSync(), isTrue);
    await expectLater(SettingsRepository().setAppTheme('dark'),
        failsWith(BackupFailure.restoreBlocked));
    release.complete();
    await preparing;
    await request.close();
    await checkPersistenceAndBackup(coordinator);
  });

  test(
      'new snapshots preserve distinct LIVE contents and exact manual retry with safe OBS evidence',
      () async {
    await populate(apiKeySentinel: 'SYNTHETIC_B0_KEY');
    final original = File(p.join(temp.path, 'source'))
      ..writeAsStringSync('abc123');
    await storage.copyIntoManagedStorage(
        externalPath: original.path, storageKey: 'library/file-1');
    final backend = platform();
    final logs = <LogRecord>[];
    LogWriter.setRecordHandler(logs.add);
    addTearDown(() => LogWriter.setRecordHandler(null));
    final coordinator = android();
    final first = coordinator.beginDirectoryExport()!;
    final old = await first.prepare(null);
    backend.pick = false;
    expect(await first.select(), isFalse);
    await first.close();
    final oldFile = backend.archives[old.id]!.file;
    final oldBytes = await oldFile.readAsBytes();
    final live = await DatabaseHelper.instance.database;
    await live.update('ai_engines', {'name': 'changed-live-name'},
        where: 'id = ?', whereArgs: ['engine-1']);

    final second = coordinator.beginDirectoryExport()!;
    final recent = await second.prepare(null);
    await second.close();
    expect(recent.id, isNot(old.id));
    expect((await android().retainedDirectoryBackups()).map((e) => e.id),
        [old.id, recent.id]);
    final newFile = backend.archives[recent.id]!.file;
    final newBytes = await newFile.readAsBytes();
    expect(newBytes, isNot(oldBytes));
    for (final item in [(oldFile, 'engine'), (newFile, 'changed-live-name')]) {
      final decoded = await BackupArchiveIo.extractAndValidate(
          packagePath: item.$1.path,
          stagingRoot: p.join(temp.path, 'checked-${item.$2}'));
      expect(
          File(p.join(decoded.managedFilesRoot, 'file-1')).readAsStringSync(),
          'abc123');
      final db = await databaseFactory.openDatabase(decoded.databasePath);
      try {
        final row = (await db.query('ai_engines')).single;
        expect(row['name'], item.$2);
        expect(row['api_key'], '');
        expect(await db.query('import_tasks'), isEmpty);
      } finally {
        await db.close();
      }
    }
    expect(
        (await live.query('ai_engines')).single['api_key'], 'SYNTHETIC_B0_KEY');

    // A failed fresh snapshot at capacity must leave both earlier generations intact.
    await storage.resolveManagedFile('library/file-1').delete();
    final failed = coordinator.beginDirectoryExport()!;
    await expectLater(
        failed.prepare(null, replaceId: recent.id),
        throwsA(isA<BackupException>().having(
            (e) => e.failure, 'failure', BackupFailure.integrityMismatch)));
    await failed.close();
    expect(await oldFile.readAsBytes(), oldBytes);
    expect(await newFile.readAsBytes(), newBytes);
    backend.pick = true;
    backend.failPublish = true;
    final interrupted = coordinator.beginDirectoryExport()!;
    await interrupted.prepare(old.id);
    expect(await interrupted.select(), isTrue);
    await expectLater(
        interrupted.deliver(),
        throwsA(isA<BackupException>().having(
            (e) => e.failure, 'failure', BackupFailure.exportUnconfirmed)));
    await interrupted.close();
    expect((await android().retainedDirectoryBackups()).first.stage,
        DirectoryBackupStage.unconfirmed);
    backend.failPublish = false;
    final retry = android().beginDirectoryExport()!;
    await retry.prepare(old.id);
    expect(await retry.select(), isTrue);
    final verified = await retry.deliver();
    await retry.close();
    expect(backend.documents.toSet().length, 2);
    expect(verified.fileName, backend.documents.last);
    for (final name in backend.documents) {
      expect(await File(p.join(temp.path, name)).readAsBytes(), oldBytes);
    }
    final records = logs.where((r) => r.module == 'Backup').toList();
    expect(records.map((r) => r.data['stage']), [
      'private_generated',
      'private_generated',
      'private_prepare',
      'private_reused',
      'external_unconfirmed',
      'private_reused',
      'external_confirmed'
    ]);
    expect(records.first.data['fileCount'], 1);
    expect(records.first.data['byteCount'], isA<int>());
    expect(
        records
            .where((r) => r.data['stage'] == 'external_unconfirmed')
            .single
            .data['failureCode'],
        'exportUnconfirmed');
    for (final record in records) {
      expect(record.operationKind, TraceOperationKind.backupExport);
      expect(record.correlationId, startsWith('OBS-'));
      expect(
          record.data.keys,
          everyElement(isIn(
              ['stage', 'status', 'fileCount', 'byteCount', 'failureCode'])));
      final wire = record.toJson().toString();
      for (final secret in [
        temp.path,
        old.id,
        recent.id,
        'SYNTHETIC_B0_KEY',
        'changed-live-name',
        'content://',
        ...backend.documents
      ]) {
        expect(wire, isNot(contains(secret)));
      }
    }
  });

  test(
      'a token-bound native drain releases a withheld delivery and isolates late replies',
      () async {
    final backend = platform();
    final coordinator = android();
    final first = coordinator.beginDirectoryExport()!;
    final selected = await first.prepare(null);
    expect(await first.select(), isTrue);
    final withheld = backend.withheldPublish = Completer<String>();
    final entered = backend.enteredPublish = Completer<void>();
    final blocked = expectLater(
        first.deliver(),
        throwsA(isA<BackupException>().having(
            (e) => e.failure, 'failure', BackupFailure.exportUnconfirmed)));
    await entered.future;
    final oldName = backend.documents.single;
    final drain = backend.allowDrain = Completer<void>();
    final reached = backend.enteredDrain = Completer<void>();
    final wrong = backend.wrongProof = Completer<void>();
    final closing = first.close();
    await reached.future;
    expect(coordinator.isBusy, isTrue);
    await expectLater(
        coordinator.inspectPackage(backend.archives[selected.id]!.file.path),
        throwsA(isA<BackupException>()
            .having((e) => e.failure, 'failure', BackupFailure.restoreBusy)));
    drain.complete();
    await wrong.future;
    await Future<void>.delayed(Duration.zero);
    expect(coordinator.isBusy, isTrue);
    // Reopen independently rejoins the original token on the current channel.
    final reopening = coordinator.retainedDirectoryBackups();
    await closing;
    await blocked;
    await reopening;
    expect(withheld.isCompleted, isFalse);
    expect(coordinator.isBusy, isFalse);
    final saved = (await coordinator.retainedDirectoryBackups()).single;
    expect(saved.stage, DirectoryBackupStage.unconfirmed);
    await coordinator.inspectPackage(backend.archives[selected.id]!.file.path);
    backend.withheldPublish = null;
    final retry = coordinator.beginDirectoryExport()!;
    await retry.prepare(saved.id);
    expect(await retry.select(), isTrue);
    expect((await retry.deliver()).fileName, isNot(oldName));
    await retry.close();
    withheld.complete(oldName);
    await Future<void>.delayed(Duration.zero);
    expect(backend.confirms, hasLength(1));
    expect((await coordinator.retainedDirectoryBackups()).single.fileName,
        backend.documents.last);
    expect(coordinator.isBusy, isFalse);
  });

  test('closing a request waits for its admitted private B0 writer', () async {
    final backend = platform();
    final writer = _HeldPrivateWriter();
    final coordinator = BackupRestoreCoordinator(
      operations: buildRuntime(faultInjector: writer),
      createDirectoryExport: () =>
          AndroidBackupDirectoryExport(profile: 'development'),
    );
    final request = coordinator.beginDirectoryExport()!;
    final preparing = expectLater(
        request.prepare(null),
        throwsA(isA<BackupException>()
            .having((e) => e.failure, 'failure', BackupFailure.canceled)));
    await writer.entered.future;
    final closing = request.close();
    await Future<void>.delayed(Duration.zero);
    expect(backend.closeCalls, 0);
    expect(coordinator.isBusy, isTrue);
    expect(BackupRestoreMutationGate.instance.isMaintenance, isTrue);
    writer.finish.complete();
    await closing;
    await preparing;
    expect(coordinator.isBusy, isFalse);
    expect(backend.archives, isEmpty);
    expect(backend.documents, isEmpty);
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

  for (final hasPrevious in [false, true]) {
    test('archive write fails before publication with previous=$hasPrevious',
        () async {
      const id = 'failed-write';
      final destination = File(p.join(temp.path, 'backup.shiroha'));
      final candidate = File('${destination.path}.$id.tmp');
      if (hasPrevious) await destination.writeAsString('previous bytes');
      final workspace = Directory(p.join(restoreRoot.path, 'export', id));
      final blocked = _UndeletableWorkspace(workspace);
      final error = StateError('synthetic persistent write failure');
      final origin = StackTrace.fromString('first output write');
      var writes = 0;
      var deletes = 0;
      final probe = ExportFileProbe({candidate.path}, (_, step) {
        if (step == ExportIoStep.delete) deletes++;
        if (step == ExportIoStep.write || step == ExportIoStep.endOfDirectory) {
          writes++;
          Error.throwWithStackTrace(error, origin);
        }
      });
      try {
        await IOOverrides.runZoned(
          () => buildRuntime(operationIdFactory: () => id)
              .exportTo(destination.path),
          createFile: probe.createFile,
          createDirectory: (path) => hasPrevious && path == workspace.path
              ? blocked
              : probe.createDirectory(path),
        );
        fail('expected the archive write to fail');
      } catch (actual, stack) {
        expect(actual, same(error));
        expect(stack.toString(), contains(origin.toString()));
      }
      expect(writes, 1);
      expect(deletes, 1);
      expect(probe.opened.values, [candidate.path]);
      probe.expectReleased(inputs: 0, outputs: 1);
      expect(candidate.existsSync(), isFalse);
      expect(File('${destination.path}.$id.bak').existsSync(), isFalse);
      if (hasPrevious) {
        expect(blocked.deleteAttempts, 1);
        expect(destination.readAsStringSync(), 'previous bytes');
      } else {
        expect(workspace.existsSync(), isFalse);
        expect(destination.existsSync(), isFalse);
      }
    });
  }

  for (final hasPrevious in [false, true]) {
    test(
        'a later input failure discards the partial package with previous=$hasPrevious',
        () async {
      await populate(apiKeySentinel: 'SECRET_API_KEY_SENTINEL');
      final original = storage.resolveManagedFile('library/file-1');
      await original.parent.create(recursive: true);
      await original.writeAsString('abc123');
      const id = 'failed-later-input';
      final destination = File(p.join(temp.path, 'backup.shiroha'));
      if (hasPrevious) destination.writeAsStringSync('previous bytes');
      final candidate = File('${destination.path}.$id.tmp');
      final workspace = Directory(p.join(restoreRoot.path, 'export', id));
      final copied = File(p.join(workspace.path, 'files', 'library', 'file-1'));
      var removedCopy = false;
      final probe = ExportFileProbe({candidate.path}, (_, step) {
        if (!removedCopy &&
            step == ExportIoStep.write &&
            candidate.lengthSync() > 0) {
          copied.deleteSync();
          removedCopy = true;
        }
      });
      await expectLater(
        IOOverrides.runWithIOOverrides(
          () => buildRuntime(operationIdFactory: () => id)
              .exportTo(destination.path),
          probe,
        ),
        throwsA(isA<FileSystemException>()
            .having((e) => e.path, 'missing staged input', copied.path)),
      );
      expect(removedCopy, isTrue);
      probe.expectReleased(inputs: 0, outputs: 1);
      expect(candidate.existsSync(), isFalse);
      expect(workspace.existsSync(), isFalse);
      expect(File('${destination.path}.$id.bak').existsSync(), isFalse);
      expect(original.readAsStringSync(), 'abc123');
      if (hasPrevious) {
        expect(destination.readAsStringSync(), 'previous bytes');
      } else {
        expect(destination.existsSync(), isFalse);
      }
    });
  }

  test('superseded backup cleanup proceeds after workspace deletion fails',
      () async {
    const id = 'replaced';
    final destination = File(p.join(temp.path, 'backup.shiroha'))
      ..writeAsStringSync('previous bytes');
    final previous = File('${destination.path}.$id.bak');
    final blocked = _UndeletableWorkspace(
        Directory(p.join(restoreRoot.path, 'export', id)));
    var deletes = 0;
    final probe = ExportFileProbe({previous.path}, (_, step) {
      if (step == ExportIoStep.delete && ++deletes == 1) {
        throw StateError('interrupted first deletion');
      }
    });
    await expectLater(
      IOOverrides.runZoned(
        () => buildRuntime(operationIdFactory: () => id)
            .exportTo(destination.path),
        createFile: probe.createFile,
        createDirectory: (path) =>
            path == blocked.path ? blocked : probe.createDirectory(path),
      ),
      throwsA(same(blocked.error)),
    );
    expect(blocked.deleteAttempts, 1);
    expect(deletes, 2);
    expect(previous.existsSync(), isFalse);
    final manifest = await BackupArchiveIo.readManifestOnly(destination.path);
    await BackupArchiveIo.verifyPackage(
        packagePath: destination.path, manifest: manifest);
  });

  test('failed restoration retains the prior backup at its sibling path',
      () async {
    const id = 'failed-restore';
    final destination = File(p.join(temp.path, 'backup.shiroha'))
      ..writeAsStringSync('previous bytes');
    final candidate = File('${destination.path}.$id.tmp');
    final previous = File('${destination.path}.$id.bak');
    final faults = _PublishFailureFaults(candidate.path);
    var restores = 0;
    final probe = ExportFileProbe({previous.path}, (_, step) {
      if (step == ExportIoStep.rename) {
        restores++;
        throw StateError('synthetic restore failure');
      }
    });
    await expectLater(
      IOOverrides.runWithIOOverrides(
        () => buildRuntime(faultInjector: faults, operationIdFactory: () => id)
            .exportTo(destination.path),
        probe,
      ),
      throwsA(isA<StateError>().having((error) => error.message,
          'original error', 'synthetic publish failure')),
    );
    expect(faults.observedVerifiedSibling, isTrue);
    expect(restores, 1);
    expect(destination.existsSync(), isFalse);
    expect(candidate.existsSync(), isFalse);
    expect(previous.readAsStringSync(), 'previous bytes');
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
