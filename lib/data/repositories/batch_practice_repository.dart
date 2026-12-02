import 'package:uuid/uuid.dart';

import '../../application/practice/batch_practice.dart';
import '../../application/practice/immediate_practice.dart';
import '../models/practice_question_view.dart';
import '../../core/database/batch_practice_v38_schema.dart';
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

final class BatchPracticeRepository implements BatchPracticeStore {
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
      WHERE s.bank=? AND s.phase IN ('answering', 'review')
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
              ? 'bank=? AND filter_type=?'
              : "bank=? AND filter_type=? AND id=? AND phase IN ('answering','review')",
          whereArgs: [bank, filter, if (unfinishedId != null) unfinishedId]);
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
  Future<BatchPracticeSession> start(String bank, int filter,
      List<BatchPracticeCandidate> questions, PracticePreferences preferences,
      {String? replacing}) async {
    return (await _database).transaction((txn) async {
      final previous = await txn.query(_sessions,
          where: 'bank=? AND filter_type=?', whereArgs: [bank, filter]);
      if (replacing != null) {
        if (previous.singleOrNull?['id'] != replacing ||
            previous.single['phase'] != BatchPracticePhase.completed.name) {
          throw _conflict;
        }
      } else if (previous.isNotEmpty) {
        return _read(txn, previous.single);
      }
      if (questions.isEmpty) throw StateError('暂时没有可练习的题目');
      final snapshot = await materializeExactQuestions(
          txn, [for (final question in questions) question.storageId],
          maxIds: batchPracticeQuestionLimit,
          acceptsRow: (row) =>
              (bank == globalWrongBookBankName || row['bank_name'] == bank) &&
              (filter == -1 ||
                  row['type'] == filter ||
                  (filter == 0 && row['type'] == 1)));
      if (replacing != null) {
        await txn.delete(_sessions, where: 'id=?', whereArgs: [replacing]);
      }
      final id = _uuid.v4();
      await txn.insert(_sessions, {
        'id': id,
        'bank': bank,
        'filter_type': filter,
        'strategy': preferences.strategy.name,
        'manual_rating': preferences.manualRating ? 1 : 0
      });
      for (var i = 0; i < snapshot.length; i++) {
        final question = snapshot[i];
        final fingerprint = question.practiceFingerprint;
        if (fingerprint != questions[i].practiceFingerprint) throw _conflict;
        final view = PracticeQuestionViewAdapter.fromPersisted(question);
        final isChoice = view.kind == PracticeQuestionKind.singleChoice ||
            view.kind == PracticeQuestionKind.multipleChoice;
        await txn.insert(_items, {
          'id': _uuid.v4(),
          'session_id': id,
          'position': i,
          'question_id': question.storageId,
          'fingerprint': fingerprint,
          'modality': isChoice ? 'choice' : 'text'
        });
      }
      return _read(txn, await _header(txn, id));
    });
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
    if (updated != 1) throw _conflict;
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
      final placeholders = List.filled(candidates.length, '?').join(',');
      final surviving = await txn.query('questions',
          columns: ['id'],
          where: 'id IN ($placeholders)',
          whereArgs: candidates);
      if (surviving.isNotEmpty) {
        final questions = await materializeExactQuestions(
            txn, [for (final row in surviving) row['id'] as String],
            maxIds: batchPracticeQuestionLimit);
        for (final question in questions) {
          views[question.storageId] = question;
        }
      }
    }
    final items = <BatchPracticeItem>[];
    var changed = false;
    for (final row in rows) {
      final questionId = row['question_id'] as String;
      final fingerprint = row['fingerprint'] as String;
      final question = views[questionId];
      // A completed answer card is a receipt. Later source changes cannot
      // revise its settled item count or its idempotent confirmation result.
      final invalid = row['invalid'] == 1 ||
          (!completed && question?.practiceFingerprint != fingerprint);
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
          view: invalid || completed
              ? null
              : PracticeQuestionViewAdapter.fromPersisted(question!),
          modality:
              AnswerAttemptModality.fromDbValue(row['modality'] as String),
          payload: row['payload'] as String?,
          invalid: invalid,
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
          header['filter_type'] != caller.filterType) {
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
        if (payload != null) {
          decodeBatchPracticePayload(item.modality, payload, view: item.view);
        }
        final updated = await _updateItem(txn, item.id, {
          'payload': payload,
          'answered_at': payload == null
              ? 0
              : DateTime.now().millisecondsSinceEpoch ~/ 1000
        });
        if (updated != 1) throw _conflict;
        return {};
      }, afterAdvance: (current) => _savedDraft(current, itemId, payload));

  // The source views and any sibling invalidations were read in the same
  // transaction. Editing changes only the target payload and session revision
  // in the projection returned to the caller.
  BatchPracticeSession _savedDraft(
          BatchPracticeSession current, String itemId, String? payload) =>
      BatchPracticeSession(
          id: current.id,
          bank: current.bank,
          filterType: current.filterType,
          revision: current.revision + 1,
          phase: current.phase,
          currentIndex: current.currentIndex,
          strategy: current.strategy,
          manualRating: current.manualRating,
          items: List.unmodifiable([
            for (final item in current.items)
              if (item.id != itemId)
                item
              else
                BatchPracticeItem(
                    id: item.id,
                    questionId: item.questionId,
                    fingerprint: item.fingerprint,
                    view: item.view,
                    modality: item.modality,
                    payload: payload,
                    invalid: item.invalid,
                    original: item.original,
                    feedback: item.feedback,
                    finalCorrect: item.finalCorrect,
                    manualGrade: item.manualGrade,
                    aiState: item.aiState,
                    ticket: item.ticket)
          ]));

  @override
  Future<BatchPracticeSession> move(BatchPracticeSession session, int index) =>
      _change(
          session, {BatchPracticePhase.answering, BatchPracticePhase.review},
          (txn, current) async {
        RangeError.checkValidIndex(index, current.items);
        return {'current_index': index};
      });

  @override
  Future<BatchPracticeSession> configure(BatchPracticeSession session,
          PracticeStrategy strategy, bool manualRating) =>
      _change(
          session,
          {BatchPracticePhase.answering},
          (txn, current) async => {
                'strategy': strategy.name,
                'manual_rating': manualRating ? 1 : 0
              });

  @override
  Future<BatchPracticeSession> freeze(BatchPracticeSession session) =>
      _change(session, {BatchPracticePhase.answering}, (txn, current) async {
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
        return {'phase': BatchPracticePhase.review.name};
      });

  int? _correctness(PracticeVerdict verdict) => switch (verdict) {
        PracticeVerdict.correct => 1,
        PracticeVerdict.incorrect => 0,
        _ => null
      };

  @override
  Future<BatchPracticeSession> decide(
          BatchPracticeSession session, String itemId, bool correct,
          {int? manualGrade}) =>
      _change(session, {BatchPracticePhase.review}, (txn, current) async {
        final item = _item(current, itemId);
        if (item.invalid) return null;
        if (item.payload == null) throw _conflict;
        if (manualGrade != null &&
            (!current.manualRating || manualGrade < 1 || manualGrade > 4)) {
          throw ArgumentError.value(manualGrade, 'manualGrade');
        }
        final cancelsRequest = item.aiState == BatchAiState.pending ||
            item.aiState == BatchAiState.sending;
        await _updateItem(txn, item.id, {
          'final_correct': correct ? 1 : 0,
          if (manualGrade != null) 'manual_grade': manualGrade,
          if (cancelsRequest) 'ai_state': BatchAiState.none.name,
          'ticket': null
        });
        return {};
      });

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
              sessionKind: AnswerAttemptSessionKind.normal,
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
        return {'phase': BatchPracticePhase.completed.name};
      }, replayCompleted: true);
}
