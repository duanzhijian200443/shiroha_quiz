import 'dart:convert';
import 'dart:io';
import 'package:shiroha_quiz/domain/backup/backup_failure.dart';
import 'package:shiroha_quiz/domain/backup/backup_manifest.dart';
import 'package:shiroha_quiz/data/repositories/backup_database_authority.dart';
import 'package:shiroha_quiz/services/backup/backup_disk_space.dart';
import 'package:shiroha_quiz/services/backup/backup_restore_runtime.dart';
import 'package:shiroha_quiz/services/file_library/managed_file_storage_adapter.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:shiroha_quiz/application/backup/backup_restore_gate.dart';
import 'package:shiroha_quiz/application/import/snapshot_import.dart';
import 'package:shiroha_quiz/application/import_review/review_session.dart';
import 'package:shiroha_quiz/core/database/database_helper.dart';
import 'package:shiroha_quiz/data/repositories/backup_snapshot_repository.dart';
import 'package:shiroha_quiz/data/repositories/import_task_repository.dart';
import 'package:shiroha_quiz/data/repositories/question_repository.dart';
import 'package:shiroha_quiz/domain/question/question_draft_v2_codec.dart';
import 'package:shiroha_quiz/services/import_review/local_snapshot_import_service.dart';
import 'package:shiroha_quiz/services/task_manager.dart';
import 'services/import_pipeline/local_question_snapshot_fixture.dart'
    as fixture;

class _TestDisk implements BackupDiskSpaceProbe {
  @override
  Future<int?> availableBytes(String path) async => 1 << 40;
}

