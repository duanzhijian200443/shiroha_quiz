import 'dart:convert';

class AnswerBlockMatcher {
  const AnswerBlockMatcher();

  static final RegExp _answerStart = RegExp(
    r'^(参考答案|答案与解析|答案及解析|答案|解析)[\s:：]*$',
    multiLine: true,
  );

  static final RegExp _numberPrefix = RegExp(
    r'^\s*(?:第\s*)?(?<number>\d{1,3})(?!\d)\s*'
    r'(?:(?<marker>题|[、:：.．])(?<spacing>\s*))?'
    r'(?:(?<label>正确答案|答案)\s*)?[:：]?\s*',
  );

  static final RegExp _choiceAnswer = RegExp(
    r'^([A-DＡ-Ｄ]{1,4}|[√×]|对|错|正确|错误)(?=[\s，,。．.;；]|$)',
  );

  // A compact choice may end at punctuation regardless of the wording of its note.
  static final RegExp _compactChoiceTail = RegExp(
    r'^\s*(?:$|[，,。;；]|[.．](?![0-9０-９])|[\p{L}]+\s*[:：]|解析|分析|详解|因为|所以|本题|考查)',
    unicode: true,
  );
  static final RegExp _noteContent = RegExp(r'[^\s，,。．.;；]');
  static final RegExp _inlineExplanation = RegExp(
    r'\s+(?:解析|分析|详解)\s*[:：]',
  );
  static final RegExp _explanationLine = RegExp(
    r'^\s*(?:解析|分析|详解)\s*(?:[:：]|$)',
  );
  static final RegExp _numericLiteral =
      RegExp(r'^[0-9０-９]+(?:[.．][0-9０-９]+)?$');
  static final RegExp _startsWithDigit = RegExp(r'^[0-9０-９]');
  static final RegExp _equality = RegExp(r'[=＝]');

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

    // A standalone 解析 may head a legacy answer key, or introduce notes
    // inside an explicit answer key. Keep the latter with its parent section.
    final candidates = [
      ...matches.reversed.where((m) => m[1] != '解析'),
      ...matches.reversed.where((m) => m[1] == '解析'),
    ];
    for (final match in candidates) {
      final answerTextCandidate = rawText.substring(match.start);
      final questionTextCandidate = rawText.substring(0, match.start).trim();

      final choiceAnswers = <int, String>{};
      final subjectiveAnswers = <int, String>{};
      var inExplanation = false;
      for (final line in LineSplitter.split(answerTextCandidate).skip(1)) {
        if (_explanationLine.hasMatch(line)) {
          // With no preceding item, this standalone heading owns its own key.
          if (_answerStart.hasMatch(line) &&
              choiceAnswers.isEmpty &&
              subjectiveAnswers.isEmpty) {
            break;
          }
          inExplanation = true;
          continue;
        }
        final prefix = _numberPrefix.firstMatch(line);
        if (prefix == null) continue;
        final number = int.parse(prefix.namedGroup('number')!);
        final hasNumberMarker = prefix.namedGroup('marker') != null ||
            prefix.namedGroup('label') != null;
        final value = line.substring(prefix.end).trim();
        final choice = _choiceAnswer.firstMatch(value);
        if (choice != null &&
            (hasNumberMarker ||
                _compactChoiceTail.hasMatch(value.substring(choice.end)))) {
          choiceAnswers[number] = choice.group(1)!;
          inExplanation = _noteContent.hasMatch(value.substring(choice.end));
          continue;
        }
        if (!hasNumberMarker) continue;
        final note = _inlineExplanation.firstMatch(value);
        final answer = value.substring(0, note?.start).trim();
        if (_isSafeSubjectiveAnswer(answer) &&
            _startsSubjectiveItem(prefix, answer,
                inExplanation: inExplanation, hasNote: note != null)) {
          subjectiveAnswers[number] = answer;
          inExplanation = note != null;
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

  bool _startsSubjectiveItem(RegExpMatch prefix, String answer,
      {required bool inExplanation, required bool hasNote}) {
    if (prefix.namedGroup('label') != null) return true;
    final marker = prefix.namedGroup('marker');
    if ((marker == '.' || marker == '．') &&
        prefix.namedGroup('spacing') == '' &&
        _startsWithDigit.hasMatch(answer)) {
      // In a derivation, a single decimal such as 2.5 has no item boundary.
      // In 2.2.5 the first dot separates the number from a whole decimal answer.
      return _numericLiteral.hasMatch(answer) &&
          (!inExplanation || hasNote || answer.contains(RegExp(r'[.．]')));
    }
    if (inExplanation && !hasNote && (marker == ':' || marker == '：')) {
      // A bare ratio equation continues the preceding note. Ordinary numeric
      // keys such as 2:3 and explicitly labelled equations remain valid.
      if (_equality.hasMatch(answer) &&
          (_startsWithDigit.hasMatch(answer) ||
              answer.contains(RegExp(r'[:：]')))) {
        return false;
      }
    }
    return true;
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
