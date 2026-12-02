import '../../domain/attempt/answer_attempt.dart';
import '../backup/backup_restore_gate.dart';
import 'practice_origin.dart';

enum PracticeStrategy { smart, mixed, self }

enum PracticeVerdict { none, correct, incorrect, partial, failed }

typedef PracticePreferences = ({PracticeStrategy strategy, bool manualRating});
typedef GlobalPracticePreferences = ({
  PracticeMode mode,
  PracticeStrategy strategy,
  bool manualRating,
});
typedef PracticeJudgement = ({PracticeVerdict verdict, String feedback});

/// The mutable part of one saved question presentation. A null payload is
/// possible after clearing an input. Only a revealed, judged answer can settle.
final class PendingPracticeAnswer {
  const PendingPracticeAnswer(
      {required this.id,
      required this.bank,
      required this.filterType,
      required this.questionId,
      required this.fingerprint,
      required this.revision,
      required this.modality,
      required this.payload,
      required this.strategy,
      required this.revealed,
      required this.original,
      required this.feedback,
      required this.finalCorrect,
      required this.answeredAt,
      this.durationMs});
  PendingPracticeAnswer atRevision(int value) => PendingPracticeAnswer(
      id: id,
      bank: bank,
      filterType: filterType,
      questionId: questionId,
      fingerprint: fingerprint,
      revision: value,
      modality: modality,
      payload: payload,
      strategy: strategy,
      revealed: revealed,
      original: original,
      feedback: feedback,
      finalCorrect: finalCorrect,
      answeredAt: answeredAt,
      durationMs: durationMs);

  final String id, bank, questionId, fingerprint, feedback;
  final int filterType, revision, answeredAt;
  final int? durationMs;
  final AnswerAttemptModality modality;
  final String? payload;
  final PracticeStrategy strategy;
  final bool revealed;
  final PracticeVerdict original;
  final bool? finalCorrect;
}

abstract interface class PracticeConfirmationStore {
  Future<PracticePreferences> preferences();
  Future<void> setPreferences(PracticePreferences value);
  Future<PendingPracticeAnswer?> pending(String bank, int filterType);
  Future<void> save(PendingPracticeAnswer answer);
  Future<void> discard(String id, int revision);
  Future<void> replaceDraftWithPhoto(AnswerAttempt photo, int revision);
  Future<bool> settle(String id, int revision, int grade, bool correct);
}

abstract interface class GlobalPracticeSettingsStore {
  Future<GlobalPracticePreferences> globalPreferences();
  Future<void> setGlobalPreferences(GlobalPracticePreferences value);
}

final class ImmediatePracticeCommand {
  const ImmediatePracticeCommand(this._store);
  final PracticeConfirmationStore _store;

  Future<GlobalPracticePreferences> globalPreferences() async {
    final store = _store;
    if (store is GlobalPracticeSettingsStore) {
      return (store as GlobalPracticeSettingsStore).globalPreferences();
    }
    final prefs = await store.preferences();
    return (
      mode: PracticeMode.immediate,
      strategy: prefs.strategy,
      manualRating: prefs.manualRating
    );
  }

  Future<void> setGlobalPreferences(GlobalPracticePreferences value) =>
      BackupRestoreMutationGate.instance.runMutation(() =>
          (_store as GlobalPracticeSettingsStore).setGlobalPreferences(value));
  Future<PracticePreferences> preferences() => _store.preferences();
  Future<void> setPreferences(PracticePreferences value) =>
      BackupRestoreMutationGate.instance
          .runMutation(() => _store.setPreferences(value));
  Future<PendingPracticeAnswer?> pending(String bank, int? filterType) =>
      _store.pending(bank, filterType ?? -1);
  Future<void> save(PendingPracticeAnswer answer) {
    if (answer.payload != null) {
      AnswerAttemptPayload.validateForModality(
          answer.modality, answer.payload!);
    }
    return BackupRestoreMutationGate.instance
        .runMutation(() => _store.save(answer));
  }

  Future<void> discard(String id, int revision) =>
      BackupRestoreMutationGate.instance
          .runMutation(() => _store.discard(id, revision));

  Future<void> replaceDraftWithPhoto(AnswerAttempt photo, int revision) {
    if (photo.modality != AnswerAttemptModality.image ||
        photo.sessionKind != AnswerAttemptSessionKind.normal) {
      throw StateError('需要当前练习的图片作答');
    }
    AnswerAttemptPayload.validateForModality(
        photo.modality, photo.answerPayloadJson);
    return BackupRestoreMutationGate.instance
        .runMutation(() => _store.replaceDraftWithPhoto(photo, revision));
  }

  Future<({int grade, bool newlySettled})> confirm(PendingPracticeAnswer answer,
      {int? manualGrade}) async {
    final correct = answer.finalCorrect;
    if (!answer.revealed || correct == null || answer.payload == null) {
      throw StateError('请先完成作答和判定');
    }
    final grade = manualGrade ?? (correct ? 3 : 1);
    if (grade < 1 || grade > 4) throw RangeError.range(grade, 1, 4);
    final newlySettled = await BackupRestoreMutationGate.instance.runMutation(
        () => _store.settle(answer.id, answer.revision, grade, correct));
    return (grade: grade, newlySettled: newlySettled);
  }
}

/// Compares only an explicit unambiguous key. Unavailable keys require a
/// human decision. The selection contains typed IDs or legacy labels.
PracticeVerdict judgePracticeChoice(
    Set<String> selected, Set<String> expected) {
  if (selected.isEmpty || expected.isEmpty) return PracticeVerdict.none;
  return selected.length == expected.length && selected.containsAll(expected)
      ? PracticeVerdict.correct
      : PracticeVerdict.incorrect;
}

PracticeVerdict judgePracticeFill(String answer, String? standard) {
  if (answer.trim().isEmpty || standard == null || standard.trim().isEmpty) {
    return PracticeVerdict.none;
  }
  return answer.trim() == standard.trim()
      ? PracticeVerdict.correct
      : PracticeVerdict.incorrect;
}
