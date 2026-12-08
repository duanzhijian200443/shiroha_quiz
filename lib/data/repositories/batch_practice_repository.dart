import 'dart:convert';
import 'dart:math' show min;

import 'package:uuid/uuid.dart';

import '../../application/practice/batch_practice.dart';
import '../../application/practice/immediate_practice.dart';
import '../models/practice_question_view.dart';
import '../../application/practice/practice_origin.dart';
import '../../core/database/ordinary_training_bank_policy.dart';
import '../../core/database/sqflite_runtime.dart';
import '../../domain/attempt/answer_attempt.dart';
import '../models/persisted_question.dart';
import '../persistence/batch_practice_payload.dart';
import '../persistence/question_v2_persistence_mapper.dart';
import 'exact_question_materializer.dart';
import 'practice_confirmation_repository.dart';

const _sessions = 'batch_practice_sessions';
const _items = 'batch_practice_items';
const _uuid = Uuid();

typedef _Row = Map<String, Object?>;

List<BatchPracticeCandidate> batchPracticeCandidates(
        Iterable<PersistedQuestion> questions) =>
    [
      for (final question in questions)
        (
          storageId: question.storageId,
          practiceFingerprint: question.practiceFingerprint
        )
    ];

final class BatchPracticeRepository
    implements BatchPracticeStore, FormalPracticeStore {
  BatchPracticeRepository(this._database);

  // A callback bound to the old composition cannot acquire the restored DB.
  final Future<Database> _database;
  BatchPracticeConflict get _conflict => BatchPracticeConflict();

  @override
  Future<List<BatchPracticeSummary>> listUnfinished(String bank) async {
    final rows = await (await _database).rawQuery('''
      SELECT s.id, s.filter_type, s.phase, COUNT(*) AS total,
             SUM(i.invalid) AS invalid,
             COUNT(CASE WHEN i.invalid=0 AND i.payload IS NOT NULL THEN 1 END) AS answered,
             COUNT(CASE WHEN s.phase='review' AND i.invalid=0 AND i.payload IS NOT NULL
                        AND (i.final_correct IS NULL OR (s.manual_rating=1 AND i.manual_grade IS NULL))
                        THEN 1 END) AS pending
      FROM $_sessions s JOIN $_items i ON i.session_id=s.id
      WHERE s.bank=? AND s.mode='batch' AND substr(s.origin_key,1,8)='["bank",' AND s.phase IN ('answering', 'review')
      GROUP BY s.id, s.filter_type, s.phase ORDER BY s.filter_type
    ''', [bank]);
    return [
      for (final row in rows)
        (
          id: row['id'] as String,
          filterType: row['filter_type'] as int,
          phase: BatchPracticePhase.values.byName(row['phase'] as String),
          total: row['total'] as int,
          answered: row['answered'] as int,
          invalid: row['invalid'] as int,
          pending: row['pending'] as int
        )
    ];
  }

  @override
  Future<BatchPracticeSession?> load(String bank, int filter,
      {String? unfinishedId}) async {
    return (await _database).transaction((txn) async {
      final rows = await txn.query(_sessions,
          where: unfinishedId == null
              ? "bank=? AND filter_type=? AND mode='batch' AND origin_key=?"
              : "bank=? AND filter_type=? AND mode='batch' AND origin_key=? AND id=? AND phase IN ('answering','review')",
          whereArgs: [
            bank,
            filter,
            PracticeOrigin.bank(bank, filter).key,
            if (unfinishedId != null) unfinishedId
          ]);
      return rows.isEmpty ? null : _read(txn, rows.single);
    });
  }

  @override
  Future<BatchPracticeRecap?> readRecap(String sessionId,
      {int? position}) async {
    return (await _database).transaction((txn) async {
      final headers = await txn.query(_sessions,
          where: 'id=? AND phase=?',
          whereArgs: [sessionId, BatchPracticePhase.completed.name]);
      if (headers.isEmpty) return null;
      final session = await _read(txn, headers.single);
      PracticeQuestionContent? source;
      BatchRecapSourceIssue? issue;
      if (position != null) {
        final item = session.items[position];
        final rows = await txn.query('questions',
            columns: ['id'], where: 'id=?', whereArgs: [item.questionId]);
        if (rows.isEmpty) {
          issue = BatchRecapSourceIssue.deleted;
        } else {
          try {
            final questions = await materializeExactQuestions(
                txn, [item.questionId],
                maxIds: 1,
                // Legacy rows have SQLite integer affinity, but the decoder
                // needs actual integers. Typed rows use the sidecar authority.
                acceptsRow: (row) =>
                    row[QuestionV2PersistenceMapper
                            .payloadSchemaVersionAlias] !=
                        null ||
                    (row['type'] is int && row['created_at'] is int));
            final question = questions.single;
            if (question.practiceFingerprint == item.fingerprint) {
              source = PracticeQuestionViewAdapter.fromPersisted(question);
            } else {
              issue = BatchRecapSourceIssue.modified;
            }
          } on QuestionV2PayloadException {
            issue = BatchRecapSourceIssue.unreadable;
          } on FormatException {
            issue = BatchRecapSourceIssue.unreadable;
          }
        }
      }
      return (session: session, source: source, sourceIssue: issue);
    });
  }

  @override
  Future<BatchPracticeSession> start(
          String bank,
          int filter,
          List<BatchPracticeCandidate> questions,
          PracticePreferences preferences,
          {String? replacing}) =>
      _startFormal(PracticeOrigin.bank(bank, filter), bank, questions,
          preferences, PracticeMode.batch,
          replacing: replacing, retainCompleted: true);

  @override
  Future<BatchPracticeSession> startFormal(
          PracticeOrigin origin,
          String bank,
          List<BatchPracticeCandidate> questions,
          PracticePreferences preferences,
          PracticeMode mode,
          {String? replacing}) =>
      _startFormal(origin, bank, questions, preferences, mode,
          replacing: replacing);

  Future<BatchPracticeSession> _startFormal(
      PracticeOrigin origin,
      String bank,
      List<BatchPracticeCandidate> questions,
      PracticePreferences preferences,
      PracticeMode mode,
      {String? replacing,
      bool retainCompleted = false}) async {
    final filter = origin.filterType;
    if (origin.sourceBank != null && origin.sourceBank != bank) {
      throw const FormatException('Practice source bank mismatch');
    }
    return (await _database).transaction((txn) async {
      final previous = await txn.query(_sessions,
          where: 'origin_key=?',
          whereArgs: [origin.key],
          orderBy: "CASE WHEN mode='${mode.name}' THEN 0 ELSE 1 END, id");
      if (retainCompleted && replacing == null) {
        final retained =
            previous.where((row) => row['mode'] == mode.name).singleOrNull;
        if (retained != null) return _read(txn, retained);
      }
      final active = previous
          .where((row) => row['phase'] != BatchPracticePhase.completed.name)
          .toList();
      if (replacing != null) {
        final replaced =
            previous.where((row) => row['id'] == replacing).singleOrNull;
        if (replaced == null ||
            replaced['phase'] != BatchPracticePhase.completed.name ||
            active.isNotEmpty) {
          throw _conflict;
        }
      } else if (active.isNotEmpty) {
        return _read(txn, active.first);
      }
      if (questions.isEmpty) throw StateError('暂时没有可练习的题目');
      final snapshot = await _materializeChunks(
          txn, [for (final question in questions) question.storageId],
          acceptsRow: (row) =>
              (!origin.isBank ||
                  bank == globalWrongBookBankName ||
                  row['bank_name'] == bank) &&
              (filter == -1 ||
                  row['type'] == filter ||
                  (filter == 0 && row['type'] == 1)));
      for (final row in previous) {
        if (row['mode'] == mode.name || row['id'] == replacing) {
          await txn.delete(_sessions, where: 'id=?', whereArgs: [row['id']]);
        }
      }
      final id = _uuid.v4();
      await txn.insert(_sessions, {
        'id': id,
        'bank': bank,
        'origin_key': origin.key,
        'mode': mode.name,
        'session_kind': origin.sessionKind.name,
        'filter_type': filter,
        'strategy': preferences.strategy.name,
        'manual_rating': preferences.manualRating ? 1 : 0
      });
      const batchSize = 64;
      for (var start = 0; start < snapshot.length; start += batchSize) {
        final batch = txn.batch();
        final end = min(start + batchSize, snapshot.length);
        for (var i = start; i < end; i++) {
          final question = snapshot[i];
          final fingerprint = question.practiceFingerprint;
          if (fingerprint != questions[i].practiceFingerprint) {
            throw _conflict;
          }
          final view = PracticeQuestionViewAdapter.fromPersisted(question);
          final isChoice = view.kind == PracticeQuestionKind.singleChoice ||
              view.kind == PracticeQuestionKind.multipleChoice;
          batch.insert(_items, {
            'id': _uuid.v4(),
            'session_id': id,
            'position': i,
            'question_id': question.storageId,
            'fingerprint': fingerprint,
            'modality': isChoice ? 'choice' : 'text'
          });
        }
        await batch.commit(noResult: true);
      }
      return _read(txn, await _header(txn, id));
    });
  }

  @override
  Future<bool> hasUnfinished(PracticeOrigin origin) async =>
      (await (await _database).query(_sessions,
              columns: ['id'],
              where: "origin_key=? AND phase IN ('answering','review')",
              whereArgs: [origin.key],
              limit: 1))
          .isNotEmpty;

  @override
  Future<BatchPracticeSession?> findUnfinished(
          PracticeOrigin origin, PracticeMode preferred,
          {String? id}) async =>
      (await _database).transaction((txn) async {
        final rows = await txn.query(_sessions,
            where:
                "origin_key=? AND phase IN ('answering','review')${id == null ? '' : ' AND id=?'}",
            whereArgs: [origin.key, if (id != null) id],
            orderBy:
                "CASE WHEN mode='${preferred.name}' THEN 0 ELSE 1 END, id");
        return rows.isEmpty ? null : _read(txn, rows.first);
      });

  @override
  Future<BatchPracticeSession?> loadById(String id) async =>
      (await _database).transaction((txn) async {
        final rows = await txn.query(_sessions, where: 'id=?', whereArgs: [id]);
        return rows.isEmpty ? null : _read(txn, rows.single);
      });

  @override
  Future<BatchPracticeSession> revealItem(
      BatchPracticeSession session, String itemId, PracticeJudgement judgement,
      {int? durationMs}) {
    late final BatchPracticeItem revealed;
    return _change(session, {BatchPracticePhase.answering},
        (txn, current) async {
      final item = _item(current, itemId);
      if (current.mode != PracticeMode.immediate ||
          item.settled ||
          item.invalid ||
          item.payload == null ||
          (item.revealed &&
              !(current.strategy == PracticeStrategy.smart &&
                  item.view?.canJudgeShortAnswerAsText == true &&
                  item.finalCorrect == null &&
                  (item.original == PracticeVerdict.none ||
                      item.original == PracticeVerdict.failed)))) {
        throw _conflict;
      }
      var feedback = String.fromCharCodes(judgement.feedback.runes.take(2048));
      final correctness = _correctness(judgement.verdict);
      final updated = await _updateItem(txn, itemId, {
        'revealed': 1,
        if (!item.revealed && durationMs != null)
          'duration_ms': durationMs.clamp(0, 86400000),
        'original': judgement.verdict.name,
        'feedback': feedback,
        'final_correct': correctness,
      });
      if (updated != 1) throw _conflict;
      if (feedback.isNotEmpty) {
        // SQLite drivers can replace unpaired surrogates in model feedback.
        final stored = await txn.query(_items,
            columns: ['feedback'], where: 'id=?', whereArgs: [itemId]);
        feedback = stored.single['feedback'] as String;
      }
      revealed = _updatedAnswer(item,
          payload: item.payload,
          ticket: item.ticket,
          reveal: (verdict: judgement.verdict, feedback: feedback),
          finalCorrect: correctness == null ? null : correctness == 1);
      return {};
    },
        afterAdvance: (current) => _advancedSession(current,
            updateItem: (item) => item.id == itemId ? revealed : item));
  }

  @override
  Future<BatchPracticeSession> savePhoto(
          BatchPracticeSession session, String itemId, AnswerAttempt attempt) =>
      _change(session, {BatchPracticePhase.answering}, (txn, current) async {
        final item = _item(current, itemId);
        if (current.mode != PracticeMode.immediate ||
            item.settled ||
            item.revealed ||
            item.invalid ||
            item.modality != AnswerAttemptModality.text ||
            attempt.modality != AnswerAttemptModality.image ||
            attempt.attemptId != item.id ||
            attempt.questionId != item.questionId ||
            attempt.sessionKind !=
                (current.origin ??
                        PracticeOrigin.bank(current.bank, current.filterType))
                    .sessionKind) {
          throw _conflict;
        }
        AnswerAttemptPayload.validateForModality(
            attempt.modality, attempt.answerPayloadJson);
        await txn.insert('answer_attempts', attempt.toMap());
        await _updateItem(txn, item.id, {
          'modality': 'image',
          'payload': attempt.answerPayloadJson,
          'answered_at': attempt.answeredAt,
          'duration_ms': attempt.durationMs,
          'revealed': 1,
          'original': switch (attempt.correctness) {
            true => 'correct',
            false => 'incorrect',
            null => 'none'
          },
          'final_correct': switch (attempt.correctness) {
            true => 1,
            false => 0,
            null => null
          },
          'feedback': String.fromCharCodes(
              ((jsonDecode(attempt.answerPayloadJson)
                          as Map<String, dynamic>)['feedback'] as String? ??
                      '')
                  .runes
                  .take(2048)),
        });
        return {};
      });

  @override
  Future<BatchPracticeSession> confirmItem(BatchPracticeSession session,
      String itemId, bool correct, int grade) async {
    if (grade < 1 || grade > 4) throw RangeError.range(grade, 1, 4);
    return (await _database).transaction((txn) async {
      final header = await _header(txn, session.id);
      final current = await _read(txn, header);
      final item = _item(current, itemId);
      if (current.mode != PracticeMode.immediate ||
          current.origin?.key != session.origin?.key) {
        throw _conflict;
      }
      if (item.settled) {
        final receipt = await txn.rawQuery('''SELECT r.grade, a.correctness
          FROM practice_confirmations r JOIN answer_attempts a ON a.attempt_id=r.attempt_id
          WHERE r.attempt_id=?''', [item.id]);
        if (receipt.singleOrNull?['grade'] != grade ||
            item.finalCorrect != correct) {
          throw _conflict;
        }
        return current;
      }
      if (current.revision != session.revision ||
          current.phase != BatchPracticePhase.answering ||
          item.invalid ||
          !item.revealed ||
          item.payload == null ||
          item.finalCorrect != correct) {
        throw _conflict;
      }
      final rows = await txn.query(_items, where: 'id=?', whereArgs: [item.id]);
      final row = rows.single;
      final attempt = AnswerAttempt(
          attemptId: item.id,
          questionId: item.questionId,
          sessionKind: current.origin!.sessionKind,
          modality: item.modality,
          answerPayloadJson: item.payload!,
          correctness: item.modality == AnswerAttemptModality.image
              ? switch (item.original) {
                  PracticeVerdict.correct => true,
                  PracticeVerdict.incorrect => false,
                  _ => null
                }
              : correct,
          answeredAt: row['answered_at'] as int,
          durationMs: row['duration_ms'] as int?);
      await writePracticeConfirmation(txn, attempt,
          revision: current.revision,
          grade: grade,
          strategy: current.strategy,
          original: item.original,
          feedback: item.feedback,
          attemptExists: item.modality == AnswerAttemptModality.image);
      await _updateItem(txn, item.id, {'settled': 1, 'manual_grade': grade});
      if (grade == 1) {
        final view = item.view!;
        await txn.insert(_items, {
          'id': _uuid.v4(),
          'session_id': current.id,
          'position': current.items.length,
          'question_id': item.questionId,
          'fingerprint': item.fingerprint,
          'modality': view.kind == PracticeQuestionKind.singleChoice ||
                  view.kind == PracticeQuestionKind.multipleChoice
              ? 'choice'
              : 'text',
        });
      }
      await _advance(txn, current.id, current.revision,
          await _nextImmediate(txn, current.id));
      return _read(txn, await _header(txn, current.id));
    });
  }

  @override
  Future<BatchPracticeSession> skipItem(
          BatchPracticeSession session, String itemId) =>
      _change(session, {BatchPracticePhase.answering}, (txn, current) async {
        final item = _item(current, itemId);
        if (current.mode != PracticeMode.immediate ||
            item.settled ||
            (!item.invalid && (item.payload != null || item.revealed))) {
          throw _conflict;
        }
        await _updateItem(txn, item.id, {'settled': 1});
        return _nextImmediate(txn, current.id);
      });

  Future<_Row> _nextImmediate(Transaction txn, String id) async {
    final next = await txn.query(_items,
        columns: ['position'],
        where: 'session_id=? AND settled=0',
        whereArgs: [id],
        orderBy: 'position',
        limit: 1);
    return next.isEmpty
        ? {'phase': BatchPracticePhase.completed.name}
        : {'current_index': next.single['position']};
  }

  Future<_Row> _header(Transaction txn, String id) async {
    final rows = await txn.query(_sessions, where: 'id=?', whereArgs: [id]);
    return rows.singleOrNull ?? (throw _conflict);
  }

  Future<void> _advance(
      Transaction txn, String id, int revision, _Row changes) async {
    final updated = await txn.update(
        _sessions, {...changes, 'revision': revision + 1},
        where: 'id=? AND revision=?', whereArgs: [id, revision]);
    if (updated != 1) {
      throw _conflict;
    }
  }

  /// Materialize exact surviving identities in this transaction. Invalid items
  /// keep their position, payload and judgement even if the bank later reverts.
  Future<BatchPracticeSession> _read(Transaction txn, _Row header) async {
    final id = header['id'] as String;
    final phase = BatchPracticePhase.values.byName(header['phase'] as String);
    final completed = phase == BatchPracticePhase.completed;
    var revision = header['revision'] as int;
    final rows = await txn.query(_items,
        where: 'session_id=?', whereArgs: [id], orderBy: 'position');
    final candidates = [
      for (final row in rows)
        if (row['invalid'] == 0) row['question_id'] as String
    ];
    final views = <String, PersistedQuestion>{};
    if (!completed && candidates.isNotEmpty) {
      final unique = candidates.toSet().toList();
      for (var offset = 0; offset < unique.length; offset += 64) {
        final chunk = unique.skip(offset).take(64).toList();
        final placeholders = List.filled(chunk.length, '?').join(',');
        final surviving = await txn.query('questions',
            columns: ['id'], where: 'id IN ($placeholders)', whereArgs: chunk);
        if (surviving.isNotEmpty) {
          final ids = [for (final row in surviving) row['id'] as String];
          try {
            for (final question in await materializeExactQuestions(txn, ids,
                maxIds: 64, acceptsRow: _readableLegacy)) {
              views[question.storageId] = question;
            }
          } on Object catch (error) {
            if (error is! QuestionV2PayloadException &&
                error is! FormatException) {
              rethrow;
            }
            for (final questionId in ids) {
              final active = rows.any((row) =>
                  row['question_id'] == questionId &&
                  row['invalid'] == 0 &&
                  row['settled'] == 0);
              try {
                final question = (await materializeExactQuestions(
                        txn, [questionId],
                        maxIds: 1, acceptsRow: _readableLegacy))
                    .single;
                views[questionId] = question;
              } on Object catch (error) {
                if (active ||
                    (error is! QuestionV2PayloadException &&
                        error is! FormatException)) {
                  rethrow;
                }
                // Settled facts remain readable when the optional current source is corrupt.
              }
            }
          }
        }
      }
    }
    final items = <BatchPracticeItem>[];
    var changed = false;
    for (final row in rows) {
      final questionId = row['question_id'] as String;
      final fingerprint = row['fingerprint'] as String;
      final question = views[questionId];
      final wasInvalid = row['invalid'] == 1;
      final sourceMatches = !wasInvalid &&
          !completed &&
          question?.practiceFingerprint == fingerprint;
      // A completed answer card is a receipt. Later source changes cannot
      // revise its settled item count or its idempotent confirmation result.
      final invalid =
          wasInvalid || (!completed && row['settled'] != 1 && !sourceMatches);
      var aiState = BatchAiState.values.byName(row['ai_state'] as String);
      var ticket = row['ticket'] as String?;
      if (invalid && row['invalid'] == 0) {
        if (aiState == BatchAiState.pending ||
            aiState == BatchAiState.sending) {
          aiState = BatchAiState.none;
        }
        ticket = null;
        await txn.update(
            _items, {'invalid': 1, 'ai_state': aiState.name, 'ticket': null},
            where: 'id=?', whereArgs: [row['id']]);
        changed = true;
      }
      items.add(BatchPracticeItem(
          id: row['id'] as String,
          questionId: questionId,
          fingerprint: fingerprint,
          view: sourceMatches
              ? PracticeQuestionViewAdapter.fromPersisted(question!)
              : null,
          modality:
              AnswerAttemptModality.fromDbValue(row['modality'] as String),
          payload: row['payload'] as String?,
          invalid: invalid,
          revealed: row['revealed'] == 1,
          settled: row['settled'] == 1,
          original: PracticeVerdict.values.byName(row['original'] as String),
          feedback: row['feedback'] as String,
          finalCorrect: switch (row['final_correct']) {
            1 => true,
            0 => false,
            _ => null
          },
          manualGrade: row['manual_grade'] as int?,
          aiState: aiState,
          ticket: ticket));
    }
    if (changed) {
      await _advance(txn, id, revision, {});
      revision++;
    }
    return BatchPracticeSession(
        id: id,
        bank: header['bank'] as String,
        origin: PracticeOrigin.parse(header['origin_key'] as String),
        mode: PracticeMode.values.byName(header['mode'] as String),
        filterType: header['filter_type'] as int,
        revision: revision,
        phase: phase,
        currentIndex: header['current_index'] as int,
        strategy: PracticeStrategy.values.byName(header['strategy'] as String),
        manualRating: header['manual_rating'] == 1,
        items: List.unmodifiable(items));
  }

  /// A null result means the action found no eligible items. Discovery of an
  /// invalid question in _read is itself durable, including on a no-op.
  Future<BatchPracticeSession> _change(
      BatchPracticeSession caller,
      Set<BatchPracticePhase> phases,
      Future<_Row?> Function(Transaction, BatchPracticeSession) action,
      {bool replayCompleted = false,
      BatchPracticeSession Function(BatchPracticeSession)?
          afterAdvance}) async {
    return (await _database).transaction((txn) async {
      final header = await _header(txn, caller.id);
      if (header['bank'] != caller.bank ||
          header['filter_type'] != caller.filterType ||
          header['origin_key'] !=
              (caller.origin ??
                      PracticeOrigin.bank(caller.bank, caller.filterType))
                  .key ||
          header['mode'] != caller.mode.name) {
        throw _conflict;
      }
      final phase = BatchPracticePhase.values.byName(header['phase'] as String);
      if (replayCompleted && phase == BatchPracticePhase.completed) {
        return _read(txn, header);
      }
      if (header['revision'] != caller.revision || !phases.contains(phase)) {
        throw _conflict;
      }
      final current = await _read(txn, header);
      final changes = await action(txn, current);
      if (changes == null) return current;
      await _advance(txn, current.id, current.revision, changes);
      if (afterAdvance != null) return afterAdvance(current);
      return _read(txn, await _header(txn, current.id));
    });
  }

  BatchPracticeItem _item(BatchPracticeSession session, String id) =>
      session.items.where((item) => item.id == id).singleOrNull ??
      (throw _conflict);

  Future<int> _updateItem(Transaction txn, String id, _Row changes) =>
      txn.update(_items, changes, where: 'id=?', whereArgs: [id]);

  @override
  Future<BatchPracticeSession> edit(
          BatchPracticeSession session, String itemId, String? payload) =>
      _change(session, {BatchPracticePhase.answering}, (txn, current) async {
        final item = _item(current, itemId);
        if (item.invalid) return null;
        if (item.settled ||
            (current.mode == PracticeMode.immediate && item.revealed)) {
          throw _conflict;
        }
        if (payload != null) {
          decodeBatchPracticePayload(item.modality, payload, view: item.view);
        }
        final updated = await _updateItem(txn, item.id, {
          'payload': payload,
          'answered_at': payload == null
              ? 0
              : DateTime.now().millisecondsSinceEpoch ~/ 1000
        });
        if (updated != 1) {
          throw _conflict;
        }
        return {};
      },
          afterAdvance: (current) => _advancedSession(current,
              updateItem: (item) => item.id == itemId
                  ? _updatedAnswer(item,
                      payload: payload,
                      ticket: item.ticket,
                      finalCorrect: item.finalCorrect)
                  : item));

  // The first read already reconciled the sources and their revision in this
  // transaction. Project only the fields changed by the successful action.
  BatchPracticeSession _advancedSession(BatchPracticeSession current,
          {int? currentIndex,
          BatchPracticeItem Function(BatchPracticeItem)? updateItem}) =>
      BatchPracticeSession(
          id: current.id,
          bank: current.bank,
          origin: current.origin,
          mode: current.mode,
          filterType: current.filterType,
          revision: current.revision + 1,
          phase: current.phase,
          currentIndex: currentIndex ?? current.currentIndex,
          strategy: current.strategy,
          manualRating: current.manualRating,
          items: updateItem == null
              ? current.items
              : List.unmodifiable(current.items.map(updateItem)));

  BatchPracticeItem _updatedAnswer(BatchPracticeItem item,
          {required String? payload,
          required String? ticket,
          required bool? finalCorrect,
          PracticeJudgement? reveal,
          int? manualGrade,
          BatchAiState? aiState}) =>
      BatchPracticeItem(
          id: item.id,
          questionId: item.questionId,
          fingerprint: item.fingerprint,
          view: item.view,
          modality: item.modality,
          payload: payload,
          invalid: item.invalid,
          revealed: reveal != null || item.revealed,
          settled: item.settled,
          original: reveal?.verdict ?? item.original,
          feedback: reveal?.feedback ?? item.feedback,
          finalCorrect: finalCorrect,
          manualGrade: manualGrade ?? item.manualGrade,
          aiState: aiState ?? item.aiState,
          ticket: ticket);

  @override
  Future<BatchPracticeSession> move(BatchPracticeSession session, int index) =>
      _change(
          session, {BatchPracticePhase.answering, BatchPracticePhase.review},
          (txn, current) async {
        RangeError.checkValidIndex(index, current.items);
        return {'current_index': index};
      },
          afterAdvance: (current) =>
              _advancedSession(current, currentIndex: index));

  @override
  Future<BatchPracticeSession> configure(BatchPracticeSession session,
          PracticeStrategy strategy, bool manualRating) =>
      _change(session, {BatchPracticePhase.answering}, (txn, current) async {
        if (current.mode == PracticeMode.immediate &&
            current.items.any((item) => item.revealed || item.settled)) {
          throw _conflict;
        }
        return {
          'strategy': strategy.name,
          'manual_rating': manualRating ? 1 : 0
        };
      });

  @override
  Future<BatchPracticeSession> freeze(BatchPracticeSession session) =>
      _change(session, {BatchPracticePhase.answering}, (txn, current) async {
        if (current.mode != PracticeMode.batch) {
          throw _conflict;
        }
        for (final item in current.items) {
          final payload = item.payload;
          if (item.invalid ||
              payload == null ||
              current.strategy == PracticeStrategy.self) {
            continue;
          }
          final view = item.view!;
          final data =
              decodeBatchPracticePayload(item.modality, payload, view: view);
          var verdict = PracticeVerdict.none;
          var ai = BatchAiState.none;
          if (item.modality == AnswerAttemptModality.choice) {
            final selected =
                (data[view.isTyped ? 'option_ids' : 'labels'] as List)
                    .cast<String>()
                    .toSet();
            verdict = judgePracticeChoice(selected, view.choiceKey);
          } else if (view.kind == PracticeQuestionKind.fillBlank) {
            verdict = judgePracticeFill(
                data['text'] as String, view.comparableAnswer);
          } else if (current.strategy == PracticeStrategy.smart &&
              view.canJudgeShortAnswerAsText &&
              !item.exceedsAiBudget) {
            ai = BatchAiState.pending;
          }
          await _updateItem(txn, item.id, {
            'original': verdict.name,
            'final_correct': _correctness(verdict),
            'ai_state': ai.name
          });
        }
        await txn.update(_items, {'revealed': 1},
            where: 'session_id=?', whereArgs: [current.id]);
        return {'phase': BatchPracticePhase.review.name};
      });

  int? _correctness(PracticeVerdict verdict) => switch (verdict) {
        PracticeVerdict.correct => 1,
        PracticeVerdict.incorrect => 0,
        _ => null
      };

  BatchAiState _aiStateAfterDecision(BatchAiState state) => switch (state) {
        BatchAiState.pending || BatchAiState.sending => BatchAiState.none,
        _ => state,
      };

  @override
  Future<BatchPracticeSession> decide(
          BatchPracticeSession session, String itemId, bool correct,
          {int? manualGrade}) =>
      _change(session, {
        BatchPracticePhase.review,
        if (session.mode == PracticeMode.immediate) BatchPracticePhase.answering
      }, (txn, current) async {
        final item = _item(current, itemId);
        if (item.settled ||
            (current.mode == PracticeMode.immediate && !item.revealed)) {
          throw _conflict;
        }
        if (item.invalid) return null;
        if (item.payload == null) {
          throw _conflict;
        }
        if (manualGrade != null &&
            (!current.manualRating || manualGrade < 1 || manualGrade > 4)) {
          throw ArgumentError.value(manualGrade, 'manualGrade');
        }
        final aiState = _aiStateAfterDecision(item.aiState);
        final updated = await _updateItem(txn, item.id, {
          'final_correct': correct ? 1 : 0,
          if (manualGrade != null) 'manual_grade': manualGrade,
          if (aiState != item.aiState) 'ai_state': aiState.name,
          'ticket': null
        });
        if (updated != 1) throw _conflict;
        return {};
      },
          afterAdvance: (current) =>
              _advancedSession(current, updateItem: (item) {
                if (item.id != itemId) return item;
                return _updatedAnswer(item,
                    payload: item.payload,
                    ticket: null,
                    finalCorrect: correct,
                    manualGrade: manualGrade,
                    aiState: _aiStateAfterDecision(item.aiState));
              }));

  @override
  Future<BatchPracticeSession> claim(
          BatchPracticeSession session, List<String> itemIds, String ticket,
          {required bool retry}) =>
      _change(session, {BatchPracticePhase.review}, (txn, current) async {
        if (ticket.trim().isEmpty) throw ArgumentError.value(ticket, 'ticket');
        final wanted = itemIds.toSet();
        if (wanted.length != itemIds.length ||
            !current.items.map((i) => i.id).toSet().containsAll(wanted)) {
          throw _conflict;
        }
        final allowed = {
          BatchAiState.pending,
          if (retry) ...[BatchAiState.sending, BatchAiState.failed]
        };
        var changed = false;
        for (final item in current.items) {
          if (!wanted.contains(item.id) ||
              item.invalid ||
              item.finalCorrect != null ||
              !allowed.contains(item.aiState) ||
              item.exceedsAiBudget) {
            continue;
          }
          await _updateItem(txn, item.id,
              {'ai_state': BatchAiState.sending.name, 'ticket': ticket});
          changed = true;
        }
        return changed ? {} : null;
      });

  @override
  Future<BatchPracticeSession> finish(String sessionId, String ticket,
      Map<String, PracticeJudgement> results) async {
    return (await _database).transaction((txn) async {
      final current = await _read(txn, await _header(txn, sessionId));
      if (current.phase != BatchPracticePhase.review) return current;
      var changed = false;
      for (final item in current.items) {
        if (item.invalid ||
            item.aiState != BatchAiState.sending ||
            item.ticket != ticket) {
          continue;
        }
        final judgement = results[item.id];
        final verdict = switch (judgement?.verdict) {
          PracticeVerdict.correct => PracticeVerdict.correct,
          PracticeVerdict.incorrect => PracticeVerdict.incorrect,
          PracticeVerdict.partial => PracticeVerdict.partial,
          _ => PracticeVerdict.failed,
        };
        final feedback =
            String.fromCharCodes((judgement?.feedback ?? '').runes.take(2048));
        await _updateItem(txn, item.id, {
          'ai_state': verdict == PracticeVerdict.failed
              ? BatchAiState.failed.name
              : BatchAiState.done.name,
          'ticket': null,
          'original': verdict.name,
          'feedback': feedback,
          'final_correct': _correctness(verdict)
        });
        changed = true;
      }
      if (!changed) return current;
      await _advance(txn, current.id, current.revision, {});
      return _read(txn, await _header(txn, current.id));
    });
  }

  @override
  Future<BatchPracticeSession> confirm(BatchPracticeSession session) =>
      _change(session, {BatchPracticePhase.review}, (txn, current) async {
        if (current.mode != PracticeMode.batch) {
          throw _conflict;
        }
        if (!current.readyToConfirm) {
          // Keep any newly discovered invalidation and show the remaining
          // undecided items even if this caller held an obsolete ready view.
          if (current.revision != session.revision) return null;
          throw StateError('请先完成所有已答题目的判定和评级');
        }
        final rows = await txn.query(_items,
            columns: ['id', 'answered_at'],
            where: 'session_id=?',
            whereArgs: [current.id]);
        final times = {
          for (final row in rows) row['id'] as String: row['answered_at'] as int
        };
        for (final item in current.items) {
          if (item.invalid || item.payload == null) continue;
          decodeBatchPracticePayload(item.modality, item.payload!,
              view: item.view);
          final correct = item.finalCorrect!;
          final grade =
              current.manualRating ? item.manualGrade! : (correct ? 3 : 1);
          final attempt = AnswerAttempt(
              attemptId: item.id,
              questionId: item.questionId,
              sessionKind: current.origin!.sessionKind,
              modality: item.modality,
              answerPayloadJson: item.payload!,
              correctness: correct,
              answeredAt: times[item.id]!);
          await writePracticeConfirmation(txn, attempt,
              revision: current.revision,
              grade: grade,
              strategy: current.strategy,
              original: item.original,
              feedback: item.feedback);
        }
        await txn.update(_items, {'settled': 1, 'revealed': 1},
            where: 'session_id=?', whereArgs: [current.id]);
        return {'phase': BatchPracticePhase.completed.name};
      }, replayCompleted: true);
}

Future<List<PersistedQuestion>> _materializeChunks(
    DatabaseExecutor db, List<String> ids,
    {bool Function(Map<String, Object?> row)? acceptsRow}) async {
  if (ids.isEmpty || ids.toSet().length != ids.length) {
    throw const FormatException('Invalid exact question selection.');
  }
  final result = <PersistedQuestion>[];
  for (var offset = 0; offset < ids.length; offset += 64) {
    result.addAll(await materializeExactQuestions(
        db, ids.skip(offset).take(64).toList(),
        maxIds: 64, acceptsRow: acceptsRow));
  }
  return result;
}

bool _readableLegacy(Map<String, Object?> row) =>
    row[QuestionV2PersistenceMapper.payloadSchemaVersionAlias] != null ||
    (row['type'] is int && row['created_at'] is int);
