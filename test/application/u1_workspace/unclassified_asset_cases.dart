part of 'u1_workspace_facade_test.dart';

void _expectMembershipReads(
  Iterable<_SqlRead> reads, {
  required String table,
  required String column,
  required List<int> batchSizes,
  required Iterable<String> candidates,
  required Set<String> linked,
}) {
  final queries = reads.where((read) => read.sql.contains(table));
  final boundKeys = <String>[];
  final returnedKeys = <String>[];
  expect(queries.map((query) => (query.arguments as List).length), batchSizes,
      reason:
          '$table returned ${queries.expand((query) => query.result!).length} rows');
  for (final query in queries) {
    final batch = (query.arguments as List).cast<String>();
    boundKeys.addAll(batch);
    expect(query.sql, contains('$column IN ('));
    expect('?'.allMatches(query.sql), hasLength(batch.length));
    for (final row in query.result!) {
      expect(row.keys, [column]);
      final key = row[column]! as String;
      expect(batch, contains(key), reason: 'SQLite returned a non-candidate');
      returnedKeys.add(key);
    }
  }
  expect(boundKeys, unorderedEquals(candidates), reason: table);
  expect(returnedKeys, unorderedEquals(linked), reason: table);
}

(String, String, int, int, int) _bankFields(QuestionBankSummary bank) => (
      bank.bankName,
      bank.folderName,
      bank.questionCount,
      bank.dueCount,
      bank.masteredCount
    );

