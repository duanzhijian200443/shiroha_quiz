import 'dart:math' as math;

/// Scheduling function shared by legacy grading and confirmed practice answers.
Map<String, dynamic> calculatePracticeReviewState(
    Map<String, dynamic> currentState, int grade, int nowUnix) {
  double d = (currentState['difficulty'] as num?)?.toDouble() ?? 5.0;
  double s = (currentState['stability'] as num?)?.toDouble() ?? 0.0;
  int reps = (currentState['reps'] as int?) ?? 0;
  int lapses = (currentState['lapses'] as int?) ?? 0;
  int lastReview = (currentState['last_review_time'] as int?) ?? 0;

  final int actualElapsed =
      lastReview == 0 ? 0 : (nowUnix - lastReview) ~/ 86400;

  // 1. 难度 D 的动态演进 (界于 1.0 - 10.0)
  double dNew = d - (grade - 3) * 0.8;
  dNew = math.max(1.0, math.min(10.0, dNew));

  if (grade == 1) {
    lapses++;
  }

  // 2. 稳定性 S 的计算
  double sNew;
  if (reps == 0) {
    sNew = grade == 1 ? 1.0 : (grade == 2 ? 2.0 : (grade == 3 ? 3.0 : 5.0));
  } else {
    if (grade == 1) {
      sNew = math.max(1.0, s * math.exp(-0.3 * dNew));
    } else {
      double gradeMultiplier = grade == 2 ? 0.8 : (grade == 3 ? 1.0 : 1.3);
      double factor = math.exp(0.1 * (10 - dNew)) * gradeMultiplier;
      double timeRatio = s == 0 ? 1.0 : math.min(actualElapsed / s, 2.0);
      sNew = s * (1 + (factor - 1) * timeRatio);
    }
  }

  // 3. 计算下一次复习时间戳 (Unix 秒)
  int nextIntervalDays = (sNew * 1.5).round();
  if (grade == 1) nextIntervalDays = 0;
  int nextReviewTime = nowUnix + (nextIntervalDays * 86400);

  return {
    'state': grade == 1 ? 1 : 2,
    'difficulty': dNew,
    'stability': sNew,
    'last_review_time': nowUnix,
    'next_review_time': nextReviewTime,
    'reps': reps + 1,
    'lapses': lapses,
    'last_lapse_time': grade == 1 ? nowUnix : currentState['last_lapse_time'],
  };
}
