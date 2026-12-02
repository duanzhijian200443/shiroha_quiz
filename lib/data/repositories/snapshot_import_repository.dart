part of 'question_repository.dart';

extension SnapshotImportPersistence on QuestionRepository {
  Future<SnapshotTarget> snapshotTarget(String bank) async {
    final db = await _databaseHelper.database;
    return db.transaction((txn) => _snapshotTarget(txn, bank));
  }

  Future<SnapshotTarget> _snapshotTarget(DatabaseExecutor db, String bank,
      {String? anchor}) async {
    final rows = await db.rawQuery(
        'SELECT q.id,bf.folder_name FROM questions q LEFT JOIN bank_folders bf ON bf.bank_name=q.bank_name WHERE q.bank_name=? ${anchor == null ? '' : 'AND q.id=?'} ORDER BY q.created_at,q.id LIMIT 1',
        [bank, if (anchor != null) anchor]);
    if (rows.isEmpty) throw const SnapshotImportException('target_changed');
    final projects = await db.query('project_banks',
        columns: ['project_id'],
        where: 'bank_name=?',
        whereArgs: [bank],
        orderBy: 'project_id');
    return SnapshotTarget(
        bank,
        rows.single['folder_name'] as String?,
        rows.single['id'] as String,
        sha256Hex(utf8.encode(jsonEncode(
            projects.map((p) => p['project_id'] as String).toList()))));
  }

  Future<void> _checkSnapshotTarget(
      DatabaseExecutor db, String bank, String witness) async {
    final parts = jsonDecode(witness) as List;
    final observed =
        await _snapshotTarget(db, bank, anchor: parts.first as String);
    if (observed.witness != witness) {
      throw const SnapshotImportException('target_changed');
    }
  }

  /// Profile-local natural key lookup precedes witness validation so a moved
  /// bank reopens its original draft, and a cleaned-up task returns its receipt.
  Future<String> adoptSnapshot(SnapshotPreview preview, SnapshotTarget target,
      Map<String, dynamic> task) async {
    final db = await _databaseHelper.database;
    return db.transaction((txn) async {
      final prior = await txn.query(snapshotReceiptTable,
          where: 'package_id=? AND bank_name=?',
          whereArgs: [preview.packageId, target.bankName]);
      if (prior.isNotEmpty) {
        if (prior.single['fingerprint'] != preview.fingerprint) {
          throw const SnapshotImportException('idempotency_conflict');
        }
        return prior.single['task_id'] as String;
      }
      await _checkSnapshotTarget(txn, target.bankName, target.witness);
      final id = task['id'] as String;
      await txn.insert('import_tasks', task);
      final diagnostics =
          jsonDecode(task['diagnostics'] as String) as Map<String, dynamic>;
      final initial = ReviewDraftCasPersistence.diagnosticsAfterReviewSave(
          diagnostics: diagnostics,
          reviewExplanationRetentionMode: 'allQuestionTypes',
          reviewDraftRevision: 1);
      final count = await txn.update(
          'import_tasks', {'diagnostics': jsonEncode(initial)},
          where: 'id=? AND status=1 AND diagnostics=?',
          whereArgs: [id, task['diagnostics']]);
      if (count != 1) throw const SnapshotImportException('stale_review');
      await txn.insert(snapshotReceiptTable, {
        'task_id': id,
        'package_id': preview.packageId,
        'fingerprint': preview.fingerprint,
        'bank_name': target.bankName,
        'witness': target.witness,
        'state': 'pending',
        'item_count': preview.items.length
      });
      return id;
    });
  }

  Future<({SnapshotReview review, Map<String, Object?>? task})> loadSnapshot(
      String id) async {
    final db = await _databaseHelper.database;
    return db.transaction((txn) => _readSnapshot(txn, id));
  }