void _unclassifiedAssetCases(
    U1WorkspaceFacade Function(StudyQuestionQueryPort) withCatalog) {
  _exactMembershipKeyCases();
  test('all 101 catalog banks survive a BOM-prefixed page boundary', () async {
    await _openObservedDatabase((_) {});
    final db = await DatabaseHelper.instance.database;
    final ordinary = [
      for (var i = 0; i < 99; i++) 'a${i.toString().padLeft(3, '0')}',
    ];
    final names = [...ordinary, '\uFEFFA', '\uFEFFB'];
    final display = [...ordinary, 'A', 'B'];
    final writes = db.batch();
    for (var i = 0; i < names.length; i++) {
      writes.insert('questions', {
        'id': 'q-$i',
        'type': 0,
        'content': 'Synthetic',
        'standard_answer': 'A',
        'created_at': 1,
        'bank_name': names[i],
      });
      writes.insert(
          'bank_folders', {'bank_name': names[i], 'folder_name': 'f$i'});
    }
    await writes.commit(noResult: true);
    final result =
        await withCatalog(QuestionRepository()).getUnclassifiedAssets();
    expect(result.banks.map(_bankFields), [
      for (var i = 0; i < names.length; i++) (display[i], 'f$i', 1, 0, 0),
    ]);
  });

  for (final (fileCount, bankCount, fileBatches, bankBatches) in [
    (0, 0, <int>[], <int>[]),
    (256, 256, [256], [256]),
    (257, 257, [256, 1], [256, 1]),
    (1025, 257, [256, 256, 256, 256, 1], [256, 1]),
  ]) {
    test(
        'unclassified membership on SQLite: $fileCount files, $bankCount banks',
        () async {
      final events = <SqfliteLoggerEvent>[];
      await _openObservedDatabase(events.add);
      final db = await DatabaseHelper.instance.database;
      final library = LibraryFileRepository();
      final facade = withCatalog(QuestionRepository());
      final writes = db.batch();
      for (final space in ['a', 'b']) {
        writes.insert('projects',
            {'project_id': space, 'display_name': space, 'created_at': 1});
      }
      writes.insert('library_folders',
          {'folder_id': 'folder', 'display_name': 'Folder', 'created_at': 1});

      void linkEven(
          int i, String table, String column, String key, Set<String> linked) {
        if (i.isOdd) return;
        linked.add(key);
        writes
            .insert(table, {'project_id': i % 4 == 0 ? 'a' : 'b', column: key});
        if (i == 0) writes.insert(table, {'project_id': 'b', column: key});
      }

      final files = <LibraryFile>[];
      final linkedFileIds = <String>{};
      for (var i = 0; i < fileCount; i++) {
        final id = switch (i) {
          0 => 'Case',
          1 => 'case',
          _ => 'file-${(1025 - i).toString().padLeft(4, '0')}',
        };
        final file = _file(id, i % 5);
        files.add(file);
        await library.save(file);
        linkEven(i, 'project_files', 'file_id', id, linkedFileIds);
        if (i == 1) {
          writes.insert(
              'library_file_folders', {'file_id': id, 'folder_id': 'folder'});
        }
      }

      final banks = <QuestionBankSummary>[];
      final linkedBankNames = <String>{};
      for (var i = 0; i < bankCount; i++) {
        final name = switch (i) {
          0 => 'Bank',
          1 => 'bank',
          2 => ' spaced ',
          3 => 'spaced',
          _ => 'bank-${i.toString().padLeft(3, '0')}',
        };
        final bank = QuestionBankSummary(
          bankName: name,
          folderName: 'Folder ${i % 3}',
          questionCount: 1 + i % 3,
          dueCount: i % 3 == 1 ? 1 : 0,
          masteredCount: i % 5 == 1 ? 1 : 0,
        );
        banks.add(bank);
        writes.insert('bank_folders',
            {'bank_name': name, 'folder_name': bank.folderName});
        for (var j = 0; j < bank.questionCount; j++) {
          writes.insert('questions', {
            'id': 'q-$i-$j',
            'type': 0,
            'content': 'Synthetic',
            'standard_answer': 'A',
            'created_at': 1,
            'bank_name': name,
          });
        }
        writes.insert('review_states', {
          'question_id': 'q-$i-0',
          'state': bank.masteredCount == 1 ? 3 : 0,
          'next_review_time': bank.dueCount == 1 ? 1 : null,
        });
        linkEven(i, 'project_banks', 'bank_name', name, linkedBankNames);
      }
      final outsideCount = fileCount == 1025 ? 2048 : 1;
      for (var i = 0; i < outsideCount; i++) {
        writes.insert(
            'project_banks', {'project_id': 'a', 'bank_name': 'outside-$i'});
      }
      await writes.commit(noResult: true);

      final ids = files.map((file) => file.fileId);
      final names = banks.map((bank) => bank.bankName);
      void checkQueries() {
        final reads = events.cast<_SqlRead>();
        _expectMembershipReads(reads,
            table: 'project_files',
            column: 'file_id',
            batchSizes: fileBatches,
            candidates: ids,
            linked: linkedFileIds);
        _expectMembershipReads(reads,
            table: 'project_banks',
            column: 'bank_name',
            batchSizes: bankBatches,
            candidates: names,
            linked: linkedBankNames);
      }

      events.clear();
      final result = await facade.getUnclassifiedAssets();
      checkQueries();
      final reads = events.cast<_SqlRead>();
      expect(reads.singleWhere((q) => q.sql.contains('library_files')).result,
          hasLength(fileCount));
      final pages = reads.where((q) => q.sql.contains('FROM questions q'));
      expect(pages.map((q) => q.result!.length),
          bankCount == 0 ? [0] : [101, 101, bankCount - 200]);
      final expectedFiles =
          files.where((f) => !linkedFileIds.contains(f.fileId)).toList()
            ..sort((a, b) {
              final time = b.createdAt.compareTo(a.createdAt);
              return time != 0 ? time : a.fileId.compareTo(b.fileId);
            });
      expect(
          result.files.map((f) =>
              (f.fileId, f.displayName, f.mimeType, f.sizeBytes, f.createdAt)),
          expectedFiles.map((f) =>
              (f.fileId, f.displayName, f.mimeType, f.sizeBytes, f.createdAt)));
      final expectedBanks = banks
          .where((b) => !linkedBankNames.contains(b.bankName))
          .toList()
        ..sort((a, b) => a.bankName.compareTo(b.bankName));
      expect(result.banks.map(_bankFields), expectedBanks.map(_bankFields));
      expect(result.files.clear, throwsUnsupportedError);
      expect(result.banks.clear, throwsUnsupportedError);

      // Catalog and file rows are unique. Exercise repeated candidates directly
      // on the same SQLite port, including repeats past a batch boundary.
      final repo = SqliteProjectRepository();
      events.clear();
      expect(await repo.findLinkedFileIds([...ids, ...ids]), linkedFileIds);
      expect(await repo.findLinkedBankNames([...names, ...names]),
          linkedBankNames);
      checkQueries();

      if (fileCount == 1025) {
        expect(linkedFileIds, hasLength(513));
        expect(linkedBankNames, hasLength(129));
        expect(await repo.findLinkedFileIds([' Case ', 'case']), isEmpty);
        expect(await repo.findLinkedBankNames(['Bank ', 'bank', 'spaced']),
            isEmpty);

        // A linked file would never appear in the view, but findAll must
        // still reject its invalid metadata before filtering any candidates.
        await db.update('library_files', {'storage_key': '../invalid'},
            where: 'file_id = ?', whereArgs: ['Case']);
        events.clear();
        await expectLater(
            facade.getUnclassifiedAssets(), throwsFormatException);
        expect(events.cast<_SqlRead>().map((q) => q.sql),
            [contains('library_files')]);
      }
    });
  }

  for (final repeatsCursor in [false, true]) {
    final failure = repeatsCursor ? 'repeated cursor' : 'unavailable page';
    test('unclassified assets reject a later catalog $failure', () async {
      final events = <SqfliteLoggerEvent>[];
      await _openObservedDatabase(events.add);
      await LibraryFileRepository().save(_file('unlinked', 1));
      final catalog = List.generate(
          101,
          (i) => QuestionBankSummary(
                bankName: 'bank-$i',
                folderName: 'Folder',
                questionCount: 1,
                dueCount: 0,
                masteredCount: 0,
              ));
      final nextPageCursors = <String>[];
      final port = _QuestionPort(catalog, nextPage: (afterBankName) {
        nextPageCursors.add(afterBankName);
        if (!repeatsCursor || nextPageCursors.length > 1) {
          throw const StudyQueryRepositoryException(
              StudyQueryRepositoryFailure.unavailable);
        }
        return StudyPage.byTextKey(
            items: [catalog[99]], nextTextKey: afterBankName);
      });
      events.clear();
      await expectLater(
          withCatalog(port).getUnclassifiedAssets(),
          throwsA(
            repeatsCursor
                ? isA<StateError>().having((e) => e.message, 'message',
                    contains('pagination did not advance'))
                : isA<StudyQueryException>().having((e) => e.failure, 'failure',
                    StudyQueryFailure.temporarilyUnavailable),
          ));
      expect(nextPageCursors, ['bank-99']);
      final reads = events.cast<_SqlRead>();
      expect(reads.where((q) => q.sql.contains('project_files')), hasLength(1));
      expect(reads.where((q) => q.sql.contains('project_banks')), isEmpty);
    });
  }
}

