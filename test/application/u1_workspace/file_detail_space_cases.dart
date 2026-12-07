part of 'u1_workspace_facade_test.dart';

(String, String, DateTime, int, int) _spaceFields(LearningSpaceSummary space) =>
    (
      space.projectId,
      space.displayName,
      space.createdAt,
      space.fileCount,
      space.bankCount
    );

void _fileDetailSpaceCases(U1WorkspaceFacade Function() buildFacade) {
  Future<void> expectUnreadableRelation(
      U1WorkspaceFacade facade, String file) async {
    Object? legacyFailure;
    try {
      await SqliteProjectRepository().listProjectIdsForFile(file);
    } catch (error) {
      legacyFailure = error;
    }
    expect(legacyFailure, isNotNull);
    await expectLater(
        facade.getLibraryFileDetail(file),
        throwsA(isA<Object>().having((error) => error.runtimeType,
            'relation decoding failure', legacyFailure.runtimeType)));
  }

  test(
      'file detail reads only linked summaries among 256 spaces and refreshes links',
      () async {
    final events = <SqfliteLoggerEvent>[];
    await _openObservedDatabase(events.add);
    final db = await DatabaseHelper.instance.database;
    final facade = buildFacade();
    final library = LibraryFileRepository();
    const file = 'file-Selected';
    const caseTwin = 'file-selected';
    const other = 'other';
    for (final id in [file, caseTwin, other]) {
      await library.save(_file(id, 2));
    }
    final folder = await facade.createLibraryFolder('Synthetic folder');
    await facade.moveLibraryFileToFolder(
        fileId: file, folderId: folder.folderId);

    final batch = db.batch();
    for (var i = 0; i < 253; i++) {
      final project = 'outside-$i';
      batch.insert('projects',
          {'project_id': project, 'display_name': project, 'created_at': 1});
      batch.insert(
          'project_files', {'project_id': project, 'file_id': caseTwin});
    }
    for (final (id, name, time) in [
      ('a', 'Lower', 2),
      ('A', 'Upper', 2),
      ('early', '  Earliest  ', 1)
    ]) {
      batch.insert('projects',
          {'project_id': id, 'display_name': name, 'created_at': time});
    }
    await batch.commit(noResult: true);
    await facade.attachFile(projectId: 'early', fileId: other);
    await facade.attachFile(projectId: 'A', fileId: caseTwin);
    await facade.attachFile(projectId: 'A', fileId: other);
    await facade.attachBank(projectId: 'A', bankName: 'existing-bank');
    await facade.attachBank(projectId: 'A', bankName: 'missing-bank');
    await facade.attachBank(projectId: 'a', bankName: 'missing-bank');

    List<_SqlRead> projectReads() => events
        .whereType<_SqlRead>()
        .where((read) => RegExp(r'\b(projects|project_files|project_banks)\b')
            .hasMatch(read.sql))
        .toList();

    events.clear();
    expect(await facade.getLibraryFileDetail('missing-file'), isNull);
    expect(projectReads(), isEmpty);

    final controller = FileLibraryController(facade);
    addTearDown(controller.dispose);
    await controller.load();
    expect(controller.spaces, hasLength(256));
    events.clear();
    await controller.select(file);
    final initial = controller.selectedDetail!;
    expect(initial.relatedSpaces, isEmpty);
    final original = _file(file, 2);
    expect((
      initial.file.fileId,
      initial.file.displayName,
      initial.file.mimeType,
      initial.file.sizeBytes,
      initial.file.createdAt
    ), (
      original.fileId,
      original.displayName,
      original.mimeType,
      original.sizeBytes,
      original.createdAt
    ));
    expect(initial.folder!.folderId, folder.folderId);
    final emptyRead = projectReads().single;
    expect(emptyRead.arguments, [file]);
    expect(emptyRead.result, isEmpty);

    await facade.attachFile(projectId: 'a', fileId: file);
    await facade.attachFile(projectId: 'A', fileId: file);
    events.clear();
    await controller.setProjectRelation(
        fileId: file, projectId: 'early', attached: true);
    expect(controller.errorMessage, isNull);
    final expected = [
      (
        'early',
        '  Earliest  ',
        DateTime.fromMillisecondsSinceEpoch(1, isUtc: true),
        2,
        0
      ),
      ('A', 'Upper', DateTime.fromMillisecondsSinceEpoch(2, isUtc: true), 3, 2),
      ('a', 'Lower', DateTime.fromMillisecondsSinceEpoch(2, isUtc: true), 1, 1),
    ];
    expect(
        controller.selectedDetail!.relatedSpaces.map(_spaceFields), expected);
    expect(controller.spaces, hasLength(256));
    final refreshSummaries =
        projectReads().where((read) => read.sql.contains('bank_count'));
    expect(refreshSummaries.map((read) => read.result!.length), [256, 3]);

    events.clear();
    final detail = (await facade.getLibraryFileDetail(file))!;
    expect(detail.relatedSpaces.map(_spaceFields), expected);
    expect(detail.relatedSpaces.clear, throwsUnsupportedError);
    expect(detail.folder!.displayName, folder.displayName);
    final read = projectReads().single;
    expect(read.arguments, [file]);
    expect(read.result!.map((row) => row['project_id']), ['early', 'A', 'a']);
    for (final row in read.result!) {
      expect(row.keys.toSet(), {
        'project_id',
        'display_name',
        'created_at',
        'file_count',
        'bank_count'
      });
    }
    final plan = await db.rawQuery('EXPLAIN QUERY PLAN ${read.sql}', [file]);
    final steps = plan.map((row) => row['detail']).join('\n');
    expect(steps, contains(RegExp(r'SEARCH p\b.*\(project_id=\?\)')));
    for (final table in ['project_files', 'project_banks']) {
      expect(steps, contains(RegExp('SEARCH $table\\b.*\\(project_id=\\?\\)')));
    }

    await controller.setProjectRelation(
        fileId: file, projectId: 'A', attached: false);
    expect(controller.errorMessage, isNull);
    expect(controller.spaces, hasLength(256));
    expect(controller.selectedDetail!.relatedSpaces.map(_spaceFields),
        [expected.first, expected.last]);
    expect(controller.selectedDetail!.folder!.folderId, folder.folderId);
    expect(
        controller.spaces
            .singleWhere((space) => space.projectId == 'A')
            .fileCount,
        2);
  });

  test(
      'file detail matches legacy decoded IDs and counts each original Project row',
      () async {
    await _openObservedDatabase((_) {});
    final db = await DatabaseHelper.instance.database;
    final facade = buildFacade();
    final repository = SqliteProjectRepository();
    const file = 'target';
    const plain = 'Alias._-9';
    const prefixed = '\uFEFFAlias._-9';
    const caseTwin = 'alias._-9';
    await LibraryFileRepository().save(_file(file, 1));
    for (final (id, name) in [
      (prefixed, 'Prefixed'),
      (plain, 'Plain'),
      (caseTwin, 'Other')
    ]) {
      await db.insert('projects',
          {'project_id': id, 'display_name': name, 'created_at': 1});
    }
    await facade.attachBank(projectId: prefixed, bankName: '旧题库');

    Future<void> check(int plainLinks, int prefixedLinks) async {
      final legacyIds = (await repository.listProjectIdsForFile(file)).toSet();
      final legacy = (await facade.listLearningSpaces())
          .where((space) => legacyIds.contains(space.projectId))
          .map(_spaceFields);
      final spaces = (await facade.getLibraryFileDetail(file))!.relatedSpaces;
      expect(spaces.map(_spaceFields), legacy);
      expect(
          spaces.map(
              (s) => (s.projectId, s.displayName, s.fileCount, s.bankCount)),
          [
            (plain, 'Plain', plainLinks, 0),
            (plain, 'Prefixed', prefixedLinks, 1)
          ]);
    }

    await facade.attachFile(projectId: plain, fileId: file);
    await check(1, 0);
    await facade.attachFile(projectId: prefixed, fileId: file);
    await check(1, 1);
    await facade.detachFile(projectId: plain, fileId: file);
    await check(0, 1);
  });

  test('file detail validates matched metadata and dangling relation types',
      () async {
    await _openObservedDatabase((_) {});
    final db = await DatabaseHelper.instance.database;
    final facade = buildFacade();
    const file = 'target';
    const doubleBom = '\uFEFF\uFEFFvalid';
    await LibraryFileRepository().save(_file(file, 1));
    for (final (id, name) in [
      ('valid', 'Good'),
      ('bad-name', '  '),
      (doubleBom, 'Bad id')
    ]) {
      await db.insert('projects',
          {'project_id': id, 'display_name': name, 'created_at': 1});
    }
    await facade.attachFile(projectId: 'valid', fileId: file);
    Future<void> checkValid() async {
      final detail = (await facade.getLibraryFileDetail(file))!;
      expect(detail.relatedSpaces.single.projectId, 'valid');
      expect(detail.folder, isNull);
    }

    await checkValid();
    await expectLater(facade.listLearningSpaces(), throwsFormatException);
    for (final corrupt in ['bad-name', doubleBom]) {
      await facade.attachFile(projectId: corrupt, fileId: file);
      await expectLater(
          facade.getLibraryFileDetail(file), throwsFormatException);
      await facade.detachFile(projectId: corrupt, fileId: file);
      await checkValid();
    }
    await db.execute('PRAGMA foreign_keys = OFF');
    try {
      await db
          .insert('project_files', {'project_id': 'missing', 'file_id': file});
      // A NUL after the visible prefix must not turn this orphan into "valid".
      await db.insert('project_files',
          {'project_id': '\uFEFFvalid\u0000tail', 'file_id': file});
      await facade.detachFile(projectId: 'valid', fileId: file);
      expect((await facade.getLibraryFileDetail(file))!.relatedSpaces, isEmpty);
      await db.rawInsert(
          "INSERT INTO project_files(project_id, file_id) VALUES (CAST(x'ff' AS TEXT), ?)",
          [file]);
      await expectUnreadableRelation(facade, file);
      await db.rawDelete(
          "DELETE FROM project_files WHERE project_id = CAST(x'ff' AS TEXT)");
      await db.rawInsert(
          "INSERT INTO project_files(project_id, file_id) VALUES (x'01', ?)",
          [file]);
    } finally {
      await db.execute('PRAGMA foreign_keys = ON');
    }
    await expectLater(
        facade.getLibraryFileDetail(file), throwsA(isA<TypeError>()));
  });

  test('file detail rejects malformed bytes that SQLite can read as a BOM',
      () async {
    await _openObservedDatabase((_) {});
    final db = await DatabaseHelper.instance.database;
    final facade = buildFacade();
    final library = LibraryFileRepository();
    await library.save(_file('target', 1));
    await library.save(_file('other', 2));
    await db.insert('projects',
        {'project_id': 'valid', 'display_name': 'Good', 'created_at': 1});
    await facade.attachFile(projectId: 'valid', fileId: 'other');

    // CF BB BF is invalid UTF-8. SQLite unicode() can report U+FEFF for it.
    await db.execute('PRAGMA foreign_keys = OFF');
    try {
      await db.rawInsert(
          "INSERT INTO project_files VALUES (CAST(x'CFBBBF76616C6964' AS TEXT), ?)",
          ['target']);
    } finally {
      await db.execute('PRAGMA foreign_keys = ON');
    }
    await expectUnreadableRelation(facade, 'target');

    // Prepending a real BOM can match a second stored spelling. Returning
    // that Project must still expose the same undecodable bytes to FFI.
    await db.rawInsert(
        "INSERT INTO projects VALUES (CAST(x'EFBBBFCFBBBF76616C6964' AS TEXT), ?, ?)",
        ['Legacy', 1]);
    await expectUnreadableRelation(facade, 'target');
    final other = (await facade.getLibraryFileDetail('other'))!;
    expect(other.relatedSpaces.single.projectId, 'valid');
  });
}