  Future<({SnapshotReview review, Map<String, Object?>? task})> _readSnapshot(
      DatabaseExecutor txn, String id) async {
    final rows = await txn
        .query(snapshotReceiptTable, where: 'task_id=?', whereArgs: [id]);
    if (rows.isEmpty) throw const SnapshotImportException('request_missing');
    final row = rows.single,
        bank = row['bank_name'] as String,
        state = row['state'] as String,
        count = row['item_count'] as int;
    final tasks =
        await txn.query('import_tasks', where: 'id=?', whereArgs: [id]);
    if (state != 'pending') {
      final mapping = Map<String, String>.from(
          jsonDecode((row['mapping'] as String?) ?? '{}') as Map);
      if ((state == 'imported') != mapping.isNotEmpty ||
          mapping.length > count ||
          mapping.values.toSet().length != mapping.length ||
          mapping.values.any((v) => !isCanonicalUuidV4(v)) ||
          (tasks.isNotEmpty && tasks.single['status'] != 2)) {
        throw const SnapshotImportException('recovery_required');
      }
      return (
        task: tasks.firstOrNull,
        review: SnapshotReview(
            taskId: id,
            bankName: bank,
            state: state,
            itemCount: count,
            revision: row['terminal_revision'] as int,
            setId: row['set_id'] as String?,
            mapping: mapping)
      );
    }
    if (tasks.isEmpty) throw const SnapshotImportException('recovery_required');
    final task = tasks.single;
    final meta =
        jsonDecode(task['diagnostics'] as String) as Map<String, dynamic>;
    if (task['status'] != 1 ||
        task['bank_name'] != bank ||
        meta[documentImportEntryMarkerKey] != snapshotEntry ||
        meta[TypedImportCommitPersistence.keyImportStorageRoute] != 'typedV2' ||
        meta[TypedImportCommitPersistence.keyImportStorageReason] !=
            snapshotReason ||
        meta[TypedImportCommitPersistence.keyAttemptState] !=
            'readyForReview' ||
        meta[TypedImportCommitPersistence.keyAttemptNumber] != 1 ||
        meta[importTargetKindMarkerKey] != 'existing' ||
        (meta[TypedImportCommitPersistence.keyReviewDraftRevision] as int) <=
            0) {
      throw const SnapshotImportException('invalid_draft');
    }
    final seed = readDocumentQuestionSetSeed(meta, allowContentTransfer: true);
    if (seed == null || seed.sourceFileId != null) {
      throw const SnapshotImportException('invalid_draft');
    }
    final items = (jsonDecode(task['parsed_data'] as String) as List)
        .map((m) => SnapshotItem.decode(m as Map))
        .toList();
    if (items.length != count ||
        items.map((i) => i.key).toSet().length != count ||
        items.map((i) => i.original.questionId).toSet().length != count ||
        items.map((i) => i.snapshot.reviewItemId).toSet().length != count) {
      throw const SnapshotImportException('invalid_draft');
    }
    return (
      task: task,
      review: SnapshotReview(
          taskId: id,
          bankName: bank,
          state: state,
          itemCount: count,
          items: items,
          revision:
              meta[TypedImportCommitPersistence.keyReviewDraftRevision] as int,
          attemptToken:
              meta[TypedImportCommitPersistence.keyAttemptToken] as String,
          traceId: meta[TypedImportCommitPersistence.keyTraceId] as String)
    );
  }

  Future<void> reconfirmSnapshot(
      SnapshotReview expected, SnapshotTarget observed) async {
    final db = await _databaseHelper.database;
    await db.transaction((txn) async {
      final current = (await _readSnapshot(txn, expected.taskId));
      final r = current.review;
      if (r.state != 'pending' ||
          r.revision != expected.revision ||
          r.bankName != observed.bankName) {
        throw const SnapshotImportException('stale_review');
      }
      await _checkSnapshotTarget(txn, r.bankName, observed.witness);
      final task = current.task!;
      final meta =
          jsonDecode(task['diagnostics'] as String) as Map<String, dynamic>;
      final updated = await txn.update(
          'import_tasks',
          {
            'folder_name': observed.folderName,
            'diagnostics': jsonEncode({
              ...meta,
              TypedImportCommitPersistence.keyReviewDraftRevision:
                  r.revision + 1
            }),
            'parsed_data': jsonEncode([
              for (final i in r.items)
                i.change(decision: ReviewDecision.unreviewed).toMap()
            ])
          },
          where: 'id=? AND status=1 AND diagnostics=?',
          whereArgs: [r.taskId, task['diagnostics']]);
      if (updated != 1) throw const SnapshotImportException('stale_review');
      await txn.update(snapshotReceiptTable, {'witness': observed.witness},
          where: "task_id=? AND state='pending'", whereArgs: [r.taskId]);
    });
  }

  Future<SnapshotReview> _validateSnapshotCommit(
      Transaction txn,
      TypedImportCommitGuard guard,
      String bank,
      List<QuestionDraftV2> requested,
      List<FrozenQuestionV2Write> frozen) async {
    final current = (await _readSnapshot(txn, guard.taskId)).review;
    final accepted = current.acceptedDrafts();
    if (current.bankName != bank ||
        current.revision != guard.reviewDraftRevision ||
        accepted.length != requested.length) {
      throw const SnapshotImportException('stale_review');
    }
    for (var i = 0; i < accepted.length; i++) {
      if (accepted[i] != requested[i]) {
        throw const SnapshotImportException('stale_review');
      }
    }
    if (accepted.isEmpty) return current;
    final receipt = (await txn.query(snapshotReceiptTable,
            columns: ['witness'],
            where: 'task_id=?',
            whereArgs: [guard.taskId]))
        .single;
    await _checkSnapshotTarget(txn, bank, receipt['witness'] as String);
    final indices = [
      for (var i = 0; i < current.items.length; i++)
        if (current.items[i].decision == ReviewDecision.accepted) i
    ];
    final conflicts =
        await _snapshotConflicts(txn, bank, accepted, frozen, indices);
    if (conflicts.isNotEmpty) {
      final first = conflicts.entries.first;
      throw SnapshotImportException(first.value, itemIndex: first.key);
    }
    return current;
  }

