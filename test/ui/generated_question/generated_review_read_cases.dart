import 'package:flutter_test/flutter_test.dart';
import 'package:shiroha_quiz/application/generated_question/generated_question_service.dart';
import 'package:shiroha_quiz/data/repositories/generated_proposal_reader.dart';
import 'package:shiroha_quiz/domain/generated_question/generated_question_contract.dart';
import 'package:shiroha_quiz/domain/source/source_ref.dart';
import 'package:shiroha_quiz/ui/generated_question/generated_proposal_controllers.dart';
// ignore: depend_on_referenced_packages
import 'package:sqflite_common/sqflite_logger.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:uuid/uuid.dart';

import '../../application/generated_question/external_origin_test_support.dart'
    show insertPendingGeneratedHistory;
import 'generated_ui_test_support.dart';

typedef _Read = ({
  String sql,
  List<Object?> arguments,
  DatabaseExecutor client
});

GeneratedProposalReviewController _review(
    GeneratedUiHarness h, GeneratedQuestionProposal proposal) {
  final controller = GeneratedProposalReviewController(
      proposalId: proposal.proposalId,
      factory: h.authority,
      service: h.storage.service);
  addTearDown(() {
    if (!controller.disposed) controller.dispose();
  });
  return controller;
}

Future<List<_Read>> _observeSelects(GeneratedUiHarness h,
    {void Function(String sql)? onSelect}) async {
  final reads = <_Read>[];
  var observing = false;
  final previous = databaseFactory;
  addTearDown(() => databaseFactoryOrNull = previous);
  // ignore: experimental_member_use
  databaseFactoryOrNull = SqfliteDatabaseFactoryLogger(previous,
      options: SqfliteLoggerOptions(log: (event) {
    if (observing &&
        event is SqfliteLoggerSqlEvent<List<Map<String, Object?>>> &&
        event.sql.trimLeft().startsWith('SELECT')) {
      reads.add((
        sql: event.sql,
        arguments: event.arguments as List<Object?>? ?? const [],
        client: event.client
      ));
      onSelect?.call(event.sql);
    }
  }));
  await h.storage.reopen();
  observing = true;
  return reads;
}

Future<GeneratedQuestionProposal> _retainedReview(GeneratedUiHarness h,
    List<GeneratedEvidence> evidence, List<Map<String, Object?>> items) {
  final input = GeneratedQuestionAdmission(idFactory: const Uuid().v4)
      .admitContent(submission(items: items), evidence);
  return insertPendingGeneratedHistory(h.storage, input,
      owner: h.fixtureSession.localOwner);
}

Future<void> _projectTarget(
    GeneratedUiHarness h, List<GeneratedEvidence> sources) async {
  final db = h.storage.db;
  await db.insert('projects',
      {'project_id': 'project', 'display_name': 'Space', 'created_at': 0});
  await db
      .insert('project_banks', {'project_id': 'project', 'bank_name': 'bank'});
  for (final source in sources) {
    await db.insert(
        'project_files', {'project_id': 'project', 'file_id': source.fileId});
  }
  h.storage.target = GeneratedTarget(
      bankName: 'bank',
      folderName: 'folder',
      projectId: 'project',
      projectBankNames: ['bank']);
}