void main() {
  late Directory liveDirectory;
  TestWidgetsFlutterBinding.ensureInitialized();
  late Database db;
  late LocalSnapshotImportService service;
  late SnapshotPreview preview;
  LocalSnapshotImportService restart() => LocalSnapshotImportService(
      questions: QuestionRepository(),
      manager: TaskManager.forTesting(repository: ImportTaskRepository()));
  Future<void> seed(String id) => db.insert('questions', {
        'id': id,
        'type': 3,
        'content': 'existing',
        'options': '[]',
        'standard_answer': '',
        'created_at': 1,
        'bank_name': 'bank'
      }).then((_) {});
  Future<SnapshotReview> begin() =>
      service.target('bank').then((t) => service.adopt(preview, t));
  Future<SnapshotReview> decide(SnapshotReview r, ReviewDecision d) =>
      service.save(r, [for (final i in r.items) i.change(decision: d)]);
  Matcher failure(String code) => throwsA(
      isA<SnapshotImportException>().having((e) => e.code, 'code', code));
  Future<int> count(String table) async =>
      (await db.rawQuery('SELECT COUNT(*) AS n FROM $table')).single['n']
          as int;
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfiNoIsolate;
  });
  setUp(() async {
    await DatabaseHelper.resetRuntimeProfileForTesting();
    BackupRestoreMutationGate.resetForTesting();
    liveDirectory = await Directory.systemTemp.createTemp('snapshot_live_');
    DatabaseHelper.configureRuntimeProfile(DatabaseRuntimeProfile.explicitFile,
        databasePath: liveDirectory.path);
    db = await DatabaseHelper.instance.database;
    await seed('anchor');
    service = restart();
    preview = service.inspect(
        fixture.pack(fixture.payload(fixture.sampleItems())),
        displayName: 'sample.shiroha-content');
  });
  tearDown(() async {
    await DatabaseHelper.resetRuntimeProfileForTesting();
    await liveDirectory.delete(recursive: true);
  });

  test(
      'real task restores typed edit and explicit decisions; terminal query survives task cleanup',
      () async {
    final both = await Future.wait([begin(), begin()]);
    final initial = both.first;
    expect(both.last.taskId, initial.taskId);
    expect(await count('snapshot_receipts'), 1);
    expect(initial.revision, 1);
    await expectLater(service.finish(initial), failure('review_incomplete'));
    final edit = Map<String, dynamic>.from(
        jsonDecode(initial.items[1].editableJson) as Map)
      ..['answer'] = []
      ..['explanation'] = [
        {'type': 'block_math', 'latex': r'x^{2}'}
      ];
    final changed = await service.save(initial, [
      initial.items[0].change(decision: ReviewDecision.accepted),
      initial.items[1].editJson(jsonEncode(edit)),
      initial.items[2].change(decision: ReviewDecision.accepted)
    ]);
    await expectLater(
        service.save(initial, initial.items), failure('stale_review'));
    expect(await count('questions'), 1);
    expect(await count('question_v2_payloads'), 0);
    expect(await count('imported_question_sets'), 0);
    service = restart();
    final recovered = await service.open(initial.taskId);
    expect(recovered.revision, changed.revision);
    expect(recovered.items[1].working, changed.items[1].working);
    final ready = await decide(recovered, ReviewDecision.accepted);
    final result = await service.finish(ready);
    expect(result.state, 'imported');
    expect(result.mapping.keys, ['q1', 'q2', 'q3']);
    for (final i in ready.items) {
      final id = result.mapping[i.key]!;
      expect(id, isNot(i.working.questionId));
      final row = (await db.query('question_v2_payloads',
              where: 'question_id=?', whereArgs: [id]))
          .single;
      expect(
          const QuestionDraftV2Codec()
              .decode(jsonDecode(row['payload_json'] as String)),
          i.working);
    }
    final members =
        await db.query('imported_question_set_items', orderBy: 'position');
    expect(members.map((m) => m['question_storage_id']), result.mapping.values);
    expect(await service.manager.deleteTask(ready.taskId),
        ImportTaskCleanupStatus.deleted);
    expect(await count('import_tasks'), 0);
    service = restart();
    preview =
        service.inspect(fixture.pack(fixture.payload(fixture.sampleItems())));
    expect((await service.finish(ready)).mapping, result.mapping);
    expect((await begin()).setId, result.setId);
    expect(await count('questions'), 4);
  });

  test(
      'changed witness reopens same identity; same-bank reconfirm resets decisions; deleted bank can close original',
      () async {
    final old = await decide(await begin(), ReviewDecision.accepted);
    await db.delete('questions');
    await seed('replacement');
    final reopened = await begin();
    expect(reopened.taskId, old.taskId);
    expect(reopened.revision, old.revision);
    await expectLater(service.finish(old), failure('target_changed'));
    final rebound =
        await service.reconfirm(reopened, await service.target('bank'));
    expect(rebound.revision, old.revision + 1);
    expect(rebound.items.every((i) => i.decision == ReviewDecision.unreviewed),
        isTrue);
    expect(
        rebound.items.map((i) => i.working), old.items.map((i) => i.working));
    await expectLater(service.finish(old), failure('stale_review'));
    await db.delete('questions');
    final closed =
        await service.finish(await decide(rebound, ReviewDecision.rejected));
    expect(closed.state, 'rejected');
    expect(await count('questions'), 0);
    expect(await count('imported_question_sets'), 0);
    expect((await service.open(old.taskId)).acceptedCount, 0);
  });

  test(
      'immutable fingerprint conflict and different package same typed content',
      () async {
    final r = await service
        .finish(await decide(await begin(), ReviewDecision.accepted));
    expect(r.acceptedCount, 3);
    final items = fixture.sampleItems();
    items[0]['explanation'] = null;
    preview = service.inspect(fixture.pack(fixture.payload(items)));
    await expectLater(begin(), failure('idempotency_conflict'));
    preview = service.inspect(fixture.pack(
        fixture.payload(fixture.sampleItems()),
        edit: (m) => m['packageId'] = 'b94ea482-d164-4115-be86-8eed859129ac'));
    expect(await service.conflicts(preview, await service.target('bank')), {
      0: 'duplicate_content',
      1: 'duplicate_content',
      2: 'duplicate_content'
    });
    final duplicate = await decide(await begin(), ReviewDecision.accepted);
    await expectLater(service.finish(duplicate), failure('duplicate_content'));
    expect(await count('questions'), 4);
    expect((await service.open(duplicate.taskId)).state, 'pending');
  });

  test(
      'two unrelated requests racing to commit the same typed items write one batch',
      () async {
    final first = await decide(await begin(), ReviewDecision.accepted);
    preview = service.inspect(fixture.pack(
        fixture.payload(fixture.sampleItems()),
        edit: (m) => m['packageId'] = 'e94ea482-d164-4115-be86-8eed859129ac'));
    final second = await decide(await begin(), ReviewDecision.accepted);
    Future<String> submit(SnapshotReview r) async {
      try {
        return (await service.finish(r)).state;
      } on SnapshotImportException catch (e) {
        return e.code;
      }
    }

    expect(await Future.wait([submit(first), submit(second)]),
        unorderedEquals(['imported', 'duplicate_content']));
    expect(await count('imported_question_sets'), 1);
    expect(await count('questions'), 4);
  });

  test(
      'double confirmation on the same revision always resolves via original request',
      () async {
    final ready = await decide(await begin(), ReviewDecision.accepted);
    Future<void> submit() async {
      try {
        await service.finish(ready);
      } on SnapshotImportException catch (e) {
        expect(e.code, anyOf('stale_review', 'commit_in_progress'));
      }
    }

    await Future.wait([submit(), submit()]);
    final result = await service.open(ready.taskId);
    expect(result.acceptedCount, 3);
    expect((await service.finish(ready)).mapping, result.mapping);
    expect(await count('imported_question_sets'), 1);
  });

  test('folder drift preserves edits and cannot alter the idempotency identity',
      () async {
    final current = await begin();
    final edit = Map<String, dynamic>.from(
        jsonDecode(current.items.first.editableJson) as Map);
    edit['stem'] = [
      {'type': 'block_math', 'latex': 'x+1'}
    ];
    final changed = await service.save(current, [
      current.items.first.editJson(jsonEncode(edit)),
      ...current.items.skip(1)
    ]);
    final ready = await decide(changed, ReviewDecision.accepted);
    await db
        .insert('bank_folders', {'bank_name': 'bank', 'folder_name': 'moved'});
    await expectLater(service.finish(ready), failure('target_changed'));
    final original = await begin();
    expect(original.taskId, current.taskId);
    expect(original.items.first.working, changed.items.first.working);
    final observed = await service.target('bank');
    await db.update('bank_folders', {'folder_name': 'moved again'},
        where: 'bank_name=?', whereArgs: ['bank']);
    await expectLater(
        service.reconfirm(original, observed), failure('target_changed'));
    expect((await service.open(current.taskId)).revision, ready.revision);
  });

  for (final table in [
    'questions',
    'question_v2_payloads',
    'review_states',
    'imported_question_sets',
    'imported_question_set_items',
    'snapshot_receipts',
    'import_tasks'
  ]) {
    test('failure at $table rolls back formal batch and receipt', () async {
      final r = await decide(await begin(), ReviewDecision.accepted);
      final op = ['snapshot_receipts', 'import_tasks'].contains(table)
          ? 'UPDATE'
          : 'INSERT';
      await db.execute(
          "CREATE TRIGGER synthetic_fault BEFORE $op ON $table BEGIN SELECT RAISE(ABORT,'synthetic'); END");
      await expectLater(service.finish(r), failure('recovery_required'));
      expect(await count('questions'), 1);
      for (final t in [
        'question_v2_payloads',
        'review_states',
        'imported_question_sets',
        'imported_question_set_items'
      ]) {
        expect(await count(t), 0);
      }
      expect((await service.open(r.taskId)).revision, r.revision);
      expect((await db.query('snapshot_receipts')).single['state'], 'pending');
    });
  }

  test(
      'portable B0 scrubs pending and terminal owners; raw rollback preserves them; v38 migrates',
      () async {
    final initial = await begin();
    final result = await service.finish(await service.save(initial, [
      initial.items[0].change(decision: ReviewDecision.accepted),
      initial.items[1].change(decision: ReviewDecision.rejected),
      initial.items[2].change(decision: ReviewDecision.rejected)
    ]));
    expect(result.acceptedCount, 1);
    preview = service.inspect(fixture.pack(
        fixture.payload(fixture.sampleItems()),
        edit: (m) => m['packageId'] = 'c94ea482-d164-4115-be86-8eed859129ac'));
    await begin();
    final temp = await Directory.systemTemp.createTemp('snapshot_test_');
    final raw = '${temp.path}/raw.db',
        portable = '${temp.path}/portable.db',
        old = '${temp.path}/v38.db';
    final backup = BackupSnapshotRepository();
    try {
      await backup.createRawConsistentSnapshot(raw);
      await backup.createSanitizedSnapshot(portable);
      await backup.openRollbackAndValidateSchema(raw);
      await backup.openStagedAndValidate(portable);
      for (final f in [raw, portable]) {
        final copy = await databaseFactory.openDatabase(f);
        try {
          expect(await copy.query('snapshot_receipts'),
              hasLength(f == raw ? 2 : 0));
          expect(await copy.query('import_tasks'), hasLength(f == raw ? 2 : 0));
          expect((await copy.query('imported_question_sets')).single['set_id'],
              result.setId);
          expect(
              (await copy.query('imported_question_set_items'))
                  .single['question_storage_id'],
              result.mapping['q1']);
        } finally {
          await copy.close();
        }
      }
      final contaminated = '${temp.path}/contaminated.db';
      await File(portable).copy(contaminated);
      final candidate = await databaseFactory.openDatabase(contaminated);
      await candidate.insert(
          'snapshot_receipts', (await db.query('snapshot_receipts')).first);
      await candidate.close();
      await expectLater(
          backup.openStagedAndValidate(contaminated),
          throwsA(isA<BackupException>().having(
              (e) => e.failure, 'failure', BackupFailure.databaseInvalid)));
      await File(portable).copy(old);
      final prior = await databaseFactory.openDatabase(old);
      await prior.execute('DROP TABLE snapshot_receipts');
      await prior.setVersion(38);
      await prior.close();
      await backup.openStagedAndValidate(old);
      final migrated = await databaseFactory.openDatabase(old);
      try {
        expect(await migrated.getVersion(), DatabaseHelper.databaseVersion);
        expect(await migrated.query('snapshot_receipts'), isEmpty);
      } finally {
        await migrated.close();
      }
      final managed = await Directory('${temp.path}/managed').create();
      final restore = await Directory('${temp.path}/restore').create();
      final runtime = BackupRestoreRuntime(
          databaseAuthority: SqliteBackupDatabaseAuthority(
              databaseHelper: DatabaseHelper.instance,
              snapshotRepository: backup),
          snapshotRepository: backup,
          managedFileStorage: ManagedFileStorageAdapter(managedRoot: managed),
          restoreRoot: restore,
          managedFilesRoot: managed,
          diskSpaceProbe: _TestDisk());
      final archive = '${temp.path}/roundtrip.shiroha';
      await runtime.exportTo(archive);
      await runtime.prepareRestore(archive);
      await runtime.commitPreparedRestore();
      service.invalidate();
      await service.manager.resetTransientStateForRestore();
      await expectLater(
          service.open(result.taskId), failure('request_expired'));
      service = restart();
      db = await DatabaseHelper.instance.database;
      await expectLater(
          service.open(result.taskId), failure('request_missing'));
      expect(await count('snapshot_receipts'), 0);
      expect(await count('import_tasks'), 0);
      expect((await db.query('imported_question_sets')).single['set_id'],
          result.setId);
    } finally {
      await temp.delete(recursive: true);
    }
  });
}
