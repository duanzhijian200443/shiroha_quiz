import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
// The FFI driver's structured events expose the actual query result lengths.
// ignore: depend_on_referenced_packages
import 'package:sqflite_common/sqflite_logger.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:shiroha_quiz/core/database/database_helper.dart';
import 'package:shiroha_quiz/core/database/content_asset_reclamation_v27_schema.dart';
import 'package:shiroha_quiz/application/backup/backup_restore_gate.dart';
import 'package:shiroha_quiz/application/content/content_asset_maintenance.dart';
import 'package:shiroha_quiz/application/parsed_artifacts/parsed_artifact_lifecycle.dart';
import 'package:shiroha_quiz/data/persistence/question_v2_persistence_mapper.dart';
import 'package:shiroha_quiz/data/repositories/backup_database_authority.dart';
import 'package:shiroha_quiz/data/repositories/backup_snapshot_repository.dart';
import 'package:shiroha_quiz/data/repositories/content_asset_reclamation_observation_repository.dart';
import 'package:shiroha_quiz/data/repositories/content_asset_root_page_repository.dart';
import 'package:shiroha_quiz/domain/backup/backup_failure.dart';
import 'package:shiroha_quiz/domain/backup/backup_manifest.dart';
import 'package:shiroha_quiz/domain/assets/asset_ref.dart';
import 'package:shiroha_quiz/domain/assets/parsed_artifact.dart';
import 'package:shiroha_quiz/domain/assets/sourced_asset_ref.dart';
import 'package:shiroha_quiz/domain/backup/backup_values.dart';
import 'package:shiroha_quiz/domain/backup/restore_journal.dart';
import 'package:shiroha_quiz/domain/content/content_node.dart';
import 'package:shiroha_quiz/domain/content/rich_content.dart';
import 'package:shiroha_quiz/domain/question/question_draft_v2.dart';
import 'package:shiroha_quiz/domain/question/question_draft_v2_codec.dart';
import 'package:shiroha_quiz/domain/source/source_ref.dart';
import 'package:shiroha_quiz/domain/source/source_document.dart';
import 'package:shiroha_quiz/domain/source/source_part.dart';
import 'package:shiroha_quiz/services/backup/backup_disk_space.dart';
import 'package:shiroha_quiz/services/backup/backup_archive_io.dart';
import 'package:shiroha_quiz/services/backup/backup_journal_store.dart';
import 'package:shiroha_quiz/services/backup/backup_restore_runtime.dart';
import 'package:shiroha_quiz/services/backup/sha256.dart';
import 'package:shiroha_quiz/services/file_library/managed_content_asset_store.dart';
import 'package:shiroha_quiz/services/file_library/content_asset_lifecycle_maintenance_service.dart';
import 'package:shiroha_quiz/services/file_library/managed_artifact_storage_adapter.dart';
import 'package:shiroha_quiz/services/file_library/managed_file_storage_adapter.dart';

final class _InfiniteDisk implements BackupDiskSpaceProbe {
  const _InfiniteDisk();

  @override
  Future<int?> availableBytes(String path) async => 1 << 40;
}

final class _RetainCommittedCopy extends BackupFaultInjector {
  const _RetainCommittedCopy();
  @override
  Future<void> beforeCommittedCleanup() async =>
      throw const FileSystemException('cleanup');
}

const _tinyPngBase64 =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk'
    '+A8AAQUBAScY42YAAAAASUVORK5CYII=';

List<int> _tinyPngBytes() => base64Decode(_tinyPngBase64);

const _pageSize = 64;

String _pagedQuestionId(int index) =>
    '00000000-0000-4000-8000-${index.toString().padLeft(12, '0')}';

typedef _PayloadQuery = SqfliteLoggerSqlEvent<List<Map<String, Object?>>>;

void _observePayloadQueries(void Function(_PayloadQuery) observe) {
  final original = databaseFactory;
  addTearDown(() => databaseFactoryOrNull = original);
  // ignore: experimental_member_use
  databaseFactoryOrNull = SqfliteDatabaseFactoryLogger(original,
      options: SqfliteLoggerOptions(log: (event) {
    if (event is! _PayloadQuery) return;
    // The v15 schema verifier reads back its own single probe row.
    if (event.sql ==
            'SELECT * FROM question_v2_payloads WHERE question_id = ?' &&
        (event.arguments as List)
            .single
            .toString()
            .startsWith('r6b_v15_probe_parent_')) {
      return;
    }
    final parts = event.sql.split(' FROM question_v2_payloads');
    if (parts.length == 2 &&
        (parts.first.contains('payload_json') || parts.first == 'SELECT *')) {
      observe(event);
    }
  }));
}

Matcher _failsWith(BackupFailure failure) => throwsA(
    isA<BackupException>().having((e) => e.failure, 'failure', failure));

/// Observe real reads both on entries returned by Directory.list and on files
/// reopened by their managed identity. Setup and archive inspection run outside
/// this override so only export contributes to the counts.
final class _AssetReads extends IOOverrides {
  _AssetReads(this.root, {this.afterInventoryRead, this.beforeCopyRead});

  final String root;
  final void Function(File)? afterInventoryRead;
  final void Function()? beforeCopyRead;
  final reads = <String, int>{};
  final listed = <String>[];
  int rootLookups = 0;

  String relative(String path) =>
      p.split(p.relative(path, from: root)).join('/');

  @override
  Directory createDirectory(String path) {
    final directory = super.createDirectory(path);
    if (p.equals(root, path)) rootLookups++;
    return p.equals(root, path) || p.isWithin(root, path)
        ? _TrackedAssetDirectory(directory, this)
        : directory;
  }

  @override
  File createFile(String path) {
    final file = super.createFile(path);
    if (!p.isWithin(root, path)) return file;
    beforeCopyRead?.call();
    return _TrackedAssetFile(file, this);
  }

  void record(File file) =>
      reads.update(relative(file.path), (n) => n + 1, ifAbsent: () => 1);
}

final class _TrackedAssetDirectory extends Fake implements Directory {
  _TrackedAssetDirectory(this.directory, this.observer);

  final Directory directory;
  final _AssetReads observer;

