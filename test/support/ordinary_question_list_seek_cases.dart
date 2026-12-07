part of 'question_list_paging_cases.dart';

void _registerOrdinaryQuestionListSeekCases(String Function() databasePath) {
  for (final encoding in ['UTF-8', 'UTF-16le', 'UTF-16be']) {
    test(
        'ordinary pages seek every tied key in SQLite order, even after anchor deletion ($encoding)',
        () async {
      final path = databasePath();
      if (encoding != 'UTF-8') {
        final empty = await databaseFactory.openDatabase(path);
        await empty.execute("PRAGMA encoding='$encoding'");
        await empty.execute('CREATE TABLE encoding_seed (i INTEGER)');
        await empty.execute('DROP TABLE encoding_seed');
        await empty.close();
      }
      final db = await DatabaseHelper.instance.openPathForTesting(path);
      addTearDown(db.close);
      expect((await db.rawQuery('PRAGMA encoding')).single.values.single,
          encoding);
      // IDs have TEXT affinity but a legacy TEXT PRIMARY KEY also accepts BLOBs,
      // multiple NULLs and one empty string. Give each row a unique visible stem.
      await db.rawInsert("""
      WITH RECURSIVE seq(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM seq WHERE n < 10053)
      INSERT INTO questions(id,type,content,standard_answer,created_at,bank_name)
      SELECT CASE WHEN n <= ? THEN CAST(printf('blob-%05d',n) AS BLOB)
                  WHEN n = 101 THEN '😀' WHEN n = 102 THEN '𐀀'
                  WHEN n = 100 THEN char(65279,65279,65,0,66)
                  WHEN n <= 2500 THEN printf('id-%05d',n)
                  WHEN n = 6251 THEN '' END,
             3, printf('row-%05d',n), 'A', CASE WHEN n <= 10000 THEN 7 ELSE 1 END, ?
      FROM seq
    """, [encoding == 'UTF-8' ? 97 : 99, _bank]);
      await db.rawInsert("""
      INSERT INTO questions(id,type,content,standard_answer,created_at,bank_name)
      SELECT NULL,3,'unrelated','A',7,'other bank' FROM questions
    """);
      final expected = (await db.rawQuery("""
      SELECT content FROM questions NOT INDEXED WHERE bank_name = ?
      ORDER BY created_at DESC, COALESCE(id,'') DESC, rowid DESC
    """, [_bank])).map((r) => r['content'] as String).toList();
      expect(expected, hasLength(10053));
      expect(expected[99], 'row-00100'); // A BOM-prefixed TEXT cursor with NUL.
      expect(expected[6249], 'row-06251'); // Empty ID between tied NULL rows.

      final reads = _Reads();
      final repo =
          QuestionRepository(databaseHelper: _Helper(_Database(db, reads)));
      List<String> stems(QuestionListPage page) => page.questions
          .cast<LegacyQuestionPresentationRead>()
          .map((q) => q.content)
          .toList();
      Future<void> checkPlan({required bool first}) async {
        final plan = await db.rawQuery(
            'EXPLAIN QUERY PLAN ${reads.lastSql}', reads.lastArgs);
        final details = plan.map((r) => r['detail'] as String).toList();
        final nodes = {for (final row in plan) row['id'] as int: row};
        final seeks = details.where((d) =>
            d.contains('SEARCH q') && d.contains('idx_questions_bank_page'));
        expect(seeks, isNotEmpty, reason: details.join('\n'));
        expect(details.where((d) => d.contains('SCAN q')), isEmpty);
        expect(
            details, contains(contains('USING INTEGER PRIMARY KEY (rowid=?)')));
        if (first) {
          final page = plan.singleWhere((r) =>
              r['detail'] == 'CO-ROUTINE page' ||
              r['detail'] == 'MATERIALIZE page');
          expect(
              plan
                  .where((r) => r['parent'] == page['id'])
                  .map((r) => r['detail']),
              contains(contains('idx_questions_bank_page')));
          final count = plan.singleWhere(
              (r) => (r['detail'] as String).startsWith('SCALAR SUBQUERY'));
          expect(
              plan
                  .where((r) => r['parent'] == count['id'])
                  .map((r) => r['detail']),
              contains(contains('(bank_name=?)')));
          expect(details.where((d) => d.contains('CORRELATED')), isEmpty);
        } else {
          expect(seeks, contains(contains('created_at<?')));
          expect(seeks, contains(contains('<expr><?')));
          expect(seeks, contains(contains('<expr>=? AND rowid<?')));
          expect(details.where((d) => d.contains('SCALAR SUBQUERY')), isEmpty);
        }
        // Any temporary sort must be outside each limited range reader. A sort
        // *inside* one could collect thousands of tied rows before its LIMIT.
        for (final row in plan
            .where((r) => (r['detail'] as String).contains('TEMP B-TREE'))) {
          var parent = nodes[row['parent']];
          while (parent != null) {
            if (first) expect(parent['detail'], isNot(endsWith(' page')));
            expect(parent['detail'], isNot(contains('subquery-')),
                reason: details.join('\n'));
            parent = nodes[parent['parent']];
          }
        }
      }

      QuestionListCursor? cursor;
      late QuestionListCursor bomCursor;
      final seen = <String>[];
      do {
        final page = await repo.readQuestionListPage(_bank, after: cursor);
        if (seen.isEmpty ||
            seen.length == 50 ||
            seen.length == 100 ||
            seen.length == 9500) {
          await checkPlan(first: seen.isEmpty);
        }
        expect(page.bankCount, seen.isEmpty ? expected.length : isNull);
        expect(page.questions.length, lessThanOrEqualTo(50));
        seen.addAll(stems(page));
        cursor = page.next;
        if (seen.length == 100) bomCursor = cursor!;
        expect(seen.length, lessThanOrEqualTo(expected.length));
      } while (cursor != null);
      expect(seen, expected);
      expect(reads.decodes, expected.length);
      expect(reads.joinedRows, [for (int i = 0; i < 201; ++i) 50, 3]);

      // Catalog installation after a fresh writable open and collected planner
      // statistics must still count by bank equality and seek every range.
      await db.execute(
          'CREATE INDEX idx_questions_bank_name ON questions(bank_name)');
      await db.execute('ANALYZE questions');
      expect(
          (await repo.readQuestionListPage(_bank)).bankCount, expected.length);
      await checkPlan(first: true);
      await db.delete('questions',
          where: 'bank_name=? AND content=?', whereArgs: [_bank, expected[99]]);
      expect(stems(await repo.readQuestionListPage(_bank, after: bomCursor)),
          expected.sublist(100, 150));
      await checkPlan(first: false);
      final empty = await repo.readQuestionListPage('empty bank');
      expect(empty.bankCount, 0);
      expect(empty.questions, isEmpty);
      expect(empty.next, isNull);
    });
  }
}
