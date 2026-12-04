import 'package:flutter_test/flutter_test.dart';
import 'package:shiroha_quiz/application/capabilities/capability.dart';
import 'package:shiroha_quiz/application/external/external_authorization.dart';
import 'package:shiroha_quiz/application/external/external_read_context.dart';
import 'package:shiroha_quiz/application/practice/immediate_practice.dart';
import 'package:shiroha_quiz/data/models/persisted_question.dart';
import 'package:shiroha_quiz/data/repositories/exact_question_materializer.dart';
import 'package:shiroha_quiz/data/repositories/external_study_read_repository.dart';
import 'package:shiroha_quiz/data/repositories/external_target_read_repository.dart';
import 'package:shiroha_quiz/data/repositories/practice_confirmation_repository.dart';
import 'package:shiroha_quiz/data/repositories/review_repository.dart';
import 'package:shiroha_quiz/domain/attempt/answer_attempt.dart';

import '../study_query/study_query_test_support.dart'
    show insertLegacyQuestion, insertReviewState;
import 'external_question_read_test_support.dart';

void main() {
  initializeGeneratedTests();

  test('immediate confirmation and replay agree with scoped study counts',
      () async {
    final h = QuestionReadHarness();
    h.s.clock.current = DateTime.now().toUtc();
    await h.open();
    addTearDown(h.close);
    final helper = h.s.h.helper;
    final db = h.s.h.db;
    final revision =
        (await h.s.management.read(h.s.profile)).profile.grantRevision;
    await h.s.management.replaceGrant(
        h.s.profile,
        revision,
        h.s.policy(
            permissions: [CapabilityPermission.read],
            scopes: [h.s.bank],
            categories: [ExternalContentCategory.studyStatistics]));
    final read = ExternalReadContextService(
        admission: h.s.service.runtimeAdmission,
        studyTimeZone: 'UTC',
        targets: SqliteExternalTargetReadRepository(databaseHelper: helper),
        study: SqliteExternalStudyReadRepository(databaseHelper: helper));
    addTearDown(() async {
      read.close();
      await read.whenIdle;
    });
    const id = 'p1-study-question';
    const bank = 'bank';
    await insertLegacyQuestion(db,
        id: id, bankName: bank, createdAt: 100, type: 3, options: '[]');
    await insertReviewState(db, questionId: id);
    final question =
        (await materializeExactQuestions(db, [id], maxIds: 1)).single;
    final practice = ImmediatePracticeCommand(
        PracticeConfirmationRepository(helper.database));
    final reviews = ReviewRepository(databaseHelper: helper);
    int nowSeconds() => DateTime.now().millisecondsSinceEpoch ~/ 1000;

    PendingPracticeAnswer draft(String presentationId, int revision,
            {PracticeVerdict original = PracticeVerdict.none, bool? correct}) =>
        PendingPracticeAnswer(
            id: presentationId,
            revision: revision,
            bank: bank,
            filterType: 3,
            questionId: id,
            fingerprint: question.practiceFingerprint,
            modality: AnswerAttemptModality.text,
            payload: AnswerAttemptPayload.text(text: 'Synthetic response'),
            strategy: PracticeStrategy.smart,
            revealed: original != PracticeVerdict.none,
            original: original,
            finalCorrect: correct,
            feedback: '',
            answeredAt: nowSeconds());

    Future<void> checkCounts(int settled, int wrong,
        {required bool pending}) async {
      expect(await db.query('practice_pending'), hasLength(pending ? 1 : 0));
      for (final table in [
        'answer_attempts',
        'review_logs',
        'practice_confirmations'
      ]) {
        expect(await db.query(table), hasLength(settled), reason: table);
      }
      expect((await db.query('review_states')).single['reps'], settled);
      final instant = h.s.clock.current;
      final local = await reviews.getStudyOverviewCounts(
          bankName: bank,
          nowUnixSeconds: instant.millisecondsSinceEpoch ~/ 1000,
          todayStartUnixSeconds:
              DateTime.utc(instant.year, instant.month, instant.day)
                      .millisecondsSinceEpoch ~/
                  1000,
          todayEndUnixSeconds:
              DateTime.utc(instant.year, instant.month, instant.day + 1)
                      .millisecondsSinceEpoch ~/
                  1000);
      final ctx = await read.openStudyContext(session: h.s.session);
      final external =
          (await read.studyOverview(session: h.s.session, context: ctx))
              .toJson();
      expect(local.questionCount, 1);
      expect(local.todayPracticeCount, settled == 0 ? 0 : 1);
      expect(local.wrongQuestionCount, wrong);
      expect(external, {
        'questionCount': local.questionCount,
        'masteredCount': local.masteredCount,
        'dueCount': local.dueCount,
        'todayPracticeCount': local.todayPracticeCount,
        'wrongQuestionCount': local.wrongQuestionCount,
      });
    }

    Future<void> confirm(PendingPracticeAnswer answer, int grade) async {
      final before = nowSeconds();
      expect(
          await practice.confirm(answer), (grade: grade, newlySettled: true));
      final after = nowSeconds();
      final log =
          (await db.query('review_logs', where: 'id=?', whereArgs: [answer.id]))
              .single;
      final seconds = log['review_time'] as int;
      expect(seconds, inInclusiveRange(before, after));
      expect(log['grade'], grade);
      // Both overviews observe the UTC day of this real settlement even if a
      // later assertion runs across midnight.
      h.s.clock.current =
          DateTime.fromMillisecondsSinceEpoch(seconds * 1000, isUtc: true);
    }

    await checkCounts(0, 0, pending: false);
    const firstId = 'first';
    await practice.save(draft(firstId, 1));
    await checkCounts(0, 0, pending: true);
    await practice.save(
        draft(firstId, 2, original: PracticeVerdict.incorrect, correct: false));
    await checkCounts(0, 0, pending: true);
    final corrected =
        draft(firstId, 3, original: PracticeVerdict.incorrect, correct: true);
    await practice.save(corrected);
    await checkCounts(0, 0, pending: true);
    await confirm(corrected, 3);
    await checkCounts(1, 0, pending: false);
    expect((await db.query('practice_confirmations')).single['original'],
        'incorrect');
    expect((await db.query('answer_attempts')).single['correctness'], 1);

    final state = (await db.query('review_states')).single;
    expect(await practice.confirm(corrected), (grade: 3, newlySettled: false));
    expect((await db.query('review_states')).single, state);
    await checkCounts(1, 0, pending: false);

    final missed =
        draft('second', 1, original: PracticeVerdict.incorrect, correct: false);
    await practice.save(missed);
    await confirm(missed, 1);
    await checkCounts(2, 1, pending: false);
    final recovered =
        draft('third', 1, original: PracticeVerdict.correct, correct: true);
    await practice.save(recovered);
    await confirm(recovered, 3);
    await checkCounts(3, 1, pending: false);
    final attempts = await db.query('answer_attempts',
        columns: ['attempt_id', 'correctness'], orderBy: 'attempt_id');
    expect(attempts, [
      {'attempt_id': firstId, 'correctness': 1},
      {'attempt_id': 'second', 'correctness': 0},
      {'attempt_id': 'third', 'correctness': 1}
    ]);
  });
}
