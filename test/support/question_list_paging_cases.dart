import 'dart:async';
import 'dart:collection';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shiroha_quiz/application/questions/question_list_query_port.dart';
import 'package:shiroha_quiz/application/questions/question_presentation_read.dart';
import 'package:shiroha_quiz/application/questions/question_mutation_command.dart';
import 'package:shiroha_quiz/core/database/database_helper.dart';
import 'package:shiroha_quiz/data/persistence/question_v2_persistence_mapper.dart';
import 'package:shiroha_quiz/data/repositories/question_repository.dart';
import 'package:shiroha_quiz/domain/content/content_node.dart';
import 'package:shiroha_quiz/domain/content/rich_content.dart';
import 'package:shiroha_quiz/domain/question/question_draft_v2.dart';
import 'package:shiroha_quiz/ui/models/question_list_window.dart';
import 'package:shiroha_quiz/ui/pages/question_list_screen.dart';
import 'package:shiroha_quiz/ui/widgets/persisted_question_card.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'question_presentation_read_fixtures.dart';

part 'ordinary_question_list_seek_cases.dart';
part 'wrong_book_question_list_seek_cases.dart';

const _bank = 'synthetic page bank';
String _id(int i) => '11111111-2222-4333-8444-${i.toString().padLeft(12, '0')}';

Future<Database> _openPagingDatabase(String path, String encoding) async {
  if (encoding != 'UTF-8') {
    final empty = await databaseFactory.openDatabase(path);
    await empty.execute("PRAGMA encoding='$encoding'");
    await empty.execute('CREATE TABLE encoding_seed (i INTEGER)');
    await empty.execute('DROP TABLE encoding_seed');
    await empty.close();
  }
  final db = await DatabaseHelper.instance.openPathForTesting(path);
  addTearDown(db.close);
  expect((await db.rawQuery('PRAGMA encoding')).single.values.single, encoding);
  return db;
}

/// Observe the actual result returned by SQLite before any repository slicing.
/// Each mapper decode accesses the JSON alias once, including legacy detection.
class _Reads {
  final joinedRows = <int>[];
  int decodes = 0;
  String lastSql = '';
  List<Object?> lastArgs = const [];

  Future<List<Map<String, Object?>>> observe(
      DatabaseExecutor reader, String sql, List<Object?>? args) async {
    lastSql = sql;
    lastArgs = args ?? const [];
    final rows = await reader.rawQuery(sql, args);
    if (rows.length == 1 &&
        rows.single.keys.length == 1 &&
        rows.single.containsKey('n')) {
      return rows;
    }
    joinedRows.add(rows.length);
    return [for (final row in rows) _Row(row, this)];
  }

  void reset() {
    joinedRows.clear();
    decodes = 0;
  }
}

class _Row extends MapView<String, Object?> {
  _Row(super.map, this.reads);
  final _Reads reads;
  @override
  Object? operator [](Object? key) {
    if (key == QuestionV2PersistenceMapper.payloadJsonAlias) reads.decodes++;
    return super[key];
  }
}

class _Database extends Fake implements Database {
  _Database(this.db, this.reads);
  final Database db;
  final _Reads reads;
  @override
  Future<T> transaction<T>(Future<T> Function(Transaction) action,
          {bool? exclusive}) =>
      db.transaction((txn) => action(_Transaction(txn, reads)),
          exclusive: exclusive);

  @override
  Future<List<Map<String, Object?>>> rawQuery(String sql,
          [List<Object?>? args]) =>
      reads.observe(db, sql, args);
}

class _Transaction extends Fake implements Transaction {
  _Transaction(this.txn, this.reads);
  final Transaction txn;
  final _Reads reads;
  @override
  Future<List<Map<String, Object?>>> rawQuery(String sql,
          [List<Object?>? args]) =>
      reads.observe(txn, sql, args);
}

class _Helper extends Fake implements DatabaseHelper {
  _Helper(this.db);
  final Database db;
  @override
  Future<Database> get database async => db;
}

