part of 'question_list_paging_cases.dart';

void _registerWrongBookQuestionListSeekCases(String Function() databasePath) {
  const bank = '🔥 全局错题本';
  for (final encoding in ['UTF-8', 'UTF-16le', 'UTF-16be']) {
    for (final key in ['TEXT ID', 'TEXT lapse time with BLOB ID']) {
      test('wrong-book pages preserve $key ($encoding)', () async {
        final db = await _openPagingDatabase(databasePath(), encoding);
        final repo = QuestionRepository(databaseHelper: _Helper(db));
        Future<({List<String> stems, int? count, QuestionListCursor? next})>
            window([QuestionListCursor? after]) async {
          final page = (await readQuestionListWindow(
              port: repo,
              bankName: bank,
              query: '',
              targetSize: QuestionListPage.size,
              after: after,
              isCurrent: () => true))!;
          return (
            stems: [for (final view in page.views) view.legacyStem],
            count: page.bankCount,
            next: page.next,
          );
        }

        final empty = await window();
        expect(empty.count, 0);
        expect(empty.stems, isEmpty);
        expect(empty.next, isNull);

        await db.execute('''
          WITH RECURSIVE seq(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM seq WHERE n<49)
          INSERT INTO questions(id,type,content,standard_answer,created_at,bank_name)
          SELECT printf('recent-%02d',n),3,printf('row-%02d',n),'A',1,'bank' FROM seq
        ''');
        final textTime = key != 'TEXT ID';
        await db.execute('''
          INSERT INTO review_states(question_id,lapses,last_lapse_time)
          SELECT id,1,${textTime ? "X'01'" : '20'} FROM questions
        ''');
        // Build the keys inside SQLite so a Dart/driver text conversion while
        // seeding cannot erase the BOM or the suffix following the NUL.
        final boundary = textTime
            ? [
                ("X'4200'", 'char(65279,65,0,66)'),
                ("X'4100'", 'char(65279,65,0,66)'),
                ("'Z'", 'char(65279,65,0,65)'),
                ("''", 'char(65279,65)'),
              ]
            : [
                ('char(65279,66)', '10'),
                ('char(65279,65)', '10'),
                ("'Z'", '10'),
                ("'C'", '10'),
              ];
        for (final (i, (id, time)) in boundary.indexed) {
          await db.execute('''
            INSERT INTO questions(id,type,content,standard_answer,created_at,bank_name)
            VALUES ($id,3,?,'A',1,'bank')
          ''', ['boundary-$i']);
          await db.execute('''
            INSERT INTO review_states(question_id,lapses,last_lapse_time) VALUES ($id,1,$time)
          ''');
          if (i == 0) {
            final exact = await window();
            expect(exact.count, 50);
            expect(exact.stems, hasLength(50));
            expect(exact.next, isNull);
          }
        }

        final full = (await repo.listQuestionsForBank(bank))
            .cast<LegacyQuestionPresentationRead>();
        final expected = [for (final row in full) row.content];
        expect(expected.toSet(), hasLength(53));
        expect(
            expected.sublist(49), [for (var i = 0; i < 4; i++) 'boundary-$i']);
        expect(full[49].reviewMetrics!.lastLapseTime, textTime ? 0 : 10);
        final first = await window();
        expect(first.count, 53);
        expect(first.stems, expected.take(50));
        final cursor = first.next!;
        final second = await window(cursor);
        expect(second.stems, expected.sublist(50));
        expect(second.count, isNull);
        expect(second.next, isNull);

        expect(
            await db.delete('questions',
                where: 'content=?', whereArgs: [first.stems.last]),
            1);
        expect((await window(cursor)).stems, second.stems);
      });
    }
  }
}
