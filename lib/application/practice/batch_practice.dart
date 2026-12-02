import 'dart:convert';

import '../../domain/attempt/answer_attempt.dart';
import '../backup/backup_restore_gate.dart';
import 'batch_practice_judgement.dart';
import 'immediate_practice.dart';
import 'practice_question_view.dart';

typedef BatchPracticeCandidate = ({
  String storageId,
  String practiceFingerprint
});

enum BatchPracticePhase { answering, review, completed }

typedef BatchPracticeSummary = ({
  String id,
  int filterType,
  BatchPracticePhase phase,
  int total,
  int answered,
  int invalid,
  int pending,
});

enum BatchPracticeOutcome { correct, incorrect, unanswered, invalid }

enum BatchRecapSourceIssue { modified, deleted, unreadable }

typedef BatchPracticeRecap = ({
  BatchPracticeSession session,
  PracticeQuestionContent? source,
  BatchRecapSourceIssue? sourceIssue,
});

enum BatchAiState { none, pending, sending, failed, done }

final class BatchPracticeEmpty implements Exception {
  const BatchPracticeEmpty();
}

final class BatchPracticeConflict extends StateError {
  BatchPracticeConflict() : super('集中练习已变化，请重新打开');
}

final class BatchPracticeItem {
  const BatchPracticeItem({
    required this.id,
    required this.questionId,
    required this.fingerprint,
    required this.view,
    required this.modality,
    required this.payload,
    required this.invalid,
    required this.original,
    required this.feedback,
    required this.finalCorrect,
    required this.manualGrade,
    required this.aiState,
    this.ticket,
  });
  final String id, questionId, fingerprint;
  final PracticeQuestionContent? view;
  final AnswerAttemptModality modality;
  final String? payload;
  final bool invalid;
  final PracticeVerdict original;
  final String feedback;
  final bool? finalCorrect;
  final int? manualGrade;
  final BatchAiState aiState;
  final String? ticket;

  BatchPracticeInput? get _aiInput {
    final content = view;
    if (invalid ||
        content == null ||
        !content.canJudgeShortAnswerAsText ||
        modality != AnswerAttemptModality.text ||
        payload == null) {
      return null;
    }
    return (
      itemId: id,
      question: content.stemText,
      standardAnswer: content.answerText,
      answer: jsonDecode(payload!)['text'] as String
    );
  }

  bool get exceedsAiBudget {
    final input = _aiInput;
    return input != null && !fitsPracticeItemBudget(input);
  }

  bool get pendingAi =>
      !invalid &&
      finalCorrect == null &&
      aiState == BatchAiState.pending &&
      !exceedsAiBudget;

  bool get retryableAi =>
      !invalid &&
      finalCorrect == null &&
      (aiState == BatchAiState.failed || aiState == BatchAiState.sending) &&
      !exceedsAiBudget;
}

final class BatchPracticeSession {
  const BatchPracticeSession(
      {required this.id,
      required this.bank,
      required this.filterType,
      required this.revision,
      required this.phase,
      required this.currentIndex,
      required this.strategy,
      required this.manualRating,
      required this.items});
  final String id, bank;
  final int filterType, revision, currentIndex;
  final BatchPracticePhase phase;
  final PracticeStrategy strategy;
  final bool manualRating;
  final List<BatchPracticeItem> items;
  BatchPracticeOutcome settledOutcome(BatchPracticeItem item) {
    if (phase != BatchPracticePhase.completed) {
      throw StateError('本轮尚未结算');
    }
    if (item.invalid) return BatchPracticeOutcome.invalid;
    if (item.payload == null) return BatchPracticeOutcome.unanswered;
    return item.finalCorrect!
        ? BatchPracticeOutcome.correct
        : BatchPracticeOutcome.incorrect;
  }

  bool needsReview(BatchPracticeItem item) =>
      !item.invalid &&
      item.payload != null &&
      (item.finalCorrect == null || (manualRating && item.manualGrade == null));

  bool requiresBudgetSelfReview(BatchPracticeItem item) =>
      strategy == PracticeStrategy.smart &&
      item.finalCorrect == null &&
      item.original != PracticeVerdict.partial &&
      item.exceedsAiBudget;

  int get firstUnfinishedReview => items.indexWhere(needsReview);

  bool get readyToConfirm =>
      phase == BatchPracticePhase.review && firstUnfinishedReview < 0;
}

abstract interface class BatchPracticeStore {
  Future<List<BatchPracticeSummary>> listUnfinished(String bank);
  Future<BatchPracticeSession?> load(String bank, int filter,
      {String? unfinishedId});
  Future<BatchPracticeRecap?> readRecap(String sessionId, {int? position});
  Future<BatchPracticeSession> start(String bank, int filter,
      List<BatchPracticeCandidate> questions, PracticePreferences preferences,
      {String? replacing});
  Future<BatchPracticeSession> edit(
      BatchPracticeSession session, String itemId, String? payload);
  Future<BatchPracticeSession> move(BatchPracticeSession session, int index);
  Future<BatchPracticeSession> configure(BatchPracticeSession session,
      PracticeStrategy strategy, bool manualRating);
  Future<BatchPracticeSession> freeze(BatchPracticeSession session);
  Future<BatchPracticeSession> decide(
      BatchPracticeSession session, String itemId, bool correct,
      {int? manualGrade});
  Future<BatchPracticeSession> claim(
      BatchPracticeSession session, List<String> itemIds, String ticket,
      {required bool retry});
  Future<BatchPracticeSession> finish(
      String sessionId, String ticket, Map<String, PracticeJudgement> results);
  Future<BatchPracticeSession> confirm(BatchPracticeSession session);
}