Future<void> _seed(Database db, int size) async {
  Object payload(String stem, {bool includeFallback = false}) =>
      const QuestionV2PersistenceMapper()
          .freezeForWrite(
            storageId: _id(1),
            bankName: _bank,
            createdAt: 1,
            draft: QuestionDraftV2(
                questionId: 'metadata-decoy',
                kind: QuestionKind.shortAnswer,
                stem: RichContent(nodes: [
                  TextNode(stem),
                  if (includeFallback)
                    RawFallbackNode(
                        {'type': 'future_content', 'value': 'hidden-decoy'}),
                ])),
          )
          .payloadRow['payload_json']!;
  await db.transaction((txn) async {
    await txn.rawInsert("""
      WITH RECURSIVE ids(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM ids WHERE n < ?)
      INSERT INTO questions(id,type,content,standard_answer,created_at,bank_name)
      SELECT printf('11111111-2222-4333-8444-%012d', n),3,'compat-decoy','compat-decoy',1,?
      FROM ids
    """, [size, _bank]);
    await txn.rawInsert("""
      INSERT INTO question_v2_payloads(question_id,payload_schema_version,payload_json)
      SELECT id,2,CASE WHEN id=? THEN ? ELSE ? END FROM questions WHERE bank_name=?
    """, [
      _id(1),
      payload('Tail MATCH', includeFallback: true),
      payload('Visible stem'),
      _bank
    ]);
  });
}

LegacyQuestionPresentationRead _legacy(int i, [String? content]) =>
    LegacyQuestionPresentationRead(
        storageId: '$i',
        bankName: _bank,
        createdAt: i,
        type: 3,
        content: content ?? 'Item $i',
        options: null,
        answer: 'A',
        explanation: null,
        rawExplanation: null);

class _Port extends Fake
    implements QuestionListQueryPort, QuestionMutationPersistencePort {
  final rows = [for (var i = 1; i <= 115; i++) _legacy(i)];
  final afterKeys = <int?>[];
  Future<QuestionListPage> Function(QuestionListCursor?)? intercept;
  @override
  Future<QuestionListPage> readQuestionListPage(String bankName,
      {QuestionListCursor? after}) async {
    afterKeys.add((after as QuestionListFixtureCursor?)?.offset);
    return intercept?.call(after) ?? questionListFixturePage(rows, after);
  }

  @override
  Future<void> deleteQuestion(String id) async {
    rows.removeWhere((row) => row.storageId == id);
  }
}