  Future<Map<int, String>> previewSnapshotConflicts(
      SnapshotPreview preview, SnapshotTarget target) async {
    final db = await _databaseHelper.database;
    final drafts = preview.drafts;
    return db.transaction((txn) async {
      final prior = await txn.query(snapshotReceiptTable,
          columns: ['fingerprint'],
          where: 'package_id=? AND bank_name=?',
          whereArgs: [preview.packageId, target.bankName]);
      if (prior.isNotEmpty) {
        if (prior.single['fingerprint'] != preview.fingerprint) {
          throw const SnapshotImportException('idempotency_conflict');
        }
        return <int, String>{};
      }
      await _checkSnapshotTarget(txn, target.bankName, target.witness);
      final frozen = [
        for (final d in drafts)
          _mapper.freezeForWrite(
              storageId: d.questionId,
              bankName: target.bankName,
              createdAt: 0,
              draft: d)
      ];
      return _snapshotConflicts(txn, target.bankName, drafts, frozen,
          List.generate(drafts.length, (i) => i));
    });
  }

  Future<Map<int, String>> _snapshotConflicts(
      DatabaseExecutor txn,
      String bank,
      List<QuestionDraftV2> drafts,
      List<FrozenQuestionV2Write> writes,
      List<int> indices) async {
    final conflicts = <int, String>{};
    final signatures = <String, List<int>>{}, legacy = <String, List<int>>{};
    String projection(Map<String, Object?> row) => jsonEncode([
          for (final k in [
            'type',
            'content',
            'options',
            'standard_answer',
            'explanation'
          ])
            row[k]
        ]);
    for (var i = 0; i < drafts.length; i++) {
      final key = generatedCanonical(generatedSemantics(drafts[i]));
      (signatures[key] ??= []).add(indices[i]);
      (legacy[projection(writes[i].questionRow)] ??= []).add(indices[i]);
    }
    for (final group in signatures.values.where((g) => g.length > 1)) {
      for (final index in group) {
        conflicts[index] = 'duplicate_content';
      }
    }
    String? last;
    while (true) {
      final rows = await txn.rawQuery(
          'SELECT q.*,p.payload_schema_version AS ${QuestionV2PersistenceMapper.payloadSchemaVersionAlias},p.payload_json AS ${QuestionV2PersistenceMapper.payloadJsonAlias} FROM questions q LEFT JOIN question_v2_payloads p ON p.question_id=q.id WHERE q.bank_name=? ${last == null ? '' : 'AND q.id>?'} ORDER BY q.id LIMIT 64',
          [bank, if (last != null) last]);
      for (final row in rows) {
        final PersistedQuestion stored;
        try {
          stored = _mapper.decodeJoinedRow(row);
        } on QuestionV2PayloadException {
          throw const SnapshotImportException('invalid_bank_content');
        }
        final matches = stored is TypedPersistedQuestion
            ? signatures[generatedCanonical(generatedSemantics(stored.draft))]
            : legacy[projection(row)];
        for (final i in matches ?? const <int>[]) {
          conflicts[i] = stored is TypedPersistedQuestion
              ? 'duplicate_content'
              : 'legacy_overlap';
        }
      }
      if (rows.length < 64) break;
      last = rows.last['id'] as String;
    }
    return conflicts;
  }

  Future<void> _recordSnapshotResult(Transaction txn, SnapshotReview r,
      List<FrozenQuestionV2Write> writes, String? setId) async {
    final accepted =
        r.items.where((i) => i.decision == ReviewDecision.accepted).toList();
    final mapping = {
      for (var i = 0; i < accepted.length; i++)
        accepted[i].key: writes[i].questionRow['id']
    };
    final count = await txn.update(
        snapshotReceiptTable,
        {
          'state': writes.isEmpty ? 'rejected' : 'imported',
          'terminal_revision': r.revision,
          'set_id': setId,
          'mapping': jsonEncode(mapping)
        },
        where: "task_id=? AND state='pending'",
        whereArgs: [r.taskId]);
    if (count != 1) throw const SnapshotImportException('recovery_required');
  }
}