void _exactMembershipKeyCases() {
  group('ProjectService exact membership', () {
    const shared = 'linked-key';
    const replacementAlias = 'alias\uFFFD';
    const unpaired = ['alias\uD800', 'alias\uDC00'];
    const bankKeys = {
      shared,
      'literal\uFFFD',
      'pair\u{1F600}',
      'e\u0301',
      'Case',
      ' spaced ',
      'nul\u0000a',
    };
    late ProjectService service;
    final reads = <_SqlRead>[];

    setUp(() async {
      await _openObservedDatabase((event) {
        if (event is _SqlRead) reads.add(event);
      });
      service = ProjectService(repository: SqliteProjectRepository());
      final space = await service.createProject(displayName: 'Synthetic');
      await LibraryFileRepository().save(_file(shared, 1));
      await service.attachFile(projectId: space.projectId, fileId: shared);
      for (final name in {...bankKeys, replacementAlias}) {
        await service.attachBank(projectId: space.projectId, bankName: name);
      }
    });

    for (final (table, column) in const [
      ('project_files', 'file_id'),
      ('project_banks', 'bank_name'),
    ]) {
      final files = table == 'project_files';
      Future<void> check(
        Iterable<String> input, {
        required List<int> batchSizes,
        required Iterable<String> boundKeys,
        required Set<String> linked,
      }) async {
        reads.clear();
        final result = files
            ? await service.findLinkedFileIds(input)
            : await service.findLinkedBankNames(input);
        _expectMembershipReads(reads,
            table: table,
            column: column,
            batchSizes: batchSizes,
            candidates: boundKeys,
            linked: linked);
        expect(result, linked);
      }

      test('$table uses string values across identity-set batch boundaries',
          () async {
        final distinct = [shared, for (var i = 1; i < 256; i++) 'other-$i'];
        final copy = String.fromCharCodes(shared.codeUnits);
        final input = [...distinct, copy];
        final identities = Set<String>.identity()..addAll(input);
        expect(copy, shared);
        expect(identical(shared, copy), isFalse);
        expect(identities, hasLength(257));
        for (final candidates in [input, identities]) {
          await check(candidates,
              batchSizes: [256], boundKeys: distinct, linked: {shared});
        }
      });

      test('$table skips SQL when all keys contain unpaired surrogates',
          () async {
        await check(unpaired, batchSizes: [], boundKeys: [], linked: {});
        await check([replacementAlias],
            batchSizes: [1],
            boundKeys: [replacementAlias],
            linked: files ? {} : {replacementAlias});
      });

      test('$table binds only the lossless keys of a mixed batch', () async {
        final valid = [...bankKeys, '\u00E9', 'case', 'spaced', 'nul\u0000b'];
        for (var i = valid.length; i < 256; i++) {
          valid.add('other-$i');
        }
        // Put the two malformed keys on opposite sides of the old batch cutoff.
        final input = [...valid.take(255), ...unpaired, valid.last];
        await check(input,
            batchSizes: [256],
            boundKeys: valid,
            linked: files ? {shared} : bankKeys);
      });
    }
  });
}