void registerQuestionListPagingCases(String Function() databasePath) {
  _registerOrdinaryQuestionListSeekCases(databasePath);
  _registerWrongBookQuestionListSeekCases(databasePath);
  for (final size in [1000, 10000]) {
    test(
        '$size tied typed rows: bounded SQLite and decode counts, whole-bank visible search',
        () async {
      final db =
          await DatabaseHelper.instance.openPathForTesting(databasePath());
      addTearDown(db.close);
      await _seed(db, size);
      final reads = _Reads();
      final repo =
          QuestionRepository(databaseHelper: _Helper(_Database(db, reads)));
      Future<({List<String> ids, QuestionListCursor? next, int? count})> window(
          String query,
          {QuestionListCursor? after}) async {
        final result = (await readQuestionListWindow(
            port: repo,
            bankName: _bank,
            targetSize: QuestionListPage.size,
            query: query,
            after: after,
            isCurrent: () => true))!;
        return (
          ids: [for (final view in result.views) view.storageId],
          next: result.next,
          count: result.bankCount
        );
      }

      // The retained full-read entry is the pre-pagination baseline,
      // measured against the exact same database and decoded payloads.
      expect(await repo.listQuestionsForBank(_bank), hasLength(size));
      expect(reads.joinedRows, [size]);
      expect(reads.decodes, size);
      reads.reset();
      final first = await window('');
      expect(first.count, size);
      expect(first.ids, [for (var i = 0; i < 50; i++) _id(size - i)]);
      expect(reads.joinedRows, [50]);
      expect(reads.decodes, 50);
      final second = await window('', after: first.next!);
      expect(second.ids, [for (var i = 50; i < 100; i++) _id(size - i)]);
      expect(reads.joinedRows, [50, 50]);
      expect(reads.decodes, 100);

      for (final query in ['tail match', 'decoy']) {
        reads.reset();
        final results = await window(query);
        expect(results.ids, query == 'decoy' ? isEmpty : [_id(1)]);
        expect(results.next, isNull);
        expect(reads.joinedRows, everyElement(lessThanOrEqualTo(50)));
        expect(reads.joinedRows.fold<int>(0, (sum, n) => sum + n), size);
        expect(reads.decodes, size);
      }

      // An unread corrupt row cannot break page one. Reading its page,
      // searching past it and the original full consumer must all hard-fail.
      final bad = _id(size - 50);
      await db.update('question_v2_payloads', {'payload_json': '{broken'},
          where: 'question_id = ?', whereArgs: [bad]);
      final good = await window('');
      expect(good.ids, first.ids);
      await expectLater(window('', after: good.next!),
          throwsA(isA<QuestionV2PayloadException>()));
      await expectLater(
          window('tail match'), throwsA(isA<QuestionV2PayloadException>()));
      await expectLater(repo.getPersistedQuestionsByBank(_bank),
          throwsA(isA<QuestionV2PayloadException>()));
      expect(
          (await db.query('question_v2_payloads',
                  columns: ['payload_json'],
                  where: 'question_id=?',
                  whereArgs: [bad]))
              .single['payload_json'],
          '{broken');
    });
  }

  test(
      'virtual wrong book uses the same attempt and lapse membership, metrics and tied order',
      () async {
    final db = await DatabaseHelper.instance.openPathForTesting(databasePath());
    addTearDown(db.close);
    await _seed(db, 100);
    await db.execute("""
      INSERT INTO review_states(question_id,lapses,last_lapse_time)
        SELECT id,1,4 FROM questions ORDER BY id DESC LIMIT 52
    """);
    await db.rawInsert("""
      INSERT INTO answer_attempts(attempt_id,question_id,session_kind,modality,answer_payload_json,correctness,answered_at)
      VALUES ('attempt-only',?,'normal','text','{}',0,1)
    """, [_id(1)]);
    final repo = QuestionRepository(databaseHelper: _Helper(db));
    const bank = '🔥 全局错题本';
    final first = await repo.readQuestionListPage(bank);
    final second = await repo.readQuestionListPage(bank, after: first.next!);
    final all = [...first.questions, ...second.questions];
    expect(first.bankCount, 53);
    expect(all.map((r) => r.storageId),
        [for (int i = 100; i >= 49; i--) _id(i), _id(1)]);
    expect(first.questions.first.reviewMetrics?.lapses, 1);
    expect(second.next, isNull);
  });

  for (final variant in ['fractional', 'integer', 'mixed storage classes']) {
    testWidgets('historical wrong-book order: $variant boundaries',
        (tester) async {
      const bank = '🔥 全局错题本';
      final integers = variant == 'integer';
      final times = <Object?>[
        if (variant == 'mixed storage classes') ...[
          ...List.filled(51, Uint8List.fromList([9, 0, 8])),
          ...List.filled(50, 'synthetic time'),
        ],
        ...List.filled(49, 10),
        ...List.filled(54, integers ? 2 : 0.5),
        integers ? 1 : 0.25,
        0,
        null,
        integers ? -1 : -0.5,
      ];
      final ids = [for (var i = times.length; i > 0; i--) _id(i)];
      late Database db;
      late QuestionRepository repo;
      Future<List<Map<String, Object?>>> storedTimes() => db.rawQuery(
          'SELECT question_id, typeof(last_lapse_time), hex(last_lapse_time) '
          'FROM review_states ORDER BY question_id');
      late List<Map<String, Object?>> original;
      await tester.runAsync(() async {
        db = await DatabaseHelper.instance.openPathForTesting(databasePath());
        final batch = db.batch();
        for (var i = 0; i < times.length; i++) {
          batch.insert('questions', {
            'id': ids[i],
            'type': 3,
            'content': 'History row $i',
            'standard_answer': 'A',
            'created_at': 1,
            'bank_name': _bank
          });
          batch.insert('review_states', {
            'question_id': ids[i],
            'lapses': 1,
            'last_lapse_time': times[i]
          });
        }
        await batch.commit(noResult: true);
        original = await storedTimes();
        repo = QuestionRepository(databaseHelper: _Helper(db));
        final full = await repo.listQuestionsForBank(bank);
        expect(full.map((q) => q.storageId), ids);
        expect(full[49].reviewMetrics!.lastLapseTime, integers ? 2 : 0);
      });
      final counts = <int?>[];
      Future<void> settleUntil(bool Function() done) async {
        await tester.runAsync(() async {
          final timer = Stopwatch()..start();
          while (!done() &&
              !counts.contains(null) &&
              timer.elapsed < const Duration(seconds: 5)) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
            await tester.pump();
          }
        });
        await tester.pump();
        expect(counts, [ids.length]);
        expect(done(), isTrue);
      }

      try {
        await tester.runAsync(() => tester.pumpWidget(MaterialApp(
            home: QuestionListScreen(
                bankName: bank,
                questionListQuery: repo,
                onLoadFinished: counts.add))));
        await settleUntil(() => counts.isNotEmpty);
        for (var offset = 0;
            offset < ids.length;
            offset += QuestionListPage.size) {
          final size = (ids.length - offset).clamp(0, QuestionListPage.size);
          final loaded = offset + size;
          final hasMore = loaded < ids.length;
          final list = find.byType(ListView);
          int? itemCount() => tester
              .widget<ListView>(list)
              .childrenDelegate
              .estimatedChildCount;
          await settleUntil(() => itemCount() == loaded + (hasMore ? 1 : 0));
          // Inspect the actual cards exposed by the page's lazy builder, in
          // order, including off-screen items. Scrolling triggers the next read.
          final delegate = tester.widget<ListView>(list).childrenDelegate
              as SliverChildBuilderDelegate;
          final context = tester.element(list);
          expect([
            for (var i = offset; i < loaded; i++)
              (delegate.builder(context, i) as PersistedQuestionCard)
                  .question
                  .storageId
          ], ids.sublist(offset, loaded));
          if (hasMore) {
            final scroll = tester.widget<ListView>(list).controller!;
            scroll.jumpTo(scroll.position.maxScrollExtent);
            await tester.pump();
          }
        }
        final tail = 'History row ${ids.length - 1}';
        await tester.enterText(find.byType(TextField), tail);
        await tester.pump(const Duration(milliseconds: 401));
        await settleUntil(() => find
            .descendant(
                of: find.byType(PersistedQuestionCard),
                matching: find.text(tail))
            .evaluate()
            .isNotEmpty);
        await tester
            .runAsync(() async => expect(await storedTimes(), original));
      } finally {
        await tester.runAsync(db.close);
      }
    });
  }

  testWidgets(
      'a corrupt later page clears previously shown cards and retries the failed window',
      (tester) async {
    final counts = <int?>[];
    final reads = _Reads();
    late Database db;
    await tester.runAsync(() async {
      db = await DatabaseHelper.instance.openPathForTesting(databasePath());
      await _seed(db, 70);
      await db.update('question_v2_payloads', {'payload_json': '{broken'},
          where: 'question_id=?', whereArgs: [_id(20)]);
      await tester.pumpWidget(MaterialApp(
          home: QuestionListScreen(
              bankName: _bank,
              questionListQuery: QuestionRepository(
                  databaseHelper: _Helper(_Database(db, reads))),
              onLoadFinished: counts.add)));
    });
    // File-backed FFI completes in real time while the widget uses FakeAsync.
    Future<void> waitForCount(int length) async {
      await tester.runAsync(() async {
        final timer = Stopwatch()..start();
        while (counts.length < length &&
            timer.elapsed < const Duration(seconds: 5)) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
          await tester.pump();
        }
      });
      await tester.pump();
      expect(counts, hasLength(length));
    }

    try {
      await waitForCount(1);
      expect(counts, [70]);
      expect(reads.joinedRows, [50]);
      expect(reads.decodes, 50);
      expect(find.byType(PersistedQuestionCard), findsWidgets);
      final scroll = tester.widget<ListView>(find.byType(ListView)).controller!;
      scroll.jumpTo(scroll.position.maxScrollExtent);
      await waitForCount(2);
      expect(counts, [70, null]);
      expect(reads.joinedRows, [50, 20]);
      expect(reads.decodes, 51);
      expect(find.byType(PersistedQuestionCard), findsNothing);
      expect(find.text('题库中存在无法安全读取的题目，请重试或修复数据'), findsOneWidget);
      await tester.tap(find.text('重试'));
      await waitForCount(3);
      expect(counts, [70, null, null]);
      expect(find.byType(PersistedQuestionCard), findsNothing);
      await tester.runAsync(() async {
        expect(
            (await db.query('question_v2_payloads',
                    columns: ['payload_json'],
                    where: 'question_id=?',
                    whereArgs: [_id(20)]))
                .single['payload_json'],
            '{broken');
      });
    } finally {
      await tester.runAsync(db.close);
    }
  });

  testWidgets(
      'scroll to second page, then edit/delete reload the expanded window and scroll position',
      (tester) async {
    final port = _Port();
    final counts = <int?>[];
    await tester.pumpWidget(MaterialApp(
        home: QuestionListScreen(
            bankName: _bank,
            questionListQuery: port,
            questionMutationPersistence: port,
            onLoadFinished: counts.add)));
    await tester.pumpAndSettle();
    expect(port.afterKeys, [null]);
    expect(counts, [115]);
    final scrollable = find.descendant(
        of: find.byType(ListView), matching: find.byType(Scrollable));
    final scroll = tester.widget<ListView>(find.byType(ListView)).controller!;
    scroll.jumpTo(scroll.position.maxScrollExtent);
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.text('Item 55'), 550,
        scrollable: scrollable, maxScrolls: 120);
    await tester.pumpAndSettle();
    expect(port.afterKeys, [null, 50]);
    Finder card(String title) => find.ancestor(
        of: find.text(title), matching: find.byType(PersistedQuestionCard));
    final edit =
        find.descendant(of: card('Item 55'), matching: find.text('编辑题目'));
    await tester.ensureVisible(edit);
    final pixels = tester.state<ScrollableState>(scrollable).position.pixels;
    await tester.tap(edit);
    await tester.pumpAndSettle();
    port.rows[54] = _legacy(55, 'Edited deep item');
    tester.state<NavigatorState>(find.byType(Navigator)).pop(true);
    await tester.pumpAndSettle();
    expect(port.afterKeys, [null, 50, null, 50]);
    expect(find.text('Edited deep item'), findsOneWidget);
    expect(tester.state<ScrollableState>(scrollable).position.pixels,
        closeTo(pixels, 2));
    final delete = find.descendant(
        of: card('Edited deep item'),
        matching: find.byIcon(Icons.delete_outline));
    await Scrollable.ensureVisible(tester.element(delete), alignment: 0.5);
    await tester.pumpAndSettle();
    expect(delete.hitTestable(), findsOneWidget);
    await tester.tap(delete);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ElevatedButton, '删除'));
    await tester.pumpAndSettle();
    expect(port.afterKeys, [null, 50, null, 50, null, 50]);
    expect(counts, [115, 115, 114]);
    expect(find.text('Edited deep item'), findsNothing);
    expect(find.text('Item 56'), findsOneWidget);
  });

  testWidgets(
      'changing a search term immediately retires its in-flight scan, even during debounce',
      (tester) async {
    final port = _Port();
    await tester.pumpWidget(MaterialApp(
        home: QuestionListScreen(bankName: _bank, questionListQuery: port)));
    await tester.pumpAndSettle();
    final stale = Completer<QuestionListPage>();
    port.intercept = (_) => stale.future;
    await tester.enterText(find.byType(TextField), 'first query');
    await tester.pump(const Duration(milliseconds: 401));
    expect(port.afterKeys, [null, null]);
    await tester.enterText(find.byType(TextField), 'Item 115');
    stale.complete(QuestionListPage([_legacy(0, 'first query match')],
        next: const QuestionListFixtureCursor(50)));
    await tester.pump();
    expect(find.text('first query match'), findsNothing);
    expect(port.afterKeys, [null, null]);
    port.intercept = null;
    await tester.pump(const Duration(milliseconds: 401));
    await tester.pumpAndSettle();
    expect(
        find.descendant(
            of: find.byType(PersistedQuestionCard),
            matching: find.text('Item 115')),
        findsOneWidget);
    expect(port.afterKeys, [null, null, null, 50, 100]);
  });

  for (final lateFailure in [false, true]) {
    testWidgets(
        'changed query discards late ${lateFailure ? "failure" : "success"} from previous scroll',
        (tester) async {
      final port = _Port();
      final counts = <int?>[];
      await tester.pumpWidget(MaterialApp(
          home: QuestionListScreen(
              bankName: _bank,
              questionListQuery: port,
              onLoadFinished: counts.add)));
      await tester.pumpAndSettle();
      final old = Completer<QuestionListPage>();
      port.intercept = (_) => old.future;
      final scroll = tester.widget<ListView>(find.byType(ListView)).controller!;
      scroll.jumpTo(scroll.position.maxScrollExtent);
      await tester.pump();
      expect(port.afterKeys, [null, 50]);
      await tester.enterText(find.byType(TextField), 'new query');
      port.intercept = (_) async {
        if (!lateFailure) throw StateError('test-only current read failed');
        return QuestionListPage([_legacy(9, 'new query match')],
            bankCount: 115);
      };
      await tester.pump(const Duration(milliseconds: 410));
      await tester.pump();
      if (lateFailure) {
        old.completeError(StateError('test-only stale failure'));
      } else {
        old.complete(QuestionListPage([_legacy(8, 'stale scroll')]));
      }
      await tester.pumpAndSettle();
      expect(find.text('stale scroll'), findsNothing);
      expect(find.text('Item 1'), findsNothing);
      if (lateFailure) {
        expect(find.text('new query match'), findsOneWidget);
        expect(counts, [115]);
      } else {
        expect(find.byType(PersistedQuestionCard), findsNothing);
        expect(find.text('题库中存在无法安全读取的题目，请重试或修复数据'), findsOneWidget);
        expect(counts, [115, null]);
      }
    });
  }
}