  @override
  String get path => directory.path;
  @override
  Directory get parent => directory.parent;
  @override
  Future<bool> exists() => directory.exists();
  @override
  Stream<FileSystemEntity> list(
      {bool recursive = false, bool followLinks = true}) {
    observer.listed.add(observer.relative(path));
    return directory.list(recursive: recursive, followLinks: followLinks).map(
          (entry) => switch (entry) {
            File() => _TrackedAssetFile(entry, observer),
            Directory() => _TrackedAssetDirectory(entry, observer),
            _ => entry,
          },
        );
  }
}

final class _TrackedAssetFile extends Fake implements File {
  _TrackedAssetFile(this.file, this.observer);

  final File file;
  final _AssetReads observer;

  @override
  String get path => file.path;
  @override
  Directory get parent => file.parent;
  @override
  bool existsSync() => file.existsSync();
  @override
  int lengthSync() => file.lengthSync();
  @override
  Future<Uint8List> readAsBytes() async {
    final bytes = await file.readAsBytes();
    observer.record(file);
    observer.afterInventoryRead?.call(file);
    return bytes;
  }

  @override
  Uint8List readAsBytesSync() {
    final bytes = file.readAsBytesSync();
    observer.record(file);
    return bytes;
  }
}

final class _ArtifactOnlyRoot implements ParsedArtifactLifecyclePort {
  _ArtifactOnlyRoot(this.snapshot);

  final ParsedArtifactSnapshot snapshot;

  @override
  Future<ParsedArtifactSnapshot> getCurrentArtifact(String fileId) async =>
      snapshot;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory temp;
  late Directory dbDir;
  late Directory managedRoot;
  late Directory restoreRoot;
  late DatabaseHelper helper;
  late BackupSnapshotRepository snapshots;
  late ManagedFileStorageAdapter fileStorage;
  late ManagedContentAssetStore contentStore;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('b0_content_asset_');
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
    helper = DatabaseHelper.instance;
    snapshots = BackupSnapshotRepository(databaseHelper: helper);
    fileStorage = ManagedFileStorageAdapter(managedRoot: managedRoot);
    contentStore = ManagedContentAssetStore(managedRoot: managedRoot);

