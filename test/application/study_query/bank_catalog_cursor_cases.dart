part of 'study_query_service_test.dart';

final class _CatalogHelper extends Fake implements DatabaseHelper {
  _CatalogHelper(this.db);
  final Database db;

  @override
  Future<Database> get database async => db;
}

/// Models a native TEXT bridge that keeps BOMs but ends strings at NUL.
/// The SQL, BLOB results, and keyset comparison still run on real SQLite.
final class _NativeDisplayDatabase extends Fake implements Database {
  _NativeDisplayDatabase(this.db, this.names);
  final Database db;
  final List<String> names;

  @override
  Future<List<Map<String, Object?>>> rawQuery(String sql,
      [List<Object?>? arguments]) async {
    final args = arguments
        ?.map((arg) => arg is String ? arg.split('\u0000').first : arg)
        .toList();
    final rows = await db.rawQuery(sql, args);
    return [
      for (final row in rows)
        if (row.containsKey('bank_name'))
          {
            ...row,
            'bank_name': names[int.parse(row['folder_name']! as String)]
                .split('\u0000')
                .first,
          }
        else
          row,
    ];
  }
}

OpaqueCursor _v1BankCursor(String name) => OpaqueCursor.fromEncoded(
    base64UrlEncode(utf8.encode(jsonEncode(['v1', 'bank', name])))
        .replaceAll('=', ''));

void _bankCatalogCursorCases() {
  for (final encoding in ['UTF-8', 'UTF-16le', 'UTF-16be']) {
    test('each stored name resumes in SQLite BINARY order ($encoding)',
        () async {
      final temp = await Directory.systemTemp.createTemp('bank_catalog_');
      addTearDown(() => temp.delete(recursive: true));
      final path = temp.uri.resolve('catalog.db').toFilePath();
      final empty = await databaseFactory.openDatabase(path);
      await empty.execute("PRAGMA encoding='$encoding'");
      await empty.execute('CREATE TABLE encoding_seed (id INTEGER)');
      await empty.execute('DROP TABLE encoding_seed');
      await empty.close();
      final db = await DatabaseHelper.instance.openPathForTesting(path);
      addTearDown(db.close);
      expect(
          (await db.rawQuery('PRAGMA encoding')).single['encoding'], encoding);

      const names = [
        '',
        'A',
        'a',
        '\uFEFFA',
        '\uFEFF\uFEFFA',
        '\uFFFEA',
        'N\u0000a',
        'N\u0000b',
        '\uFEFF\u0000x',
        '\uE001',
        '\u{1F600}',
      ];
      final writes = db.batch();
      for (var i = 0; i < names.length; i++) {
        // Create exact TEXT inside SQLite, independently of the host's binds.
        final points = names[i].runes.toList();
        final name = 'char(${List.filled(points.length, '?').join(',')})';
        writes.rawInsert(
            'INSERT INTO bank_folders(bank_name, folder_name) '
            'VALUES ($name, ?)',
            [...points, '$i']);
        for (var j = 0; j <= i % 3; j++) {
          writes.rawInsert(
              'INSERT INTO questions(id, type, content, '
              'standard_answer, created_at, bank_name) VALUES (?, 0, ?, ?, 1, $name)',
              ['q-$i-$j', 'Synthetic', 'A', ...points]);
        }
        writes.insert('review_states', {
          'question_id': 'q-$i-0',
          'state': i.isOdd ? 3 : 0,
          'next_review_time': i.isEven ? 1 : null,
        });
      }
      await writes.commit(noResult: true);
      final ordered = await db.rawQuery('SELECT bank_name, folder_name '
          'FROM bank_folders ORDER BY bank_name COLLATE BINARY');
      expect(ordered, hasLength(names.length));
      expect(ordered.where((row) => row['bank_name'] == 'A'), hasLength(2));
      for (final nativeDisplay in [false, true]) {
        final handle = nativeDisplay ? _NativeDisplayDatabase(db, names) : db;
        final service = StudyQueryService(
          questionQuery:
              QuestionRepository(databaseHelper: _CatalogHelper(handle)),
          metricsQuery: ReviewRepository(),
        );
        OpaqueCursor? cursor;
        final cursors = <OpaqueCursor>{};
        for (var index = 0; index < ordered.length; index++) {
          final row = ordered[index];
          final folder = row['folder_name']! as String;
          final i = int.parse(folder);
          final page =
              await service.listQuestionBanks(cursor: cursor, limit: 1);
          final item = page.items.single;
          expect(
              item.bankName,
              nativeDisplay
                  ? names[i].split('\u0000').first
                  : row['bank_name']);
          expect((
            item.folderName,
            item.questionCount,
            item.dueCount,
            item.masteredCount
          ), (
            folder,
            1 + i % 3,
            i.isEven ? 1 : 0,
            i.isOdd ? 1 : 0
          ));
          cursor = page.nextCursor;
          if (index == ordered.length - 1) {
            expect(cursor, isNull);
          } else {
            expect(cursors.add(cursor!), isTrue);
            if (names[i] == 'A') {
              // A historic display-only token always resumes after literal A.
              expect(cursor, _v1BankCursor('A'));
              cursor = _v1BankCursor('A');
            }
          }
        }
      }
    });
  }

  test('the largest ordinary v1 bank cursor still fits and resumes', () async {
    final db = await openTestDatabase();
    final maxName =
        'A' * (192 - utf8.encode(jsonEncode(['v1', 'bank', ''])).length);
    await insertLegacyQuestion(db,
        id: 'max-key', createdAt: 1, bankName: maxName);
    final service = _service();
    final first = await service.listQuestionBanks(limit: 1);
    expect(first.items.single.bankName, maxName);
    final legacy = _v1BankCursor(maxName);
    expect(first.nextCursor, legacy);
    expect(legacy.value.length, 256);
    await db.delete('questions', where: 'id = ?', whereArgs: ['max-key']);
    final second = await service.listQuestionBanks(limit: 1, cursor: legacy);
    expect(second.items.single.bankName, bankMath);
  });

  for (final length in [174, 2048]) {
    test('oversized $length-character stored name only fails at a boundary',
        () async {
      final db = await openTestDatabase();
      final name = '\uFEFF${'x' * length}';
      await insertLegacyQuestion(db,
          id: 'too-long', createdAt: 1, bankName: name);
      await insertLegacyQuestion(db,
          id: 'tail', createdAt: 1, bankName: '\uFEFFz');
      final service = _service();
      await expectLater(
        service.listQuestionBanks(limit: 1, cursor: _v1BankCursor(bankThird)),
        throwsA(isA<StudyQueryException>().having(
            (e) => e.failure, 'failure', StudyQueryFailure.internalError)),
      );
      final last = await service.listQuestionBanks(
          limit: 2, cursor: _v1BankCursor(bankThird));
      expect(last.items.map((b) => b.bankName), [name.substring(1), 'z']);
      expect(last.nextCursor, isNull);
    });
  }
}
