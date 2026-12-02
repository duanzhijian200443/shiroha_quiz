import 'dart:convert';

class AnswerBlockMatcher {
  const AnswerBlockMatcher();

  static final RegExp _answerStart = RegExp(
    r'^(参考答案|答案与解析|答案及解析|答案|解析)[\s:：]*$',
    multiLine: true,
  );

  static final RegExp _numberPrefix = RegExp(
    r'^\s*(?:第\s*)?(\d{1,3})(?!\d)\s*(?:题|[.、．:：])?\s*'
    r'(?:正确答案|答案)?\s*[:：]?\s*',
  );

  static final RegExp _choiceAnswer = RegExp(
    r'^([A-DＡ-Ｄ]{1,4}|[√×]|对|错|正确|错误)(?=[\s，,。．.;；]|$)',
  );

  static final RegExp _subjectiveAnswer = RegExp(
    r'^(.{1,80}?)(?=\s+(?:解析|分析)[:：]|$)',
  );

  ({String questionBodyText, Map<int, String> answers, String answerBlockText})
      splitAnswerBlock(
    String rawText,
  ) {
    final matches = _answerStart.allMatches(rawText).toList();
    if (matches.isEmpty) {
      return (
        questionBodyText: rawText,
        answers: const <int, String>{},
        answerBlockText: ''
      );
    }

    // 从文末查找含有效编号答案的独立区块。
    for (final match in matches.reversed) {
      final answerTextCandidate = rawText.substring(match.start);
      final questionTextCandidate = rawText.substring(0, match.start).trim();

      final choiceAnswers = <int, String>{};
      final subjectiveAnswers = <int, String>{};
      for (final line in LineSplitter.split(answerTextCandidate)) {
        final prefix = _numberPrefix.firstMatch(line);
        if (prefix == null) continue;
        final number = int.parse(prefix.group(1)!);
        final value = line.substring(prefix.end).trim();
        final choice = _choiceAnswer.firstMatch(value);
        if (choice != null) {
          choiceAnswers[number] = choice.group(1)!;
          continue;
        }
        final answer = _subjectiveAnswer.firstMatch(value)?.group(1)?.trim();
        if (answer != null && _isSafeSubjectiveAnswer(answer)) {
          subjectiveAnswers[number] = answer;
        }
      }

      // 同号冲突时优先采用选择/判断答案；其他题号仍保留安全的短答案。
      final answers = {...subjectiveAnswers, ...choiceAnswers};
      if (answers.isNotEmpty) {
        return (
          questionBodyText: questionTextCandidate,
          answers: answers,
          answerBlockText: answerTextCandidate,
        );
      }
    }

    // 没有可用答案时保留正文。
    return (
      questionBodyText: rawText,
      answers: const <int, String>{},
      answerBlockText: ''
    );
  }

  bool _isSafeSubjectiveAnswer(String value) {
    final text = value.trim();
    if (text.isEmpty || text.length > 80) return false;
    if (RegExp(r'(本题|因为|所以|解析|分析|考查)').hasMatch(text)) {
      return false;
    }
    return true;
  }
}