    contentStore.storeBytesSync(
      sourceId: 'source_001',
      localAssetId: 'asset_000001',
      bytes: _tinyPngBytes(),
      mimeType: 'image/png',
    );
    final draft = _imageDraft();
    final frozen = QuestionV2PersistenceMapper(
      contentAssetAuthority: contentStore,
    ).freezeForWrite(
      storageId: 'a3f9c2e4-5b6d-4e7f-8a9b-0c1d2e3f4a5b',
      bankName: 'synthetic_bank',
      createdAt: 1,
      draft: draft,
    );
    final db = await helper.database;
    await db.insert('questions', frozen.questionRow);
    await db.insert('question_v2_payloads', frozen.payloadRow);
  });

  tearDown(() async {
    await helper.close();
    await DatabaseHelper.resetRuntimeProfileForTesting();
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  BackupRestoreRuntime buildRuntime(
      {BackupFaultInjector faults = const BackupFaultInjector()}) {
    return BackupRestoreRuntime(
      databaseAuthority: SqliteBackupDatabaseAuthority(
        databaseHelper: helper,
        snapshotRepository: snapshots,
      ),
      snapshotRepository: snapshots,
      managedFileStorage: fileStorage,
      contentAssetStore: contentStore,
      restoreRoot: restoreRoot,
      managedFilesRoot: managedRoot,
      diskSpaceProbe: const _InfiniteDisk(),
      faultInjector: faults,
    );
  }

  for (final referenced in [false, true]) {
    test(
        'export reads only physical images referenced by the snapshot (referenced=$referenced)',
        () async {
      const selected = 'source_001/asset_000001';
      final db = await helper.database;
      await _replacePayload(db,
          referenced ? _imageDraftWithExtraInventory() : _mergedTableDraft());
      for (final (sourceId, localAssetId) in [
        ('source_001', 'asset_000002'),
        ('source_002', 'asset_000001'),
      ]) {
        contentStore.storeBytesSync(
          sourceId: sourceId,
          localAssetId: localAssetId,
          bytes: [..._tinyPngBytes(), 42],
          mimeType: 'image/png',
        );
      }

      final originals = {
        'original-pdf': ('application/pdf', utf8.encode('%PDF-1.4\nsynthetic')),
        'original-png': ('image/png', _tinyPngBytes()),
      };
      for (final entry in originals.entries) {
        final (mime, bytes) = entry.value;
        final key = fileStorage.allocateStorageKey(entry.key);
        final file = fileStorage.resolveManagedFile(key);
        await file.parent.create(recursive: true);
        await file.writeAsBytes(bytes);
        await db.insert('library_files', {
          'file_id': entry.key,
          'display_name': entry.key,
          'mime_type': mime,
          'size_bytes': bytes.length,
          'sha256': sha256Hex(bytes),
          'storage_key': key,
          'created_at': 10,
        });
      }

      final observer = _AssetReads(p.join(managedRoot.path, 'content_assets'));
      final package = p.join(temp.path, 'selected-images.shiroha');
      await IOOverrides.runWithIOOverrides(
          () => buildRuntime().exportTo(package), observer);
      if (referenced) {
        expect(observer.listed, isNot(contains('source_002')));
        expect(observer.reads, {selected: 2});
      } else {
        expect(observer.rootLookups, 0);
        expect(observer.listed, isEmpty);
        expect(observer.reads, isEmpty);
      }
      final extracted = await BackupArchiveIo.extractAndValidate(
          packagePath: package, stagingRoot: p.join(temp.path, 'checked'));
      expect(
          extracted.manifest.contentAssets
              .map((a) => '${a.sourceId}/${a.localAssetId}'),
          [if (referenced) selected]);
      if (referenced) {
        expect(
            await File(p.join(extracted.contentAssetsRoot, selected))
                .readAsBytes(),
            _tinyPngBytes());
      }
      expect(extracted.manifest.managedFiles.map((f) => f.fileId),
          unorderedEquals(originals.keys));
      for (final entry in originals.entries) {
        expect(
            await File(p.join(extracted.managedFilesRoot, entry.key))
                .readAsBytes(),
            entry.value.$2);
      }

      final fullInventory = _AssetReads(observer.root);
      final records = await IOOverrides.runWithIOOverrides(
          contentStore.listAssets, fullInventory);
      expect(records, hasLength(3));
      expect(fullInventory.reads, {
        selected: 1,
        'source_001/asset_000002': 1,
        'source_002/asset_000001': 1,
      });
    });
  }

  test('export refuses a same-size replacement between inventory and copy',
      () async {
    final root = p.join(managedRoot.path, 'content_assets');
    final original = [..._tinyPngBytes(), 1];
    final replacement = [..._tinyPngBytes(), 2];
    final file = File(p.join(root, 'source_001', 'asset_000001'));
    await file.writeAsBytes(original);
    final observer = _AssetReads(root, afterInventoryRead: (asset) {
      asset.writeAsBytesSync(replacement, flush: true);
    });
    final package = p.join(temp.path, 'changed.shiroha');
    await expectLater(
        IOOverrides.runWithIOOverrides(
            () => buildRuntime().exportTo(package), observer),
        _failsWith(BackupFailure.integrityMismatch));
    expect(observer.reads, {'source_001/asset_000001': 2});
    expect(await file.readAsBytes(), replacement);
    expect(File(package).existsSync(), isFalse);
    expect(await Directory(p.join(restoreRoot.path, 'export')).list().isEmpty,
        isTrue);
  });

  test('a changed staged image cannot replace the existing backup', () async {
    final observer = _AssetReads(p.join(managedRoot.path, 'content_assets'));
    final exportRoot = p.join(restoreRoot.path, 'export');
    final suffix =
        p.join('files', 'content_assets', 'source_001', 'asset_000001');
    final output = File(p.join(temp.path, 'existing.shiroha'));
    await output.writeAsString('previous backup');
    var damagedCopy = false;
    await expectLater(
      IOOverrides.runZoned(
        () => buildRuntime().exportTo(output.path),
        createDirectory: observer.createDirectory,
        createFile: (path) {
          final file = observer.createFile(path);
          if (!damagedCopy &&
              p.isWithin(exportRoot, path) &&
              path.endsWith(suffix) &&
              file.existsSync()) {
            final bytes = file.readAsBytesSync();
            expect(bytes, _tinyPngBytes());
            bytes[bytes.length - 1] ^= 1;
            file.writeAsBytesSync(bytes, flush: true);
            damagedCopy = true;
          }
          return file;
        },
      ),
      _failsWith(BackupFailure.integrityMismatch),
    );
    expect(damagedCopy, isTrue);
    expect(observer.reads, {'source_001/asset_000001': 2});
    expect(await output.readAsString(), 'previous backup');
    expect(await Directory(exportRoot).list().isEmpty, isTrue);
  });

  for (final beforeCopy in [false, true]) {
    test(
        'export refuses a linked source directory before ${beforeCopy ? 'copy' : 'inventory'}',
        () async {
      final root = p.join(managedRoot.path, 'content_assets');
      final source = Directory(p.join(root, 'source_001'));
      final moved = p.join(temp.path, 'original-images');
      var linked = false;
      void replaceSource() {
        source.renameSync(moved);
        if (Platform.isWindows) {
          final result = Process.runSync('powershell', [
            '-NoProfile',
            '-NonInteractive',
            '-Command',
            r'New-Item -ItemType Junction -Path $env:B0_TEST_SOURCE '
                r'-Target $env:B0_TEST_ORIGINAL | Out-Null',
          ], environment: {
            'B0_TEST_SOURCE': source.path,
            'B0_TEST_ORIGINAL': moved
          });
          expect(result.exitCode, 0);
        } else {
          Link(source.path).createSync(moved);
        }
        linked = true;
      }

      try {
        if (!beforeCopy) replaceSource();
        final observer = _AssetReads(root,
            beforeCopyRead: beforeCopy ? replaceSource : null);
        final package = p.join(temp.path, 'linked.shiroha');
        await expectLater(
            IOOverrides.runWithIOOverrides(
                () => buildRuntime().exportTo(package), observer),
            _failsWith(BackupFailure.integrityMismatch));
        expect(linked, isTrue);
        expect(observer.reads, {if (beforeCopy) 'source_001/asset_000001': 1});
        expect(File(package).existsSync(), isFalse);
      } finally {
        if (linked) Link(source.path).deleteSync();
      }
    });
  }

  test(
      'export requires an exact source spelling even on a case-insensitive volume',
      () async {
    final db = await helper.database;
    await _replacePayload(db, _imageDraft(sourceId: 'SOURCE_001'));
    final observer = _AssetReads(p.join(managedRoot.path, 'content_assets'));
    final package = p.join(temp.path, 'wrong-case.shiroha');
    await expectLater(
        IOOverrides.runWithIOOverrides(
            () => buildRuntime().exportTo(package), observer),
        _failsWith(BackupFailure.integrityMismatch));
    expect(observer.reads, isEmpty);
    expect(File(package).existsSync(), isFalse);
  });

  test('export rejects oversized selected images before reading their bytes',
      () async {
    final root = p.join(managedRoot.path, 'content_assets');
    final file = File(p.join(root, 'source_001', 'asset_000001'))
        .openSync(mode: FileMode.append);
    try {
      file.truncateSync(ManagedContentAssetStore.maxImageBytes + 1);
    } finally {
      file.closeSync();
    }
    final observer = _AssetReads(root);
    final package = p.join(temp.path, 'oversized-image.shiroha');
    await expectLater(
        IOOverrides.runWithIOOverrides(
            () => buildRuntime().exportTo(package), observer),
        _failsWith(BackupFailure.integrityMismatch));
    expect(observer.reads, isEmpty);
    expect(File(package).existsSync(), isFalse);
  });

  test('export refuses a selected image with an invalid signature', () async {
    final file = File(p.join(
        managedRoot.path, 'content_assets', 'source_001', 'asset_000001'));
    await file.writeAsBytes([1, 2, 3, 4]);
    final package = p.join(temp.path, 'invalid-image.shiroha');
    await expectLater(buildRuntime().exportTo(package),
        _failsWith(BackupFailure.integrityMismatch));
    expect(File(package).existsSync(), isFalse);
  });

  Future<void> seedPagedQuestions(int count) async {
    const otherSource = 'source_002';
    contentStore.storeBytesSync(
      sourceId: otherSource,
      localAssetId: 'asset_000001',
      bytes: _tinyPngBytes(),
      mimeType: 'image/png',
    );
    final mapper =
        QuestionV2PersistenceMapper(contentAssetAuthority: contentStore);
    final first = _imageDraft();
    final last = _imageDraft(sourceId: otherSource);
    final db = await helper.database;
    final batch = db.batch()..delete('questions');
    // Insert in the opposite order to the cursor. Only the last question
    // references the second source's identically named image.
    for (var i = count - 1; i >= 0; i--) {
      final frozen = mapper.freezeForWrite(
        storageId: _pagedQuestionId(i),
        bankName: 'synthetic_bank',
        createdAt: 1,
        draft: i == count - 1 ? last : first,
      );
      batch.insert('questions', frozen.questionRow);
      batch.insert('question_v2_payloads', frozen.payloadRow);
    }
    await batch.commit(noResult: true);
  }

  for (final (count, expectedPages) in [
    (0, [0]),
    (_pageSize, [_pageSize, 0]),
    (_pageSize + 1, [_pageSize, 1]),
    (_pageSize * 2 + 1, [_pageSize, _pageSize, 1]),
  ]) {
    test('export scans $count sidecars in bounded primary-key order', () async {
      await seedPagedQuestions(count);
      final pages = <int>[];
      _observePayloadQueries((query) {
        expect(query.sql, endsWith('ORDER BY question_id LIMIT $_pageSize'));
        expect(query.sql.contains('WHERE'), pages.isNotEmpty);
        if (pages.isNotEmpty) {
          expect(query.sql, contains('WHERE question_id > ?'));
          expect(query.arguments,
              [_pagedQuestionId(pages.length * _pageSize - 1)]);
        }
        pages.add(query.result!.length);
      });
      final package = p.join(temp.path, 'paged.shiroha');
      await buildRuntime().exportTo(package);
      expect(pages, expectedPages);
      final manifest = await BackupArchiveIo.readManifestOnly(package);
      expect(manifest.contentAssets.map((a) => (a.sourceId, a.localAssetId)), [
        if (count > 0) ...[
          ('source_001', 'asset_000001'),
          ('source_002', 'asset_000001'),
        ],
      ]);
    });
  }

  test(
      'preview rejects a manifest missing an image on the last page and clears staging',
      () async {
    await seedPagedQuestions(_pageSize + 1);
    final runtime = buildRuntime();
    final source = p.join(temp.path, 'valid.shiroha');
    await runtime.exportTo(source);
    final extractedRoot = p.join(temp.path, 'extracted');
    final extracted = await BackupArchiveIo.extractAndValidate(
        packagePath: source, stagingRoot: extractedRoot);
    final manifest = extracted.manifest;
    final first = manifest.contentAssets.first;
    final incomplete = BackupManifest(
      packageVersion: manifest.packageVersion,
      schemaVersion: manifest.schemaVersion,
      createdAtUtc: manifest.createdAtUtc,
      database: manifest.database,
      managedFiles: manifest.managedFiles,
      contentAssets: [first],
    );
    final manifestPath = p.join(temp.path, 'incomplete.json');
    await File(manifestPath).writeAsString(incomplete.encode());
    final package = p.join(temp.path, 'incomplete.shiroha');
    await BackupArchiveIo.writeStoredPackage(
      packagePath: package,
      manifestPath: manifestPath,
      databasePath: extracted.databasePath,
      files: [
        ArchiveSourceFile(
            fileId: first.localAssetId,
            path: p.join(extractedRoot, first.archivePath),
            archivePath: first.archivePath),
      ],
    );
    // LIVE now references only the first image. Checking it in place of
    // the staged copy would incorrectly accept this package.
    final db = await helper.database;
    final lastId = _pagedQuestionId(_pageSize);
    expect(
        await db.delete('questions', where: 'id = ?', whereArgs: [lastId]), 1);
    await expectLater(runtime.prepareRestore(package),
        _failsWith(BackupFailure.integrityMismatch));
    expect(await Directory(p.join(restoreRoot.path, 'staging')).list().isEmpty,
        isTrue);
    expect(await BackupJournalStore(keyRoot: restoreRoot).read(), isNull);
    expect(
        await db.query('questions',
            columns: ['id'], where: 'id = ?', whereArgs: [lastId]),
        isEmpty);
    expect(
        contentStore.readAssetBytes(
            sourceId: 'source_002', localAssetId: 'asset_000001'),
        _tinyPngBytes());
  });

  test(
      'preview, rollback and startup scan private copies and retain LIVE on a failed page',
      () async {
    await seedPagedQuestions(_pageSize + 1);
    final runtime = buildRuntime(faults: const _RetainCommittedCopy());
    addTearDown(runtime.simulatePreviewProcessExitForTesting);
    final package = p.join(temp.path, 'valid.shiroha');
    await runtime.exportTo(package);

    final pages = <int>[];
    final scanPaths = <String>{};
    var failContinuation = false;
    _observePayloadQueries((query) {
      pages.add(query.result!.length);
      scanPaths.add(query.client.database.path);
      if (failContinuation && query.sql.contains('WHERE question_id > ?')) {
        throw const FileSystemException('synthetic page read failure');
      }
    });
    void expectScanUnder(String root, String filename) {
      expect(pages, [_pageSize, 1]);
      expect(p.isWithin(root, scanPaths.single), isTrue);
      expect(p.basename(scanPaths.single), filename);
      pages.clear();
      scanPaths.clear();
    }

    final staging = p.join(restoreRoot.path, 'staging');
    final rollback = p.join(restoreRoot.path, 'rollback');
    final journalStore = BackupJournalStore(keyRoot: restoreRoot);
    await runtime.prepareRestore(package);
    expectScanUnder(staging, 'shiroha.db');
    final lastId = _pagedQuestionId(_pageSize);
    final db = await helper.database;
    Future<int> writeLastPayload(String json) =>
        db.update('question_v2_payloads', {'payload_json': json},
            where: 'question_id = ?', whereArgs: [lastId]);
    expect(await writeLastPayload('{'), 1);
    await expectLater(runtime.commitPreparedRestore(),
        _failsWith(BackupFailure.databaseInvalid));
    expectScanUnder(rollback, 'snapshot.db');
    expect(await journalStore.read(), isNull);
    expect(
        await Directory(rollback)
            .list(recursive: true)
            .where((e) => e is File)
            .isEmpty,
        isTrue);
    expect(
        await db.query('question_v2_payloads',
            columns: ['question_id'],
            where: 'question_id = ? AND payload_json = ?',
            whereArgs: [lastId, '{']),
        hasLength(1));
    expect(
        await writeLastPayload(jsonEncode(const QuestionDraftV2Codec()
            .encode(_imageDraft(sourceId: 'source_002')))),
        1);
    await runtime.commitPreparedRestore();
    expectScanUnder(rollback, 'snapshot.db');

    final journal = (await journalStore.read())!;
    expect(journal.state, RestoreJournalState.committed);
    final live = await helper.database;
    expect(
        await live.update('questions', {'bank_name': 'post-commit'},
            where: 'id = ?', whereArgs: [lastId]),
        1);
    await helper.close();
    failContinuation = true;
    final blocked = await buildRuntime().recoverStartupIfNeeded();
    expectScanUnder(staging, 'snapshot.db');
    expect(blocked.blocked, isTrue);
    expect(blocked.failure, BackupFailure.storageUnavailable);
    expect((await journalStore.read())!.encode(), journal.encode());
    final stage = Directory(journalStore.resolveKey(journal.stagingKey));
    expect(
        await stage
            .list()
            .where((e) => p.basename(e.path).startsWith('inspect-'))
            .isEmpty,
        isTrue);
    failContinuation = false;
    final recovered = await buildRuntime().recoverStartupIfNeeded();
    expectScanUnder(staging, 'snapshot.db');
    expect(recovered.blocked, isFalse);
    expect(recovered.recoveredJournalState, RestoreJournalState.committed);
    expect(await journalStore.read(), isNull);
    expect(
        await (await helper.database).query('questions',
            columns: ['id'],
            where: 'id = ? AND bank_name = ?',
            whereArgs: [lastId, 'post-commit']),
        hasLength(1));
  });

  test(
      'orphan cleanup removes the staged image and retains its LIVE typed owner',
      () async {
    final owner = buildRuntime();
    final package = p.join(temp.path, 'content.shiroha');
    await owner.exportTo(package);
    await owner.prepareRestore(package);
    final staging = Directory(p.join(restoreRoot.path, 'staging'));
    final stage =
        staging.listSync(followLinks: false).whereType<Directory>().single;
    final image = File(p.join(
        stage.path, 'files', 'content_assets', 'source_001', 'asset_000001'));
    expect(await image.readAsBytes(), _tinyPngBytes());
    final db = await helper.database;
    final payload = await db.query('question_v2_payloads');
    await helper.close();
    await owner.simulatePreviewProcessExitForTesting();
    final result = await buildRuntime().recoverStartupIfNeeded();
    expect(result.blocked, isFalse);
    expect(result.failure, isNull);
    expect(result.recoveredJournalState, isNull);
    expect(await staging.list().isEmpty, isTrue);
    expect(
        contentStore.readAssetBytes(
            sourceId: 'source_001', localAssetId: 'asset_000001'),
        _tinyPngBytes());
    expect(
        await (await helper.database).query('question_v2_payloads'), payload);
  });

  test('same-size rollback image damage preserves the live referenced image',
      () async {
    final runtime = buildRuntime(faults: const _RetainCommittedCopy());
    final package = p.join(temp.path, 'content.shiroha');
    await runtime.exportTo(package);
    await runtime.prepareRestore(package);
    await runtime.commitPreparedRestore();
    final store = BackupJournalStore(keyRoot: restoreRoot);
    final journal = (await store.read())!;
    final copy = File(p.join(store.resolveKey(journal.rollbackFilesKey),
        'content_assets', 'source_001', 'asset_000001'));
    final bytes = await copy.readAsBytes();
    bytes[bytes.length - 1] ^= 1;
    await copy.writeAsBytes(bytes, flush: true);
    await (await helper.database).insert(
        'app_settings', {'key': 'practice_mode_v1', 'value': 'corrupt'});
    await helper.close();
    final result = await buildRuntime().recoverStartupIfNeeded();
    expect(result.blocked, isTrue);
    expect((await store.read())!.state, RestoreJournalState.rollbackFailed);
    expect(await copy.readAsBytes(), bytes);
    expect(
        contentStore.readAssetBytes(
            sourceId: 'source_001', localAssetId: 'asset_000001'),
        _tinyPngBytes());
  });

  test('B0 package preserves referenced content bytes and typed payload',
      () async {
    final runtime = buildRuntime();
    final packagePath = p.join(temp.path, 'export', 'content.shiroha');
    final summary = await runtime.exportTo(packagePath);
    expect(summary.managedBytes, greaterThan(0));

    final manifest = await BackupArchiveIo.readManifestOnly(packagePath);
    expect(manifest.packageVersion, BackupValues.currentPackageVersion);
    expect(manifest.contentAssets, hasLength(1));
    expect(
      manifest.contentAssets.single.archivePath,
      'files/content_assets/source_001/asset_000001',
    );

    final asset = File(
      p.join(
        managedRoot.path,
        'content_assets',
        'source_001',
        'asset_000001',
      ),
    );
    await asset.delete();
    expect(asset.existsSync(), isFalse);

    await runtime.prepareRestore(packagePath);
    await expectLater(
        runtime.commitPreparedRestore(),
        throwsA(isA<BackupException>().having((e) => e.failure,
            'missing rollback asset', BackupFailure.integrityMismatch)));
    expect(await BackupJournalStore(keyRoot: restoreRoot).read(), isNull);
    expect(await (await helper.database).query('question_v2_payloads'),
        hasLength(1));
    expect(asset.existsSync(), isFalse);
    // Remove the old reference as well, yielding a complete empty baseline.
    // The staged package must restore both the typed question and its image.
    await (await helper.database).delete('questions');
    final result = await runtime.commitPreparedRestore();
    expect(result.fileCount, 0);
    expect(
      contentStore.readAssetBytes(
        sourceId: 'source_001',
        localAssetId: 'asset_000001',
      ),
      _tinyPngBytes(),
    );

    final db = await helper.database;
    final row = (await db.query('question_v2_payloads')).single;
    final decoded = const QuestionDraftV2Codec().decode(
      jsonDecode(row['payload_json']! as String),
    );
    expect(decoded.assetRefs.single.sourceId, 'source_001');
    expect(decoded.assetRefs.single.localAssetId, 'asset_000001');
    expect(reachableImageNodes(decoded.stem), hasLength(1));
    await _expectDecodableImage(
      contentStore.readAssetBytes(
        sourceId: 'source_001',
        localAssetId: 'asset_000001',
      )!,
    );
  });

  test('B0 export scrubs v27 grace evidence and restore starts empty',
      () async {
    final db = await helper.database;
    await db.insert(contentAssetReclamationTable, <String, Object?>{
      'source_id': 'orphan-source',
      'local_asset_id': 'orphan-asset',
      'first_unreachable_at': 10,
      'last_verified_unreachable_at': 20,
    });
    final packagePath = p.join(temp.path, 'export', 'grace.shiroha');
    final runtime = buildRuntime();
    await runtime.exportTo(packagePath);
    final manifest = await BackupArchiveIo.readManifestOnly(packagePath);
    expect(manifest.schemaVersion, DatabaseHelper.databaseVersion);
    expect(manifest.contentAssets, hasLength(1));

    final extracted = await BackupArchiveIo.extractAndValidate(
      packagePath: packagePath,
      stagingRoot: p.join(temp.path, 'extracted'),
    );
    final exported = await databaseFactory.openDatabase(extracted.databasePath);
    try {
      expect(await exported.query(contentAssetReclamationTable), isEmpty);
    } finally {
      await exported.close();
    }
    expect(await db.query(contentAssetReclamationTable), hasLength(1));
    await runtime.prepareRestore(packagePath);
    await runtime.commitPreparedRestore();
    expect(
      await (await helper.database).query(contentAssetReclamationTable),
      isEmpty,
    );
  });

  test('supported v26 package migrates to v27 with an empty ledger', () async {
    final runtime = buildRuntime();
    final sourcePackage = p.join(temp.path, 'export', 'source.shiroha');
    await runtime.exportTo(sourcePackage);
    final extracted = await BackupArchiveIo.extractAndValidate(
      packagePath: sourcePackage,
      stagingRoot: p.join(temp.path, 'old-package-staging'),
    );
    final oldDb = await databaseFactory.openDatabase(extracted.databasePath);
    try {
      await oldDb.execute('DROP TABLE $contentAssetReclamationTable');
      await oldDb.execute('PRAGMA user_version = 26');
    } finally {
      await oldDb.close();
    }
    final dbFile = File(extracted.databasePath);
    final oldManifest = BackupManifest(
      packageVersion: extracted.manifest.packageVersion,
      schemaVersion: 26,
      createdAtUtc: extracted.manifest.createdAtUtc,
      database: BackupDatabaseEntry(
        archivePath: BackupValues.databaseArchivePath,
        sizeBytes: await dbFile.length(),
        sha256: sha256Hex(await dbFile.readAsBytes()),
      ),
      managedFiles: extracted.manifest.managedFiles,
      contentAssets: extracted.manifest.contentAssets,
    );
    final manifestPath = p.join(temp.path, 'old-manifest.json');
    await File(manifestPath).writeAsString(oldManifest.encode(), flush: true);
    final oldPackage = p.join(temp.path, 'old-v26.shiroha');
    await BackupArchiveIo.writeStoredPackage(
      packagePath: oldPackage,
      manifestPath: manifestPath,
      databasePath: extracted.databasePath,
      files: <ArchiveSourceFile>[
        for (final asset in oldManifest.contentAssets)
          ArchiveSourceFile(
            fileId: asset.localAssetId,
            path: p.join(temp.path, 'old-package-staging', asset.archivePath),
            archivePath: asset.archivePath,
          ),
      ],
    );

    await runtime.prepareRestore(oldPackage);
    await runtime.commitPreparedRestore();
    final restored = await helper.database;
    expect(await restored.getVersion(), DatabaseHelper.databaseVersion);
    expect(await restored.query(contentAssetReclamationTable), isEmpty);
    expect(await restored.query('question_v2_payloads'), hasLength(1));
    expect(
      contentStore.readAssetBytes(
        sourceId: 'source_001',
        localAssetId: 'asset_000001',
      ),
      _tinyPngBytes(),
    );
  });

  test('typed ImageNode and managed bytes survive database close and reopen',
      () async {
    await helper.close();
    final reopened = await helper.database;
    final row = (await reopened.query('question_v2_payloads')).single;
    final decoded = const QuestionDraftV2Codec().decode(
      jsonDecode(row['payload_json']! as String),
    );

    expect(reachableImageNodes(decoded.stem), hasLength(1));
    expect(
      contentStore.readAssetBytes(
        sourceId: 'source_001',
        localAssetId: 'asset_000001',
      ),
      _tinyPngBytes(),
    );
    expect(
      await contentStore.resolveAssetBytesAsync(
        sourceId: 'source_001',
        localAssetId: 'asset_000001',
      ),
      _tinyPngBytes(),
    );
    await _expectDecodableImage(
      (await contentStore.resolveAssetBytesAsync(
        sourceId: 'source_001',
        localAssetId: 'asset_000001',
      ))!,
    );
  });

  test('merged TableNode survives typed reopen and B0 backup restore',
      () async {
    final db = await helper.database;
    await _replacePayload(db, _mergedTableDraft());

    await helper.close();
    var reopened = await helper.database;
    var row = (await reopened.query('question_v2_payloads')).single;
    var decoded = const QuestionDraftV2Codec().decode(
      jsonDecode(row['payload_json']! as String),
    );
    _expectMergedTable(decoded);

    final packagePath = p.join(temp.path, 'export', 'merged-table.shiroha');
    final runtime = buildRuntime();
    await runtime.exportTo(packagePath);
    await runtime.prepareRestore(packagePath);
    await runtime.commitPreparedRestore();

    await helper.close();
    reopened = await helper.database;
    row = (await reopened.query('question_v2_payloads')).single;
    decoded = const QuestionDraftV2Codec().decode(
      jsonDecode(row['payload_json']! as String),
    );
    _expectMergedTable(decoded);
  });

  test('B0 ignores valid but unreferenced inventory members', () async {
    final db = await helper.database;
    await _replacePayload(db, _imageDraftWithExtraInventory());

    final packagePath = p.join(temp.path, 'export', 'extra-inventory.shiroha');
    final summary = await buildRuntime().exportTo(packagePath);
    expect(summary.managedBytes, greaterThan(0));
    final manifest = await BackupArchiveIo.readManifestOnly(packagePath);

    expect(
      manifest.contentAssets.map(
        (asset) => '${asset.sourceId}/${asset.localAssetId}',
      ),
      <String>['source_001/asset_000001'],
    );
  });

  test('Artifact-only asset stays live for maintenance but leaves B0 manifest',
      () async {
    const sourceId = 'source_002';
    const localAssetId = 'asset_artifact';
    contentStore.storeBytesSync(
      sourceId: sourceId,
      localAssetId: localAssetId,
      bytes: _tinyPngBytes(),
      mimeType: 'image/png',
    );
    final source = File(p.join(temp.path, 'artifact-source.txt'));
    await source.writeAsString('synthetic');
    final fileKey = fileStorage.allocateStorageKey('file-1');
    final copied = await fileStorage.copyIntoManagedStorage(
      externalPath: source.path,
      storageKey: fileKey,
    );
    final artifactStorage = ManagedArtifactStorageAdapter(
      managedRoot: managedRoot,
    );
    final artifactKey =
        artifactStorage.allocateArtifactStorageKey('artifact-1');
    final written = await artifactStorage.writeArtifact(
      storageKey: artifactKey,
      bytes: utf8.encode('synthetic'),
    );
    final db = await helper.database;
    await db.insert('library_files', <String, Object?>{
      'file_id': 'file-1',
      'display_name': 'artifact-source.txt',
      'mime_type': 'text/plain',
      'size_bytes': copied.sizeBytes,
      'sha256': copied.sha256,
      'storage_key': fileKey,
      'created_at': 10,
    });
    await db.insert('parsed_artifact_heads', <String, Object?>{
      'file_id': 'file-1',
      'last_revision': 1,
    });
    await db.insert('parsed_artifacts', <String, Object?>{
      'file_id': 'file-1',
      'artifact_id': 'artifact-1',
      'revision': 1,
      'source_sha256': copied.sha256,
      'cache_key_version': 1,
      'cache_fingerprint': 'fingerprint',
      'parser_route': 'synthetic',
      'parser_version': '1',
      'options_schema_version': 1,
      'payload_schema_version': 1,
      'storage_key': written.storageKey,
      'payload_sha256': written.sha256,
      'size_bytes': written.sizeBytes,
      'published_at': 10,
    });
    final artifact = _ArtifactOnlyRoot(ParsedArtifactSnapshot(
      artifact: ParsedArtifact(
        fileId: 'file-1',
        artifactId: 'artifact-1',
        revision: 1,
        payloadSchemaVersion: 1,
      ),
      sourceDocument: SourceDocument(
        sourceId: sourceId,
        parts: <SourcePart>[
          SourceAssetPart(
            sourceRef: SourceRef.document(sourceId: sourceId),
            asset: AssetRef(assetId: localAssetId, kind: AssetKind.image),
          ),
        ],
      ),
    ));
    final maintenance = ContentAssetLifecycleMaintenanceService(
      rootPages: SqliteContentAssetRootPageRepository(databaseHelper: helper),
      contentAssets: contentStore,
      parsedArtifacts: artifact,
      observations: ContentAssetReclamationObservationRepository(
        databaseHelper: helper,
      ),
    );
    final live = await maintenance.reportOnly();
    expect(live.outcome, ContentAssetMaintenanceOutcome.complete);
    expect(live.liveCount, 2);
    expect(live.unobservedCount, 0);

    final gate = BackupRestoreMutationGate.instance;
    gate.acquireExclusive();
    try {
      final busy = await maintenance.sweepEligible();
      expect(busy.outcome, ContentAssetMaintenanceOutcome.busy);
      expect(busy.physicalCount, 0);
      expect(busy.deletedCount, 0);
    } finally {
      gate.releaseExclusive();
    }

    final packagePath = p.join(temp.path, 'export', 'artifact-only.shiroha');
    await buildRuntime().exportTo(packagePath);
    final manifest = await BackupArchiveIo.readManifestOnly(packagePath);
    expect(
      manifest.contentAssets.map(
        (asset) => '${asset.sourceId}/${asset.localAssetId}',
      ),
      <String>['source_001/asset_000001'],
    );
    expect((await maintenance.reportOnly()).liveCount, 2);
  });

  test('B0 blocks a missing reachable image asset', () async {
    final asset = File(
      p.join(
        managedRoot.path,
        'content_assets',
        'source_001',
        'asset_000001',
      ),
    );
    await asset.delete();

    final package = p.join(temp.path, 'export', 'missing.shiroha');
    await expectLater(
      buildRuntime().exportTo(package),
      throwsA(
        isA<BackupException>().having(
          (error) => error.failure,
          'failure',
          BackupFailure.integrityMismatch,
        ),
      ),
    );
    expect(File(package).existsSync(), isFalse);
  });

  test('B0 includes table-cell, option, answer, and explanation images',
      () async {
    final bytes = _tinyPngBytes();
    for (final localAssetId in <String>[
      'asset_table',
      'asset_option',
      'asset_answer',
      'asset_explanation',
    ]) {
      contentStore.storeBytesSync(
        sourceId: 'source_001',
        localAssetId: localAssetId,
        bytes: bytes,
        mimeType: 'image/png',
      );
    }
    final db = await helper.database;
    await _replacePayload(db, _imageDraftWithNestedClosure());

    final packagePath = p.join(temp.path, 'export', 'nested-closure.shiroha');
    final summary = await buildRuntime().exportTo(packagePath);
    expect(summary.managedBytes, greaterThan(0));
    final manifest = await BackupArchiveIo.readManifestOnly(packagePath);
    expect(
      manifest.contentAssets
          .map((asset) => asset.localAssetId)
          .toList(growable: false),
      <String>[
        'asset_answer',
        'asset_explanation',
        'asset_option',
        'asset_table'
      ],
    );
  });

  for (final invalidPayload in <String, Map<String, Object?>>{
    'unsupported schema': {'payload_schema_version': 999},
    'corrupt JSON': {'payload_json': '{'},
    'well-formed payload the codec rejects': {
      'payload_json': '{"unexpected":true}'
    },
    'uncovered reachable image': {
      'payload_json': jsonEncode({
        ...const QuestionDraftV2Codec()
            .encode(_imageDraft(sourceId: 'source_002')),
        'assetRefs': [],
      }),
    },
  }.entries) {
    test('B0 blocks ${invalidPayload.key} on the last page before publication',
        () async {
      await seedPagedQuestions(_pageSize + 1);
      final db = await helper.database;
      expect(
          await db.update('question_v2_payloads', invalidPayload.value,
              where: 'question_id = ?',
              whereArgs: [_pagedQuestionId(_pageSize)]),
          1);
      final packagePath = p.join(temp.path, 'export', 'invalid.shiroha');

      await expectLater(
        buildRuntime().exportTo(packagePath),
        throwsA(isA<BackupException>().having(
          (error) => error.failure,
          'failure',
          BackupFailure.databaseInvalid,
        )),
      );
      expect(File(packagePath).existsSync(), isFalse);
      expect(await Directory(p.join(restoreRoot.path, 'export')).list().isEmpty,
          isTrue);
    });
  }
}

Future<void> _replacePayload(Database db, QuestionDraftV2 draft) async {
  await db.update(
    'question_v2_payloads',
    <String, Object?>{
      'payload_json': jsonEncode(const QuestionDraftV2Codec().encode(draft)),
    },
    where: 'question_id = ?',
    whereArgs: const <Object?>['a3f9c2e4-5b6d-4e7f-8a9b-0c1d2e3f4a5b'],
  );
}

Future<void> _expectDecodableImage(List<int> bytes) async {
  final codec = await ui.instantiateImageCodec(Uint8List.fromList(bytes));
  try {
    final frame = await codec.getNextFrame();
    expect(frame.image.width, 1);
    expect(frame.image.height, 1);
    frame.image.dispose();
  } finally {
    codec.dispose();
  }
}

QuestionDraftV2 _imageDraft({String sourceId = 'source_001'}) {
  return QuestionDraftV2(
    questionId: 'question_001',
    kind: QuestionKind.shortAnswer,
    stem: RichContent(nodes: <ContentNode>[
      ImageNode(sourceId: sourceId, localAssetId: 'asset_000001'),
    ]),
    sourceRefs: <SourceRef>[SourceRef.document(sourceId: sourceId)],
    assetRefs: <SourcedAssetRef>[
      SourcedAssetRef(
        sourceId: sourceId,
        asset: AssetRef(assetId: 'asset_000001', kind: AssetKind.image),
      ),
    ],
  );
}

QuestionDraftV2 _imageDraftWithExtraInventory() {
  return QuestionDraftV2(
    questionId: 'question_001',
    kind: QuestionKind.shortAnswer,
    stem: RichContent(nodes: <ContentNode>[
      ImageNode(sourceId: 'source_001', localAssetId: 'asset_000001'),
    ]),
    sourceRefs: <SourceRef>[SourceRef.document(sourceId: 'source_001')],
    assetRefs: <SourcedAssetRef>[
      SourcedAssetRef(
        sourceId: 'source_001',
        asset: AssetRef(assetId: 'asset_000001', kind: AssetKind.image),
      ),
      SourcedAssetRef(
        sourceId: 'source_001',
        asset: AssetRef(assetId: 'asset_000002', kind: AssetKind.image),
      ),
    ],
  );
}

QuestionDraftV2 _imageDraftWithNestedClosure() {
  ImageNode image(String localAssetId) {
    return ImageNode(sourceId: 'source_001', localAssetId: localAssetId);
  }

  final table = TableNode(
    structure: TableStructure(
      rows: <TableRow>[
        TableRow(
          cells: <TableCell>[
            TableCell(
              content: RichContent(nodes: <ContentNode>[image('asset_table')]),
            ),
          ],
        ),
      ],
    ),
  );
  return QuestionDraftV2(
    questionId: 'question_001',
    kind: QuestionKind.shortAnswer,
    stem: RichContent(nodes: <ContentNode>[table]),
    options: [
      QuestionOption(
        optionId: 'choice_a',
        label: 'A',
        content: RichContent(nodes: [image('asset_option')]),
      ),
    ],
    answer: ContentAnswer(
      content: RichContent(nodes: <ContentNode>[image('asset_answer')]),
    ),
    explanation: RichContent(
      nodes: <ContentNode>[image('asset_explanation')],
    ),
    sourceRefs: <SourceRef>[SourceRef.document(sourceId: 'source_001')],
    assetRefs: <SourcedAssetRef>[
      for (final localAssetId in <String>[
        'asset_000001',
        'asset_table',
        'asset_option',
        'asset_answer',
        'asset_explanation',
      ])
        SourcedAssetRef(
          sourceId: 'source_001',
          asset: AssetRef(assetId: localAssetId, kind: AssetKind.image),
        ),
    ],
  );
}

QuestionDraftV2 _mergedTableDraft() {
  return QuestionDraftV2(
    questionId: 'question_001',
    kind: QuestionKind.shortAnswer,
    stem: RichContent(
      nodes: <ContentNode>[
        TableNode(
          structure: TableStructure(
            rows: <TableRow>[
              TableRow(
                cells: <TableCell>[
                  TableCell(
                    content: RichContent(
                      nodes: const <ContentNode>[TextNode('A')],
                    ),
                    rowSpan: 2,
                    columnSpan: 2,
                  ),
                  TableCell(
                    content: RichContent(
                      nodes: const <ContentNode>[TextNode('B')],
                    ),
                  ),
                ],
              ),
              TableRow(
                cells: <TableCell>[
                  TableCell(
                    content: RichContent(
                      nodes: const <ContentNode>[TextNode('C')],
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ],
    ),
    sourceRefs: <SourceRef>[SourceRef.document(sourceId: 'source_001')],
  );
}

void _expectMergedTable(QuestionDraftV2 draft) {
  final table = draft.stem.nodes.single as TableNode;
  final cell = table.structure.rows.first.cells.first;
  expect(cell.rowSpan, 2);
  expect(cell.columnSpan, 2);
  expect(cell.content.nodes.single, const TextNode('A'));
}
