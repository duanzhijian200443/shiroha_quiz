import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive_io.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shiroha_quiz/domain/backup/archive_path_policy.dart';
import 'package:shiroha_quiz/domain/backup/backup_failure.dart';
import 'package:shiroha_quiz/domain/backup/backup_manifest.dart';
import 'package:shiroha_quiz/domain/backup/backup_values.dart';
import 'package:shiroha_quiz/services/backup/backup_archive_io.dart';
import 'package:shiroha_quiz/services/backup/sha256.dart';

import 'support/export_file_probe.dart';

enum _WriteFailure {
  inputOpen,
  inputLength,
  initialInputRead,
  outputLength,
  encoderRead,
  write,
  partialWrite,
  finalFlush,
  inputClose,
  outputClose,
}

void main() {
  late Directory temp;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('b0_archive_');
  });

  tearDown(() async {
    if (await temp.exists()) {
      await temp.delete(recursive: true);
    }
  });

  Future<String> writePackage({
    int databaseBytes = 7,
    String? manifestOverride,
    bool includeManagedFile = true,
  }) async {
    final db = File(p.join(temp.path, 'db', 'shiroha.db'));
    await db.parent.create(recursive: true);
    final dbBytes = List<int>.generate(databaseBytes, (i) => i);
    await db.writeAsBytes(dbBytes, flush: true);

    final source = File(p.join(temp.path, 'source.bin'));
    await source.writeAsBytes(<int>[1, 2, 3, 4], flush: true);

    final copied = File(p.join(temp.path, 'files', 'library', 'file-1'));
    await copied.parent.create(recursive: true);
    await source.copy(copied.path);

    final hasManagedFile = includeManagedFile;
    final manifest = BackupManifest(
      schemaVersion: BackupValues.currentSchemaVersion,
      createdAtUtc: DateTime.utc(2026, 1, 1),
      database: BackupDatabaseEntry(
        archivePath: BackupValues.databaseArchivePath,
        sizeBytes: dbBytes.length,
        sha256: sha256Hex(dbBytes),
      ),
      managedFiles: <BackupManagedFileEntry>[
        if (hasManagedFile)
          BackupManagedFileEntry(
            fileId: 'file-1',
            storageKey: 'library/file-1',
            archivePath: BackupValues.managedArchivePath('file-1'),
            sizeBytes: 4,
            sha256: sha256Hex(<int>[1, 2, 3, 4]),
          ),
      ],
    );
    final manifestPath = p.join(temp.path, 'manifest.json');
    await File(manifestPath).writeAsString(
      manifestOverride ?? manifest.encode(),
      flush: true,
    );
    final package = p.join(temp.path, 'package.shiroha');
    await BackupArchiveIo.writeStoredPackage(
      packagePath: package,
      manifestPath: manifestPath,
      databasePath: db.path,
      files: <ArchiveSourceFile>[
        if (hasManagedFile)
          ArchiveSourceFile(fileId: 'file-1', path: copied.path),
      ],
    );
    return package;
  }

  test('stored package extracts and validates exact database and file bytes',
      () async {
    final package = await writePackage();
    final staging = p.join(temp.path, 'staging');
    final extracted = await BackupArchiveIo.extractAndValidate(
      packagePath: package,
      stagingRoot: staging,
    );

    expect(extracted.manifest.managedFileCount, 1);
    expect(
      File(extracted.databasePath).readAsBytesSync(),
      List<int>.generate(7, (i) => i),
    );
    expect(
      File(p.join(extracted.managedFilesRoot, 'file-1')).readAsBytesSync(),
      <int>[1, 2, 3, 4],
    );
  });

  test('many STORE entries release each input and preserve CRCs and bytes',
      () async {
    final largeBytes = Uint8List(1024 * 1024 + 17);
    for (var i = 0; i < largeBytes.length; i++) {
      largeBytes[i] = i % 251;
    }
    final database = File(p.join(temp.path, 'db'))
      ..writeAsBytesSync(largeBytes);
    final empty = File(p.join(temp.path, 'empty'))..createSync();
    final small = File(p.join(temp.path, 'small'))..writeAsStringSync('abc');
    final sources = [
      ArchiveSourceFile(fileId: 'empty', path: empty.path),
      for (var i = 0; i < 32; i++)
        ArchiveSourceFile(fileId: 'file-$i', path: small.path),
    ];
    final entries = <String, List<int>>{
      BackupValues.databaseArchivePath: largeBytes,
      for (final source in sources)
        BackupValues.managedArchivePath(source.fileId):
            source.path == empty.path ? [] : 'abc'.codeUnits,
    };
    final manifest = BackupManifest(
      schemaVersion: BackupValues.currentSchemaVersion,
      createdAtUtc: DateTime.utc(2026),
      database: BackupDatabaseEntry(
        archivePath: BackupValues.databaseArchivePath,
        sizeBytes: largeBytes.length,
        sha256: sha256Hex(largeBytes),
      ),
      managedFiles: [
        for (final source in sources)
          BackupManagedFileEntry(
            fileId: source.fileId,
            storageKey: 'library/${source.fileId}',
            archivePath: BackupValues.managedArchivePath(source.fileId),
            sizeBytes: File(source.path).lengthSync(),
            sha256: sha256Hex(File(source.path).readAsBytesSync()),
          ),
      ],
    );
    final manifestFile = File(p.join(temp.path, 'manifest'))
      ..writeAsStringSync(manifest.encode());
    final output = File(p.join(temp.path, 'archive'));
    final inputs = [
      manifestFile.path,
      database.path,
      ...sources.map((s) => s.path)
    ];
    final probe = ExportFileProbe({output.path, ...inputs}, (_, __) {});
    await IOOverrides.runWithIOOverrides(
      () => BackupArchiveIo.writeStoredPackage(
        packagePath: output.path,
        manifestPath: manifestFile.path,
        databasePath: database.path,
        files: sources,
      ),
      probe,
    );
    expect(probe.opened.values, [output.path, ...inputs]);
    expect(probe.closed.map((handle) => probe.opened[handle]),
        [...inputs, output.path]);
    probe.expectReleased(inputs: 1, outputs: 1);

    final expected = {
      BackupValues.manifestArchivePath: manifestFile.readAsBytesSync(),
      ...entries,
    };
    final directory = ZipDirectory.read(InputStream(output.readAsBytesSync()));
    expect(
        directory.fileHeaders.map((header) => header.filename), expected.keys);
    for (final header in directory.fileHeaders) {
      final bytes = expected[header.filename]!;
      expect(header.compressionMethod, ArchiveFile.STORE);
      expect(header.uncompressedSize, bytes.length);
      expect(header.crc32, getCrc32(bytes));
      expect(header.file!.crc32, header.crc32);
    }
    final extracted = await BackupArchiveIo.extractAndValidate(
      packagePath: output.path,
      stagingRoot: p.join(temp.path, 'restored'),
    );
    expect(File(extracted.databasePath).readAsBytesSync(), largeBytes);
    for (final source in sources) {
      expect(
          File(p.join(extracted.managedFilesRoot, source.fileId))
              .readAsBytesSync(),
          entries[BackupValues.managedArchivePath(source.fileId)]);
    }
  });

  test('repeated slash-normalized full name keeps its slot and last contents',
      () async {
    File source(String name) =>
        File(p.join(temp.path, name))..writeAsStringSync(name);
    final first = source('first');
    final second = source('second');
    final last = source('last');
    final output = File(p.join(temp.path, 'archive'));
    const library = 'files/library/shared';
    const image = 'files/content_assets/one/shared';
    const otherImage = 'files/content_assets/two/shared';
    await BackupArchiveIo.writeStoredPackage(
      packagePath: output.path,
      manifestPath: first.path,
      databasePath: second.path,
      files: [
        ArchiveSourceFile(fileId: 'shared', path: first.path),
        ArchiveSourceFile(
            fileId: 'shared',
            path: first.path,
            archivePath: r'files\content_assets\one\shared'),
        ArchiveSourceFile(
            fileId: 'shared', path: second.path, archivePath: otherImage),
        ArchiveSourceFile(
            fileId: 'shared', path: last.path, archivePath: image),
      ],
    );
    final decoder = ZipDecoder();
    final archive = decoder.decodeBytes(output.readAsBytesSync(), verify: true);
    expect(decoder.directory.fileHeaders.map((h) => h.filename), [
      BackupValues.manifestArchivePath,
      BackupValues.databaseArchivePath,
      library,
      image,
      otherImage,
    ]);
    expect(archive.findFile(library)!.content, 'first'.codeUnits);
    expect(archive.findFile(image)!.content, 'last'.codeUnits);
    expect(archive.findFile(otherImage)!.content, 'second'.codeUnits);
  });

  test('an unreadable replaced source still stops the writer at that input',
      () async {
    final first = File(p.join(temp.path, 'first'))..writeAsStringSync('x');
    final replaced = File(p.join(temp.path, 'replaced'))
      ..writeAsStringSync('y');
    final last = File(p.join(temp.path, 'last'))..writeAsStringSync('z');
    final output = File(p.join(temp.path, 'archive'));
    final error = StateError('replaced input initial read');
    final probe = ExportFileProbe(
        {first.path, replaced.path, last.path, output.path}, (path, step) {
      if (path == replaced.path && step == ExportIoStep.read) throw error;
    });
    await expectLater(
        IOOverrides.runWithIOOverrides(
          () => BackupArchiveIo.writeStoredPackage(
            packagePath: output.path,
            manifestPath: first.path,
            databasePath: first.path,
            files: [
              ArchiveSourceFile(fileId: 'same', path: replaced.path),
              ArchiveSourceFile(fileId: 'same', path: last.path),
            ],
          ),
          probe,
        ),
        throwsA(same(error)));
    expect(probe.opened.values, [first.path, first.path, replaced.path]);
    probe.expectReleased(inputs: 1, outputs: 0);
  });

  for (final failure in _WriteFailure.values) {
    test('stored writer releases raw handles after ${failure.name}', () async {
      File source(String name) =>
          File(p.join(temp.path, name))..writeAsStringSync(name);
      final manifest = source('manifest');
      final database = source('database');
      final first = source('first');
      final later = source('later');
      final last = source('last');
      final inputs = [
        manifest.path,
        database.path,
        first.path,
        later.path,
        last.path
      ];
      final output = File(p.join(temp.path, 'package.tmp'));
      final cause = StateError('first archive I/O failure');
      final origin = StackTrace.fromString('original archive fault');
      var injected = false;
      var laterReads = 0;
      var subsequentCloseFailures = 0;
      var writesAfterFailure = 0;
      final probe = ExportFileProbe({output.path, ...inputs}, (path, step) {
        final writing =
            step == ExportIoStep.write || step == ExportIoStep.endOfDirectory;
        if (injected && writing) writesAfterFailure++;
        if (path == later.path && step == ExportIoStep.read) laterReads++;
        final failHere = switch (failure) {
          _WriteFailure.inputOpen =>
            path == later.path && step == ExportIoStep.beforeOpen,
          _WriteFailure.inputLength =>
            path == database.path && step == ExportIoStep.length,
          _WriteFailure.initialInputRead =>
            path == later.path && step == ExportIoStep.read,
          _WriteFailure.outputLength =>
            path == output.path && step == ExportIoStep.length,
          _WriteFailure.encoderRead =>
            path == later.path && step == ExportIoStep.read && laterReads == 2,
          _WriteFailure.write => writing,
          _WriteFailure.partialWrite => writing && output.lengthSync() > 0,
          _WriteFailure.finalFlush => step == ExportIoStep.endOfDirectory,
          _WriteFailure.inputClose =>
            path == later.path && step == ExportIoStep.close,
          _WriteFailure.outputClose =>
            path == output.path && step == ExportIoStep.close,
        };
        if (!injected && failHere) {
          if (failure == _WriteFailure.encoderRead) {
            // The first raw read filled the constructor's buffer.
            expect(
                StackTrace.current.toString(), contains('ZipEncoder.addFile'));
          }
          if (failure == _WriteFailure.write && Platform.isWindows) {
            // The same real file must become deletable when the writer returns.
            expect(
                output.deleteSync,
                throwsA(isA<FileSystemException>().having(
                    (e) => e.osError?.errorCode,
                    'Windows sharing violation',
                    32)));
          }
          injected = true;
          Error.throwWithStackTrace(cause, origin);
        }
        if (injected && step == ExportIoStep.close) {
          subsequentCloseFailures++;
          throw StateError('later close failure');
        }
      });

      try {
        await IOOverrides.runWithIOOverrides(
          () => BackupArchiveIo.writeStoredPackage(
            packagePath: output.path,
            manifestPath: manifest.path,
            databasePath: database.path,
            files: [
              for (final file in [first, later, last])
                ArchiveSourceFile(
                    fileId: p.basename(file.path), path: file.path),
            ],
          ),
          probe,
        );
        fail('expected the injected archive failure');
      } catch (error, stack) {
        expect(error, same(cause));
        expect(stack.toString(), contains(origin.toString()));
      }
      expect(injected, isTrue);
      expect(writesAfterFailure, 0);
      final inputCount = switch (failure) {
        _WriteFailure.outputLength => 0,
        _WriteFailure.write || _WriteFailure.partialWrite => 1,
        _WriteFailure.inputLength => 2,
        _WriteFailure.inputOpen => 3,
        _WriteFailure.initialInputRead ||
        _WriteFailure.encoderRead ||
        _WriteFailure.inputClose =>
          4,
        _WriteFailure.finalFlush || _WriteFailure.outputClose => inputs.length,
      };
      expect(probe.opened.values, [output.path, ...inputs.take(inputCount)]);
      expect(probe.closed.map((handle) => probe.opened[handle]),
          [...inputs.take(inputCount), output.path]);
      probe.expectReleased(inputs: inputCount == 0 ? 0 : 1, outputs: 1);
      expect(subsequentCloseFailures,
          failure == _WriteFailure.outputClose ? 0 : greaterThan(0));
      if (failure == _WriteFailure.partialWrite) {
        expect(output.lengthSync(), greaterThan(0));
      }
      output.deleteSync();
    });
  }

  test('normalized duplicate archive paths are rejected by admission', () {
    expect(
      ArchivePathPolicy.hasNormalizedDuplicate(<String>[
        'files/library/a',
        'files//library/a',
      ]),
      isTrue,
    );
  });

  Future<ExtractedPackage> extractEntries(List<ArchiveFile> entries) {
    final package = p.join(temp.path, 'entries.shiroha');
    final output = OutputFileStream(package);
    // Write each header directly so an exact duplicate survives in the ZIP.
    final encoder = ZipEncoder()..startEncode(output);
    for (final entry in entries) {
      encoder.addFile(entry);
    }
    encoder.endEncode();
    output.closeSync();
    return BackupArchiveIo.extractAndValidate(
      packagePath: package,
      stagingRoot: p.join(temp.path, 'staging'),
    );
  }

  Matcher failsWith(BackupFailure failure) => throwsA(
        isA<BackupException>().having((e) => e.failure, 'failure', failure),
      );

  test('case-insensitive entry collision is rejected', () async {
    await expectLater(
      extractEntries([
        ArchiveFile.string('manifest.json', '{}'),
        ArchiveFile.string('Manifest.JSON', '{}'),
      ]),
      failsWith(BackupFailure.duplicateArchiveEntry),
    );
  });

  for (final exactDuplicate in [false, true]) {
    test('header admission order with exactDuplicate=$exactDuplicate',
        () async {
      await expectLater(
        extractEntries([
          ArchiveFile.string('payload', ''),
          ArchiveFile.string(exactDuplicate ? 'payload' : 'Payload', ''),
          ArchiveFile.string('invalid name', ''),
        ]),
        failsWith(exactDuplicate
            ? BackupFailure.duplicateArchiveEntry
            : BackupFailure.unsafeArchivePath),
      );
    });
  }

  List<ArchiveFile> mixedEntries({String lastContent = 'aa'}) {
    BackupContentAssetEntry asset(String source, String content) {
      const localId = 'shared';
      return BackupContentAssetEntry(
        sourceId: source,
        localAssetId: localId,
        storageKey: 'content_assets/$source/$localId',
        archivePath: BackupValues.contentAssetArchivePath(
          sourceId: source,
          localAssetId: localId,
        ),
        sizeBytes: content.length,
        sha256: sha256Hex(content.codeUnits),
      );
    }

    final first = asset('first', 'aa');
    final second = asset('second', 'b');
    final managed = BackupManagedFileEntry(
      fileId: 'shared',
      storageKey: 'library/shared',
      archivePath: BackupValues.managedArchivePath('shared'),
      sizeBytes: 3,
      sha256: sha256Hex('lib'.codeUnits),
    );
    final manifest = BackupManifest(
      packageVersion: BackupValues.contentAssetPackageVersion,
      schemaVersion: BackupValues.currentSchemaVersion,
      createdAtUtc: DateTime.utc(2026),
      database: BackupDatabaseEntry(
        archivePath: BackupValues.databaseArchivePath,
        sizeBytes: 2,
        sha256: sha256Hex('db'.codeUnits),
      ),
      managedFiles: [managed],
      contentAssets: [first, second],
    );
    return [
      ArchiveFile.string(second.archivePath, 'b'),
      ArchiveFile.string(managed.archivePath, 'lib'),
      ArchiveFile.string(BackupValues.manifestArchivePath, manifest.encode()),
      ArchiveFile.string(manifest.database.archivePath, 'db'),
      ArchiveFile.string(first.archivePath, lastContent),
    ];
  }

  test('mixed v2 entries resolve by full path regardless of ZIP order',
      () async {
    final extracted = await extractEntries(mixedEntries());
    expect(File(extracted.databasePath).readAsStringSync(), 'db');
    expect(
        File(p.join(extracted.managedFilesRoot, 'shared')).readAsStringSync(),
        'lib');
    for (final entry in {'first': 'aa', 'second': 'b'}.entries) {
      final path = p.join(extracted.contentAssetsRoot, entry.key, 'shared');
      expect(File(path).readAsStringSync(), entry.value);
    }
  });

  test('same-size corruption of last source-qualified entry fails its digest',
      () async {
    await expectLater(extractEntries(mixedEntries(lastContent: 'xx')),
        failsWith(BackupFailure.integrityMismatch));
  });

  for (final unknownFirst in [false, true]) {
    test(
        'payload header failure follows ZIP order with unknownFirst=$unknownFirst',
        () async {
      final entries = mixedEntries();
      final wrongSize = ArchiveFile.string(entries.first.name, 'longer');
      final unknown = ArchiveFile.string('files/library/other', 'lib');
      entries[0] = unknownFirst ? unknown : wrongSize;
      entries[1] = unknownFirst ? wrongSize : unknown;
      await expectLater(
        extractEntries(entries),
        failsWith(unknownFirst
            ? BackupFailure.invalidPackage
            : BackupFailure.manifestInvalid),
      );
      expect(Directory(p.join(temp.path, 'staging')).listSync(), isEmpty);
    });
  }

  test('missing payload takes precedence over a declared size mismatch',
      () async {
    final entries = mixedEntries()..removeLast();
    entries[0] = ArchiveFile.string(entries.first.name, 'longer');
    await expectLater(
        extractEntries(entries), failsWith(BackupFailure.invalidPackage));
    expect(Directory(p.join(temp.path, 'staging')).listSync(), isEmpty);
  });

  test('DB zip declared size must equal manifest sizeBytes', () async {
    final manifest = BackupManifest(
      schemaVersion: BackupValues.currentSchemaVersion,
      createdAtUtc: DateTime.utc(2026, 1, 1),
      database: BackupDatabaseEntry(
        archivePath: BackupValues.databaseArchivePath,
        sizeBytes: 999,
        sha256: sha256Hex(List<int>.generate(7, (i) => i)),
      ),
      managedFiles: const <BackupManagedFileEntry>[],
    );
    final package = await writePackage(
      manifestOverride: manifest.encode(),
      includeManagedFile: false,
    );

    await expectLater(
      BackupArchiveIo.extractAndValidate(
        packagePath: package,
        stagingRoot: p.join(temp.path, 'staging'),
      ),
      throwsA(isA<BackupException>().having(
        (e) => e.failure,
        'failure',
        BackupFailure.manifestInvalid,
      )),
    );
  });

  test('unsupported compression method is rejected before extraction',
      () async {
    final package = p.join(temp.path, 'unsupported.shiroha');
    final manifest = BackupManifest(
      schemaVersion: BackupValues.currentSchemaVersion,
      createdAtUtc: DateTime.utc(2026, 1, 1),
      database: BackupDatabaseEntry(
        archivePath: BackupValues.databaseArchivePath,
        sizeBytes: 0,
        sha256: sha256Hex(const <int>[]),
      ),
      managedFiles: const <BackupManagedFileEntry>[],
    );
    final archive = Archive()
      ..addFile(ArchiveFile.string(
          BackupValues.manifestArchivePath, manifest.encode()))
      ..addFile(ArchiveFile.string(BackupValues.databaseArchivePath, ''));
    final output = OutputFileStream(package);
    ZipEncoder().encode(archive, output: output);
    output.closeSync();

    // Rewrite the manifest entry compression-method bytes from STORE (0) to
    // BZip2 (12) in both local and central headers.
    final bytes = Uint8List.fromList(File(package).readAsBytesSync());
    for (var i = 0; i < bytes.length - 4; i++) {
      if (bytes[i] == 0x50 &&
          bytes[i + 1] == 0x4b &&
          bytes[i + 2] == 0x01 &&
          bytes[i + 3] == 0x02) {
        // central directory header: compression method offset is +10.
        bytes[i + 10] = 12;
        bytes[i + 11] = 0;
        break;
      }
    }
    for (var i = 0; i < bytes.length - 4; i++) {
      if (bytes[i] == 0x50 &&
          bytes[i + 1] == 0x4b &&
          bytes[i + 2] == 0x03 &&
          bytes[i + 3] == 0x04) {
        // local header: compression method offset is +8.
        bytes[i + 8] = 12;
        bytes[i + 9] = 0;
        break;
      }
    }
    await File(package).writeAsBytes(bytes, flush: true);

    await expectLater(
      BackupArchiveIo.readManifestOnly(package),
      throwsA(isA<BackupException>().having(
        (e) => e.failure,
        'failure',
        BackupFailure.unsupportedCompression,
      )),
    );
  });

  test('deflate output is bounded during streaming', () async {
    final package = p.join(temp.path, 'deflate_bomb.shiroha');
    final zero10 = List<int>.filled(10, 0);
    final manifest = BackupManifest(
      schemaVersion: BackupValues.currentSchemaVersion,
      createdAtUtc: DateTime.utc(2026, 1, 1),
      database: BackupDatabaseEntry(
        archivePath: BackupValues.databaseArchivePath,
        sizeBytes: 10,
        sha256: sha256Hex(zero10),
      ),
      managedFiles: const <BackupManagedFileEntry>[],
    );
    final bomb = List<int>.filled(1024 * 1024, 0);
    final archive = Archive()
      ..addFile(
        ArchiveFile.string(BackupValues.manifestArchivePath, manifest.encode()),
      )
      ..addFile(
        ArchiveFile(BackupValues.databaseArchivePath, bomb.length, bomb),
      );
    final output = OutputFileStream(package);
    ZipEncoder().encode(archive, output: output);
    output.closeSync();

    // Rewrite declared uncompressed size from 1 MiB to 10 in both headers;
    // the deflate stream still expands to 1 MiB, so only streaming output
    // accounting can stop the bomb.
    final bytes = Uint8List.fromList(File(package).readAsBytesSync());
    final inspectInput = InputFileStream(package);
    final directory = ZipDirectory.read(inspectInput);
    inspectInput.closeSync();
    final dbHeader = directory.fileHeaders.singleWhere(
      (header) => header.filename == BackupValues.databaseArchivePath,
    );
    final localOffset = dbHeader.localHeaderOffset!;
    void writeUint32(int offset, int value) {
      bytes[offset] = value & 0xff;
      bytes[offset + 1] = (value >> 8) & 0xff;
      bytes[offset + 2] = (value >> 16) & 0xff;
      bytes[offset + 3] = (value >> 24) & 0xff;
    }

    writeUint32(localOffset + 18, 10);
    final centralOffset = directory.centralDirectoryOffset;
    var cursor = centralOffset;
    while (cursor + 46 <= bytes.length &&
        bytes[cursor] == 0x50 &&
        bytes[cursor + 1] == 0x4b &&
        bytes[cursor + 2] == 0x01 &&
        bytes[cursor + 3] == 0x02) {
      final nameLength = bytes[cursor + 28] | (bytes[cursor + 29] << 8);
      final extraLength = bytes[cursor + 30] | (bytes[cursor + 31] << 8);
      final commentLength = bytes[cursor + 32] | (bytes[cursor + 33] << 8);
      final name = String.fromCharCodes(
        bytes.sublist(cursor + 46, cursor + 46 + nameLength),
      );
      if (name == BackupValues.databaseArchivePath) {
        writeUint32(cursor + 24, 10);
      }
      cursor += 46 + nameLength + extraLength + commentLength;
    }
    await File(package).writeAsBytes(bytes, flush: true);

    await expectLater(
      BackupArchiveIo.extractAndValidate(
        packagePath: package,
        stagingRoot: p.join(temp.path, 'bomb_staging'),
      ),
      throwsA(isA<BackupException>().having(
        (e) => e.failure,
        'failure',
        BackupFailure.resourceLimitExceeded,
      )),
    );
  });

  test('encrypted package entry is rejected', () async {
    final package = p.join(temp.path, 'encrypted.shiroha');
    final archive = Archive()
      ..addFile(ArchiveFile.string('manifest.json', '{}'))
      ..addFile(ArchiveFile.string('database/shiroha.db', ''));
    final output = OutputFileStream(package);
    ZipEncoder(password: 'secret').encode(archive, output: output);
    output.closeSync();

    await expectLater(
      BackupArchiveIo.readManifestOnly(package),
      throwsA(isA<BackupException>().having(
        (e) => e.failure,
        'failure',
        BackupFailure.unsupportedCompression,
      )),
    );
  });
}