/// Opens or resumes one fixed list for a bank and filter. Network requests run
/// outside DB transactions; each response belongs to a durable claim.
class BatchPracticeCommand {
  const BatchPracticeCommand(
      {required BatchPracticeStore store,
      required this.selectQuestions,
      required this.ticketFactory,
      required this.preferences,
      required this.judgeBatch})
      : _store = store;
  final BatchPracticeStore _store;
  final String Function() ticketFactory;
  final Future<List<BatchPracticeCandidate>> Function(String bank, int? filter)
      selectQuestions;
  final Future<PracticePreferences> Function() preferences;
  final Future<Map<String, PracticeJudgement>> Function(
      List<BatchPracticeInput>) judgeBatch;

  Future<T> _mutate<T>(Future<T> Function() body) =>
      BackupRestoreMutationGate.instance.runMutation(body);

  Future<BatchPracticeSession> open(String bank, int? filter) =>
      _mutate(() async {
        final saved = await _store.load(bank, filter ?? -1);
        if (saved != null) return saved;
        return _start(bank, filter);
      });

  Future<List<BatchPracticeSummary>> listUnfinished(String bank) =>
      _store.listUnfinished(bank);

  /// Opening the chosen round can reconcile source invalidations. It cannot
  /// select questions, start a round or read a replacement at the same filter.
  Future<BatchPracticeSession?> resumeUnfinished(
          String bank, int? filter, String id) =>
      _mutate(() => _store.load(bank, filter ?? -1, unfinishedId: id));

  /// Reads only a completed round with this identity. A missing round stays missing.
  Future<BatchPracticeRecap?> readRecap(String sessionId, {int? position}) =>
      _store.readRecap(sessionId, position: position);

  /// Reconcile an existing screen without starting a round after a purge.
  Future<BatchPracticeSession?> loadExisting(BatchPracticeSession session) =>
      _mutate(() => _store.load(session.bank, session.filterType));

  Future<BatchPracticeSession> restart(BatchPracticeSession session) =>
      _mutate(() {
        if (session.phase != BatchPracticePhase.completed) {
          throw StateError('请先确认本次练习');
        }
        return _start(
            session.bank, session.filterType == -1 ? null : session.filterType,
            replacing: session.id);
      });

  Future<BatchPracticeSession> _start(String bank, int? filter,
      {String? replacing}) async {
    final questions = await selectQuestions(bank, filter);
    if (questions.isEmpty) throw const BatchPracticeEmpty();
    return _store.start(bank, filter ?? -1, questions, await preferences(),
        replacing: replacing);
  }

  Future<BatchPracticeSession> edit(
          BatchPracticeSession session, String itemId, String? payload) =>
      _mutate(() => _store.edit(session, itemId, payload));
  Future<BatchPracticeSession> move(BatchPracticeSession session, int index) =>
      _mutate(() => _store.move(session, index));
  Future<BatchPracticeSession> configure(BatchPracticeSession session,
          PracticeStrategy strategy, bool manualRating) =>
      _mutate(() => _store.configure(session, strategy, manualRating));
  Future<BatchPracticeSession> freeze(BatchPracticeSession session) =>
      _mutate(() => _store.freeze(session));
  Future<BatchPracticeSession> decide(
          BatchPracticeSession session, String itemId, bool correct,
          {int? manualGrade}) =>
      _mutate(() =>
          _store.decide(session, itemId, correct, manualGrade: manualGrade));
  Future<BatchPracticeSession> confirm(BatchPracticeSession session) =>
      _mutate(() => _store.confirm(session));

  Future<BatchPracticeSession> judgeAi(BatchPracticeSession session,
      {required bool retry,
      bool Function()? canContinue,
      void Function(BatchPracticeSession)? onProgress}) async {
    final saved =
        await _mutate(() => _store.load(session.bank, session.filterType));
    if (saved == null ||
        saved.id != session.id ||
        saved.revision != session.revision ||
        saved.phase != BatchPracticePhase.review ||
        saved.strategy != PracticeStrategy.smart) {
      throw StateError('练习已变更，请重新读取');
    }
    var current = saved;
    final candidates = {
      for (final item in current.items)
        if (!item.invalid &&
            item.finalCorrect == null &&
            (item.aiState == BatchAiState.pending ||
                (retry &&
                    (item.aiState == BatchAiState.failed ||
                        item.aiState == BatchAiState.sending))))
          item.id: item
    };
    final plan = planPracticeBatches([
      for (final item in candidates.values)
        if (item._aiInput case final value?) value
    ]);
    final groups = [
      for (final batch in plan.batches)
        [for (final value in batch) value.itemId],
    ];
    for (final group in groups) {
      if (canContinue?.call() == false) break;
      final ids = [
        for (final item in current.items)
          if (group.contains(item.id) &&
              !item.invalid &&
              item.finalCorrect == null &&
              item.aiState == candidates[item.id]!.aiState &&
              item.ticket == candidates[item.id]!.ticket)
            item.id
      ];
      if (ids.isEmpty) continue;
      final ticket = ticketFactory();
      current =
          await _mutate(() => _store.claim(current, ids, ticket, retry: retry));
      onProgress?.call(current);
      final inputs = [
        for (final item in current.items)
          if (ids.contains(item.id) &&
              item.ticket == ticket &&
              item.aiState == BatchAiState.sending)
            if (item._aiInput case final value?) value
      ];
      var results = <String, PracticeJudgement>{};
      if (inputs.isNotEmpty && canContinue?.call() != false) {
        try {
          results = await judgeBatch(inputs);
        } catch (_) {
          // Uncertain delivery remains explicitly retryable. No automatic replay.
        }
      }
      current = await _mutate(() => _store.finish(current.id, ticket, results));
      onProgress?.call(current);
    }
    return current;
  }
}