void registerGeneratedReviewReadCases(GeneratedUiHarness Function() harness) {
  test('50 items with 400 Project references read eight distinct files once',
      () async {
    final h = harness();
    final sources = <GeneratedEvidence>[];
    for (var i = 0; i < 8; i++) {
      sources.addAll(await h.addSource(
          file: 'file-$i',
          key: 'evidence-$i',
          source: '11111111-1111-4111-8111-${i.toString().padLeft(12, '0')}'));
    }
    await _projectTarget(h, sources);
    final keys = sources.reversed.map((e) => e.evidenceKey).toList();
    final p = await h.stage(items: [
      for (var i = 0; i < 50; i++)
        candidate(key: 'item-$i', stem: 'Synthetic item $i', evidence: keys)
    ], evidence: sources);
    final reads = await _observeSelects(h);
    final review = await h.fixtureSession.readReview(p.proposalId);
    expect(review.evidence.keys, p.items.map((item) => item.itemId));
    for (final states in review.evidence.values) {
      expect(states, [
        for (final e in sources.reversed)
          {
            'evidenceKey': e.evidenceKey,
            'status': 'authorized',
            'currentRevision': e.artifactRevision,
            'currentDigest': e.artifactDigest,
          },
      ]);
    }
    expect(reads.map((r) => r.client).toSet().single, isA<Transaction>());
    expect(reads, hasLength(5 + 1));
    final lookup = reads.last;
    expect(lookup.arguments,
        unorderedEquals([for (final e in sources) e.fileId, 'project']));
    final rows = await h.storage.db.rawQuery(lookup.sql, lookup.arguments);
    expect(rows, hasLength(8));
    expect(
        rows.first.keys,
        unorderedEquals(
            ['file_id', 'artifact_id', 'revision', 'payload_sha256']));
    final plan = await h.storage.db
        .rawQuery('EXPLAIN QUERY PLAN ${lookup.sql}', lookup.arguments);
    expect(plan.map((row) => row['detail']),
        everyElement(isNot(contains('SCAN'))));
  });

  test('retained sources cross two key batches and close between them',
      () async {
    final h = harness();
    final first = (await h.addSource(file: 'file-0', key: 'key-0')).single;
    final last = (await h.addSource(
            file: 'file-256',
            key: 'key-256',
            source: '22222222-2222-4222-8222-222222222222'))
        .single;
    final sources = [
      first,
      for (var i = 1; i < 256; i++)
        GeneratedEvidence(
            evidenceKey: 'key-$i',
            sourceRef: first.sourceRef,
            fileId: 'file-$i',
            artifactRevision: 1,
            artifactDigest: first.artifactDigest),
      last
    ];
    // STAGE admits at most 256 context entries. The retained reader accepts
    // up to 50 items with eight soft references each.
    final p = await _retainedReview(h, sources, [
      for (var i = 0; i < sources.length; i += 8)
        candidate(
            key: 'item-$i',
            stem: 'Synthetic item $i',
            evidence:
                sources.skip(i).take(8).map((e) => e.evidenceKey).toList())
    ]);
    var closeOnLookup = false;
    final reads = await _observeSelects(h, onSelect: (sql) {
      if (closeOnLookup && sql.contains(' FROM parsed_artifacts ')) {
        h.fixtureSession.close();
      }
    });
    final review = await h.fixtureSession.readReview(p.proposalId);
    expect(reads, hasLength(5 + 2));
    expect(reads.map((r) => r.client).toSet().single, isA<Transaction>());
    expect(reads[5].arguments, sources.take(256).map((e) => e.fileId));
    expect(reads[6].arguments, [last.fileId]);
    expect(review.evidence.keys, p.items.map((i) => i.itemId));
    expect(review.evidence.values.expand((states) => states), [
      for (final e in sources)
        {
          'evidenceKey': e.evidenceKey,
          'status': e == first || e == last ? 'authorized' : 'unavailable',
          'currentRevision': e == first || e == last ? 1 : null,
          'currentDigest': e == first || e == last ? e.artifactDigest : null,
        }
    ]);
    reads.clear();
    closeOnLookup = true;
    await expectLater(h.fixtureSession.readReview(p.proposalId),
        failure(GeneratedFailure.unauthorized));
    expect(reads, hasLength(5 + 1));
  });

  test(
      'references to one file resolve their own artifact identity, revision and digest',
      () async {
    final h = harness();
    final current = (await h.addSource()).single;
    GeneratedEvidence claim(String key,
            {SourceRef? source, int revision = 1, String? digest}) =>
        GeneratedEvidence(
            evidenceKey: key,
            sourceRef: source ?? current.sourceRef,
            fileId: current.fileId,
            artifactRevision: revision,
            artifactDigest: digest ?? current.artifactDigest);
    final sources = [
      current,
      claim('revision', revision: 2),
      claim('digest', digest: 'a' * 64),
      claim('replaced',
          source: SourceRef.document(
              sourceId: '22222222-2222-4222-8222-222222222222')),
      claim('point',
          source: SourceRef.at(
              sourceId: current.sourceRef.sourceId,
              point: SourcePoint.page(pageNumber: 1))),
    ];
    final p = await _retainedReview(h, sources, [
      candidate(evidence: ['replaced', 'revision', 'point']),
      candidate(key: 'other', stem: 'Other', evidence: ['digest', 'evidence']),
    ]);
    final review = await h.fixtureSession.readReview(p.proposalId);
    Map<String, Object?> state(String key, String status) => {
          'evidenceKey': key,
          'status': status,
          'currentRevision': status == 'unavailable' ? null : 1,
          'currentDigest':
              status == 'unavailable' ? null : current.artifactDigest,
        };
    expect(review.evidence, {
      p.items.first.itemId: [
        state('replaced', 'unavailable'),
        state('revision', 'stale'),
        state('point', 'authorized')
      ],
      p.items.last.itemId: [
        state('digest', 'stale'),
        state('evidence', 'authorized')
      ],
    });

    await h.storage.db.update('parsed_artifacts', {'revision': 3},
        where: 'file_id=?', whereArgs: [current.fileId]);
    await expectLater(
        h.storage.service.flush(
            GeneratedReviewFlush.fromJson({
              'proposalId': p.proposalId,
              'expectedReviewRevision': p.reviewRevision,
              'operations': [
                {
                  'type': 'acknowledge',
                  'itemId': p.items.first.itemId,
                  'evidenceState': review.evidence[p.items.first.itemId]
                }
              ]
            }),
            h.fixtureSession.confirmDisplayedTarget(p.target)),
        failure(GeneratedFailure.staleEvidence));
    await h.storage.db.update('parsed_artifacts', {'payload_sha256': 'x' * 64},
        where: 'file_id=?', whereArgs: [current.fileId]);
    await expectLater(h.fixtureSession.readReview(p.proposalId),
        failure(GeneratedFailure.invalidSubmission));
  });

  test('50 uncited items load and refresh through the real Review controller',
      () async {
    final h = harness();
    final p = await h.stage(items: [
      for (var i = 0; i < 50; i++)
        candidate(key: 'item-$i', stem: 'Synthetic item $i')
    ]);
    final controller = _review(h, p);
    final reads = await _observeSelects(h);

    void checkRead() {
      expect(controller.lastError, isNull);
      expect(controller.evidence.keys, p.items.map((item) => item.itemId));
      expect(controller.evidence.values, everyElement(isEmpty));
      final identityTransactions = reads
          .where((r) => r.sql.contains(' FROM app_settings '))
          .map((r) => r.client)
          .toSet();
      final proposalReads = reads
          .where((r) =>
              !identityTransactions.contains(r.client) &&
              r.sql.contains(' FROM generated_question_'))
          .toList();
      for (final table in generatedProposalTableNames) {
        expect(
            proposalReads.where((r) => r.sql.contains(' FROM $table WHERE ')),
            hasLength(1),
            reason: table);
      }
      expect(proposalReads, hasLength(5));
      expect(proposalReads.map((r) => r.client).toSet().single,
          isA<Transaction>());
      expect(
          reads.where((r) =>
              r.sql.contains(' FROM library_files ') ||
              r.sql.contains(' FROM parsed_artifacts ')),
          isEmpty);
    }

    await controller.load();
    checkRead();
    reads.clear();
    await controller.refreshEvidence();
    checkRead();
    expect(reads, hasLength(5));
  });

  test(
      'closing the Review during catalog load releases neither snapshot nor catalog',
      () async {
    final h = harness();
    final p = await h.stage();
    final controller = _review(h, p);
    await _observeSelects(h, onSelect: (sql) {
      if (!controller.disposed && sql.contains(' FROM project_banks ')) {
        controller.dispose();
      }
    });
    await controller.load();
    expect(controller.disposed, isTrue);
    expect(controller.session!.isCurrent, isFalse);
    expect(controller.proposal, isNull);
    expect(controller.evidence, isEmpty);
    expect(controller.targets, isEmpty);
  });

  test(
      'ordered item sources share the Proposal transaction and refresh keeps local edits',
      () async {
    final h = harness();
    final sources = [
      ...await h.addSource(),
      ...await h.addSource(
          file: 'second',
          key: 'other',
          source: '22222222-2222-4222-8222-222222222222')
    ];
    await _projectTarget(h, sources);
    final p = await h.stage(items: [
      candidate(key: 'z', evidence: ['other', 'evidence']),
      candidate(key: 'a', stem: 'Uncited'),
      candidate(key: 'b', stem: 'Cited', evidence: ['evidence']),
    ], evidence: sources);
    final controller = _review(h, p);
    final reads = await _observeSelects(h);
    await controller.load();
    expect(controller.lastError, isNull);
    controller.edit({
      'field': 'stem',
      'itemId': p.items.first.itemId,
      'value': [
        {'type': 'text', 'text': 'Unsaved'}
      ]
    });
    final loaded = controller.proposal, edited = controller.workingItems;
    final operations = controller.localPendingOperations;
    await h.storage.db
        .delete('project_files', where: 'file_id=?', whereArgs: ['second']);
    await h.storage.db.insert('projects',
        {'project_id': 'other', 'display_name': 'Other', 'created_at': 0});
    await h.storage.db
        .insert('project_files', {'project_id': 'other', 'file_id': 'second'});
    await h.storage.db.update('parsed_artifacts', {'revision': 2},
        where: 'file_id=?', whereArgs: ['source-file']);
    reads.clear();
    await controller.refreshEvidence();
    expect(controller.lastError, isNull);
    expect(controller.proposal, same(loaded));
    expect(controller.workingItems, same(edited));
    expect(controller.localPendingOperations, operations);
    expect(controller.loadedReviewRevision, 0);
    expect(controller.evidence.keys, p.items.map((item) => item.itemId));
    expect(
        controller.evidence.values.map((states) => [
              for (final state in states.cast<Map>())
                (state['evidenceKey'], state['status'])
            ]),
        [
          [('other', 'unavailable'), ('evidence', 'stale')],
          [],
          [('evidence', 'stale')]
        ]);
    expect(reads, hasLength(5 + 1));
    expect(reads.map((r) => r.client).toSet().single, isA<Transaction>());
  });

  test(
      'refresh with a remotely rebound target retains the displayed target, sources and edits',
      () async {
    final h = harness();
    final sources = await h.addSource();
    final p = await h.stage(items: [
      candidate(evidence: ['evidence'])
    ], evidence: sources);
    final db = h.storage.db;
    await db.insert('projects',
        {'project_id': 'project', 'display_name': 'Space', 'created_at': 0});
    await db.insert(
        'project_banks', {'project_id': 'project', 'bank_name': 'bank'});
    final current = _review(h, p), other = _review(h, p);
    await current.load();
    await other.load();
    final itemId = p.items.single.itemId;
    final original = current.evidence;
    expect((original[itemId]!.single as Map)['status'], 'authorized');
    current.decide(itemId, GeneratedDecision.accepted);
    final operations = current.localPendingOperations;
    other.rebind(other.targets
        .singleWhere((c) => c.target.projectId == 'project')
        .target);
    expect(await other.save(other.target!), isTrue);
    await current.refreshEvidence();
    expect(current.lastError, contains('其他窗口修改'));
    expect(current.hasConflict, isTrue);
    expect(current.loadedReviewRevision, 0);
    expect(current.target!.projectId, isNull);
    expect(current.workingItems.single.decision, GeneratedDecision.accepted);
    expect(current.localPendingOperations, operations);
    expect(current.evidence, same(original));
    expect(await current.save(current.target!), isFalse);
    expect(await current.prepareTerminal(), isNull);
    await current.discardAndReload();
    expect(current.target!.projectId, 'project');
    expect(current.loadedReviewRevision, 1);
    expect((current.evidence[itemId]!.single as Map)['status'], 'unavailable');
  });

  test('refresh detects another window committing the same Review revision',
      () async {
    final h = harness();
    final p = await h.stage();
    final current = _review(h, p), other = _review(h, p);
    final id = p.items.single.itemId;
    await other.load();
    other.decide(id, GeneratedDecision.accepted);
    expect(await other.save(other.target!), isTrue);
    await current.load();
    current.decide(id, GeneratedDecision.deferred);
    final previous = current.evidence;
    final preview = (await other.prepareTerminal())!;
    await other.confirmTerminal(preview);
    expect(other.receipt, isNotNull);
    await other.refreshEvidence();
    expect(other.lastError, isNull);
    await current.refreshEvidence();
    expect(current.hasConflict, isTrue);
    expect(current.lastError, contains('其他终态'));
    expect(current.loadedReviewRevision, preview.revision);
    expect(current.evidence, same(previous));
    expect(current.workingItems.single.decision, GeneratedDecision.deferred);
    expect(current.hasPending, isTrue);
  });

  test('corrupt final working row releases no partial Review or source states',
      () async {
    final h = harness();
    final p = await h
        .stage(items: [candidate(), candidate(key: 'other', stem: 'Other')]);
    final current = _review(h, p), fresh = _review(h, p);
    await current.load();
    final previous = current.evidence;
    await h.storage.db.update(
        'generated_question_review_state', {'working_json': '{}'},
        where: 'proposal_id=? AND item_id=?',
        whereArgs: [p.proposalId, p.items.last.itemId]);
    await current.refreshEvidence();
    expect(current.lastError, contains('无法安全读取'));
    expect(current.evidence, same(previous));
    await fresh.load();
    expect(fresh.lastError, current.lastError);
    expect(fresh.proposal, isNull);
    expect(fresh.evidence, isEmpty);
  });

  test(
      'target catalog keeps ordered complete snapshots for 20 banks and 10 projects',
      () async {
    final h = harness();
    final db = h.storage.db;
    String bankName(int i) => 'bank-${i.toString().padLeft(2, '0')}';
    final banks = ['bank', for (var i = 1; i <= 19; i++) bankName(i)];
    for (final bank in banks.skip(1).toList().reversed) {
      if (bank != 'bank-01') {
        await db
            .insert('bank_folders', {'bank_name': bank, 'folder_name': 'f'});
      }
    }
    for (final bank in ['bank-01', 'bank-02']) {
      await db.insert('questions', {
        'id': 'question-$bank',
        'type': 0,
        'content': 'Synthetic',
        'standard_answer': 'Synthetic',
        'created_at': 0,
        'bank_name': bank,
      });
    }
    for (var i = 9; i >= 0; i--) {
      await db.insert('projects', {
        'project_id': 'p$i',
        'display_name': 'Space $i',
        'created_at': 0,
      });
      for (final bank in [
        'relation-only',
        if (i < 9) 'bank-02',
        if (i.isEven) 'bank-01'
      ]) {
        await db
            .insert('project_banks', {'project_id': 'p$i', 'bank_name': bank});
      }
    }

    final reads = await _observeSelects(h);
    final choices = await h.fixtureSession.targets();
    expect(reads, hasLength(4));
    expect(reads.map((r) => r.client).toSet().single, isA<Transaction>());
    expect(choices.map((c) => (c.target.bankName, c.target.projectId)), [
      for (final bank in banks) ...[
        (bank, null),
        if (bank == 'bank-01')
          for (var i = 0; i < 9; i += 2) (bank, 'p$i'),
        if (bank == 'bank-02')
          for (var i = 0; i < 9; i++) (bank, 'p$i'),
      ]
    ]);
    for (final choice in choices) {
      final target = choice.target;
      expect(
          target.folderName,
          switch (target.bankName) {
            'bank' => 'folder',
            'bank-01' => null,
            _ => 'f'
          });
      if (target.projectId == null) {
        expect(choice.projectName, isNull);
        expect(target.projectBankNames, isEmpty);
      } else {
        final i = int.parse(target.projectId!.substring(1));
        expect(choice.projectName, 'Space $i');
        expect(target.projectBankNames,
            [if (i.isEven) 'bank-01', 'bank-02', 'relation-only']);
      }
    }
  });
}
