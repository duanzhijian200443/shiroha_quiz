import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shiroha_quiz/application/backup/backup_restore_gate.dart';
import 'package:shiroha_quiz/application/retrieval/semantic_embedding.dart';
import 'package:shiroha_quiz/application/retrieval/semantic_request.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Matcher _fails(SemanticFailure failure) => throwsA(isA<SemanticException>()
    .having((error) => error.failure, 'failure', failure));

void main() {
  final cancelled = _fails(SemanticFailure.cancelled);
  final expired = _fails(SemanticFailure.deadlineExceeded);

  test('one run owns one lease, including on failure and late delivery',
      () async {
    for (final fails in [false, true]) {
      final gate = BackupRestoreMutationGateState();
      final request = SemanticRequest(gate: gate);
      final resume = Completer<void>();
      var operations = 0;
      void dispatch() {
        request.check();
        operations++;
      }

      final run = request.run(() async {
        expect(gate.activeMutationCount, 1);
        dispatch();
        await resume.future;
        if (fails) throw StateError('fixture');
        dispatch();
        return 7;
      });
      await expectLater(request.run(() async => dispatch()), cancelled);
      expect(gate.activeMutationCount, 1);
      final checked = fails
          ? expectLater(run, throwsStateError)
          : expectLater(run, completion(7));
      resume.complete();
      await checked;
      final count = fails ? 1 : 2;
      expect(operations, count);
      expect(dispatch, cancelled);
      await expectLater(request.run(() async => dispatch()), cancelled);
      await request.close();
      expect(operations, count);
      expect(gate.activeMutationCount, 0);
    }
  });

  test('withdrawal after flush joins the original handle close exactly once',
      () async {
    final gate = BackupRestoreMutationGateState();
    final request = SemanticRequest(gate: gate);
    final temp = await Directory.systemTemp.createTemp('semantic_flush_');
    addTearDown(() => temp.delete(recursive: true));
    final stage = File(p.join(temp.path, 'stage'));
    final flushed = Completer<void>();
    final resume = Completer<void>();
    final closing = Completer<void>();
    final closed = Completer<void>();
    var writes = 0;
    var closes = 0;
    void write() {
      request.check();
      writes++;
    }

    final run = request.run(() async {
      final handle = await stage.open(mode: FileMode.write);
      try {
        write();
        await handle.writeByte(1);
        await handle.flush();
        flushed.complete();
        await resume.future;
        write();
        await handle.writeByte(2);
      } finally {
        closes++;
        closing.complete();
        await closed.future;
        await handle.close();
      }
    });
    final runChecked = expectLater(run, cancelled);
    await flushed.future;
    final joined = request.close();
    expect(identical(request.close(), joined), isTrue);
    expect(write, cancelled);
    var closeReturned = false;
    final observedClose = joined.then((_) => closeReturned = true);
    var drained = false;
    final maintenance = gate.enterQuiescence().then((_) => drained = true);
    await expectLater(
        joined.timeout(Duration.zero), throwsA(isA<TimeoutException>()));
    expect((writes, closes, closeReturned, drained), (1, 0, false, false));
    expect(gate.activeMutationCount, 1);

    resume.complete();
    await closing.future;
    expect(write, cancelled);
    await expectLater(request.run(() async => write()), cancelled);
    expect((writes, closes, closeReturned, drained), (1, 1, false, false));
    expect(gate.activeMutationCount, 1);
    closed.complete();
    await Future.wait([runChecked, observedClose, maintenance]);
    expect((writes, closes, closeReturned, drained), (1, 1, true, true));
    expect(gate.activeMutationCount, 0);
    expect(write, cancelled);
    expect(await stage.readAsBytes(), [1]);
  });

  test('withdrawn SQLite transaction aborts once under its original lease',
      () async {
    sqfliteFfiInit();
    final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    addTearDown(db.close);
    await db.execute('CREATE TABLE staged (value INTEGER)');
    final gate = BackupRestoreMutationGateState();
    final request = SemanticRequest(gate: gate);
    final staged = Completer<void>();
    final resume = Completer<void>();
    final aborting = Completer<void>();
    final finishAbort = Completer<void>();
    var aborts = 0;
    var commits = 0;
    final work = expectLater(request.run(() async {
      await db.execute('BEGIN');
      try {
        await db.insert('staged', {'value': 1});
        staged.complete();
        await resume.future;
        request.check();
        commits++;
        await db.execute('COMMIT');
      } on SemanticException {
        aborts++;
        aborting.complete();
        await finishAbort.future;
        await db.execute('ROLLBACK');
        rethrow;
      }
    }), cancelled);
    await staged.future;
    final drained = gate.enterQuiescence();
    expect(request.check, cancelled);
    resume.complete();
    await aborting.future;
    await expectLater(request.run(() async => commits++), cancelled);
    final closed = request.close();
    expect(identical(request.close(), closed), isTrue);
    expect(gate.activeMutationCount, 1);
    expect((aborts, commits), (1, 0));
    finishAbort.complete();
    await Future.wait([work, closed, drained]);
    expect(gate.activeMutationCount, 0);
    expect(await db.query('staged'), isEmpty);
    expect(request.check, cancelled);
    expect((aborts, commits), (1, 0));
  });

  test('deadline equality retires even if the injected clock moves back',
      () async {
    final gate = BackupRestoreMutationGateState();
    var now = DateTime.utc(2030);
    final deadline = now.add(const Duration(seconds: 1));
    final request =
        SemanticRequest(gate: gate, deadline: deadline, clock: () => now);
    final resume = Completer<void>();
    final run = request.run(() async {
      await resume.future;
      return 7;
    });
    final runChecked = expectLater(run, expired);
    now = deadline;
    expect(request.check, expired);
    now = deadline.subtract(const Duration(hours: 1));
    expect(request.check, expired);
    expect(gate.activeMutationCount, 1);
    resume.complete();
    await runChecked;
    expect(gate.activeMutationCount, 0);
    now = deadline;
    var starts = 0;
    await expectLater(
        SemanticRequest(gate: gate, deadline: deadline, clock: () => now)
            .run(() async => starts++),
        expired);
    expect(starts, 0);
  });

  test(
      'requests born before or during maintenance cannot borrow a reopened LIVE',
      () async {
    final gate = BackupRestoreMutationGateState();
    var starts = 0;
    Future<int> start() async => ++starts;
    final closedBeforeRun = SemanticRequest(gate: gate);
    await closedBeforeRun.close();
    await expectLater(closedBeforeRun.run(start), cancelled);
    for (final failFast in [false, true]) {
      final before = SemanticRequest(gate: gate);
      if (failFast) {
        gate.tryEnterQuiescence();
      } else {
        await gate.enterQuiescence();
      }
      final whileClosed = SemanticRequest(gate: gate);
      await expectLater(SemanticRequest(gate: gate).run(start), cancelled);
      gate.exitQuiescence();
      await expectLater(before.run(start), cancelled);
      await expectLater(whileClosed.run(start), cancelled);
    }
    expect(starts, 0);
    expect(await SemanticRequest(gate: gate).run(start), 1);
    final beforeTerminal = SemanticRequest(gate: gate);
    gate.blockUntilRestart();
    gate.exitQuiescence();
    await expectLater(beforeTerminal.run(start), cancelled);
    await expectLater(SemanticRequest(gate: gate).run(start), cancelled);
    expect(starts, 1);
    expect(gate.activeMutationCount, 0);
  });
}
