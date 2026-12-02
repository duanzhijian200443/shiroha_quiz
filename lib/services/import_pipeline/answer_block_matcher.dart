import 'dart:convert';

class AnswerBlockMatcher {
  const AnswerBlockMatcher();

  static final RegExp _answerStart = RegExp(
    r'^(参考答案|答案与解析|答案及解析|答案|解析)[\s:：]*$',
    multiLine: true,
  );

  static final RegExp _numberPrefix = RegExp(
    r'^\s*(?:第\s*)?(?<number>\d{1,3})(?!\d)(?<gap>\s*)'
    r'(?:(?<marker>题|[、:：.．])(?<spacing>\s*))?'
    r'(?:(?<label>正确答案|答案)\s*)?[:：]?\s*',
  );

  static final RegExp _choiceAnswer = RegExp(
    r'^([A-DＡ-Ｄ]{1,4}|[√×]|对|错|正确|错误)(?=[\s，,。．.;；]|$)',
  );

  // Ordinary prose, in any language, may follow a separated choice token.
  static final RegExp _compactChoiceTail = RegExp(
    r'^\s*(?:$|[，,。;；]|[.．](?![0-9０-９])|\p{L})',
    unicode: true,
  );
  static final RegExp _optionLine = RegExp(r'^[（(]?([A-BＡ-Ｂ])(?:[)）.．、])\s*\S');
  static final RegExp _noteContent = RegExp(r'[^\s，,。．.;；]');
  static final RegExp _variableRelation =
      RegExp(r'^\s*\p{L}\s*[=＝+\-−*/×÷^]', unicode: true);
  static final RegExp _inlineExplanation = RegExp(
    r'\s+(?:解析|分析|详解)\s*[:：]',
  );
  static final RegExp _explanationLine = RegExp(
    r'^\s*(?:解析|分析|详解)\s*(?:[:：]|$)',
  );
  static final RegExp _decimalAnswer = RegExp(r'^[0-9０-９]+[.．][0-9０-９]');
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

    _AnswerKey? current;
    _AnswerKey? lastValid;
    for (var i = 0; i < matches.length; i++) {
      final heading = matches[i];
      final end =
          i + 1 < matches.length ? matches[i + 1].start : rawText.length;
      final lines = LineSplitter.split(rawText.substring(heading.end, end))
          .map((line) => line.trim())
          .where((line) => line.isNotEmpty)
          .toList();
      // Evidence for a heading comes only from its own section. A later
      // question invalidates every proposed cut before it.
      final nestedNote =
          heading[1] == '解析' && current != null && current.ownsFollowingNote;
      if (_containsQuestionBody(lines, nestedNote: nestedNote)) {
        current = null;
        lastValid = null;
        continue;
      }
      final key = nestedNote ? current : _AnswerKey(heading.start);
      current = key;
      key.inExplanation = nestedNote;
      for (var j = 0; j < lines.length; j++) {
        final accepted = _readEntry(lines[j], key);
        if (j == 0 && accepted) key.ownsFollowingNote = true;
      }
      if (key.hasAnswers) lastValid = key;
    }
    if (lastValid != null) {
      return (
        questionBodyText: rawText.substring(0, lastValid.start).trim(),
        answers: lastValid.answers,
        answerBlockText: rawText.substring(lastValid.start),
      );
    }

    // 没有可用答案时保留正文。
    return (
      questionBodyText: rawText,
      answers: const <int, String>{},
      answerBlockText: ''
    );
  }

  bool _containsQuestionBody(List<String> lines, {required bool nestedNote}) {
    if (lines.isEmpty) return false;
    final firstChoice = _choiceAnswer.firstMatch(lines.first);
    if (!nestedNote &&
        firstChoice != null &&
        firstChoice.end == lines.first.length) {
      return true; // A standalone answer belongs to the preceding question.
    }
    var possibleStem = false;
    var sawOptionA = false;
    for (final line in lines) {
      final prefix = _numberPrefix.firstMatch(line);
      if (prefix != null) {
        final value = line.substring(prefix.end);
        possibleStem = !_choiceAnswer.hasMatch(value) &&
            !_inlineExplanation.hasMatch(value);
        sawOptionA = false;
      } else if (_explanationLine.hasMatch(line)) {
        possibleStem = false;
      } else if (possibleStem) {
        final option = _optionLine.firstMatch(line)?[1];
        if (option == 'A' || option == 'Ａ') sawOptionA = true;
        if (sawOptionA && (option == 'B' || option == 'Ｂ')) return true;
      }
    }
    return false;
  }

  bool _readEntry(String line, _AnswerKey key) {
    if (_explanationLine.hasMatch(line)) {
      key.inExplanation = true;
      return false;
    }
    final prefix = _numberPrefix.firstMatch(line);
    if (prefix == null) return false;
    final number = int.parse(prefix.namedGroup('number')!);
    final hasMarker = prefix.namedGroup('marker') != null ||
        prefix.namedGroup('label') != null;
    final value = line.substring(prefix.end).trim();
    final choice = _choiceAnswer.firstMatch(value);
    if (choice != null) {
      final tail = value.substring(choice.end);
      if (hasMarker ||
          (_compactChoiceTail.hasMatch(tail) &&
              !(key.inExplanation && _variableRelation.hasMatch(tail)))) {
        key.choices[number] = choice[1]!;
        key.inExplanation = _noteContent.hasMatch(tail);
        return true;
      }
    }
    final note = _inlineExplanation.firstMatch(value);
    final answer = value.substring(0, note?.start).trim();
    if (!_isSafeSubjectiveAnswer(answer)) return false;
    if (!hasMarker) {
      // The legacy all-subjective layout also used a space after the number.
      // Its weaker boundary cannot establish a mixed-key answer or end a note.
      if (prefix.namedGroup('gap') == '' || key.inExplanation) return false;
    } else {
      if (!_startsSubjectiveItem(prefix, answer,
          inExplanation: key.inExplanation, hasNote: note != null)) {
        return false;
      }
      key.subjective[number] = answer;
    }
    key.allSubjective[number] = answer;
    key.inExplanation = note != null;
    return true;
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
      return hasNote ||
          _decimalAnswer.hasMatch(answer) ||
          (!inExplanation && !_equality.hasMatch(answer));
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

class _AnswerKey {
  _AnswerKey(this.start);
  final int start;
  final choices = <int, String>{};
  final subjective = <int, String>{};
  final allSubjective = <int, String>{};
  bool inExplanation = false;
  bool ownsFollowingNote = false;

  bool get hasAnswers => choices.isNotEmpty || allSubjective.isNotEmpty;
  Map<int, String> get answers =>
      choices.isEmpty ? allSubjective : {...subjective, ...choices};
}
