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
  static final RegExp _sourceNumber = RegExp(
    r'^\s*(?:第\s*|[（(]\s*)?(\d{1,3})(?:\s*(?:(?:小\s*)?题|[)）.．、])\s*|\s+)',
  );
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

    _AnswerKey? lastValid;
    final earlierAnswers = <int, String>{};
    final precedingNumbers = _sourceNumbers(
        LineSplitter.split(rawText.substring(0, matches.first.start)));
    final lastAnswerSection = <int, int>{};
    final sections = <List<String>>[];
    for (var i = 0; i < matches.length; i++) {
      final end =
          i + 1 < matches.length ? matches[i + 1].start : rawText.length;
      final lines = LineSplitter.split(rawText.substring(matches[i].end, end))
          .map((line) => line.trim())
          .where((line) => line.isNotEmpty)
          .toList();
      sections.add(lines);
      if (i > 0) {
        // Read each later section as a possible independent key. Use the same
        // entry rules as the final pass, including space-separated answers.
        final candidate = _AnswerKey(matches[i].start, {});
        final protected = <int>{};
        for (final line in lines) {
          _readEntry(line, candidate, protected);
        }
        for (final number in candidate.answers.keys) {
          lastAnswerSection[number] = i;
        }
      }
    }
    for (var i = 0; i < matches.length; i++) {
      final heading = matches[i];
      final lines = sections[i];
      final nestedNote = heading[1] == '解析' && lastValid != null;
      final key = nestedNote
          ? lastValid
          : _AnswerKey(heading.start, Set.of(precedingNumbers));
      precedingNumbers.addAll(_sourceNumbers(lines));
      final parentAnswers = nestedNote ? key.protectAnswers() : <int>{};
      final optionGroups = _numberedOptionGroups(lines);
      // A numbered stem with its options is body evidence. For a number
      // already present before the cut, the same layout can explain its options.
      final newStem = nestedNote
          ? null
          : _newStemAfterInlineAnswer(lines, key, i, lastAnswerSection);
      var newQuestion = false;
      key.inExplanation = nestedNote;
      for (var j = 0; j < lines.length; j++) {
        if (j == newStem) {
          newQuestion = true;
          break;
        }
        final number = optionGroups[j];
        if (number != null) {
          if (!parentAnswers.contains(number) &&
              !key.sourceNumbers.contains(number) &&
              (key.sourceNumbers.isNotEmpty ||
                  !(key.hasAnswer(number) ||
                      (key.inExplanation && key.hasAnswers)))) {
            newQuestion = true;
            break;
          }
          // A single objective token may introduce commentary on the options.
          final prefix = _numberPrefix.firstMatch(lines[j])!;
          final value = lines[j].substring(prefix.end).trim();
          final choice = _choiceAnswer.firstMatch(value);
          if (choice != null &&
              (prefix.namedGroup('label') != null ||
                  (!key.inExplanation &&
                      !_noteContent.hasMatch(value.substring(choice.end))))) {
            _readEntry(lines[j], key, parentAnswers);
          }
          key.inExplanation = true;
          continue;
        }
        _readEntry(lines[j], key, parentAnswers);
      }
      if (newQuestion) {
        // A rejected cut keeps the new stem in the body. Keep the answers
        // already attached to source questions before that cut.
        if (lastValid != null) {
          earlierAnswers.addAll(lastValid.confirmedSourceAnswers);
        }
        earlierAnswers.addAll(key.confirmedSourceAnswers);
        lastValid = null;
        continue;
      }
      if (key.hasAnswers) lastValid = key;
    }
    if (lastValid != null) {
      return (
        questionBodyText: rawText.substring(0, lastValid.start).trim(),
        answers: {...earlierAnswers, ...lastValid.answers},
        answerBlockText: rawText.substring(lastValid.start),
      );
    }

    // Without a terminal answer block the complete body remains available.
    return (
      questionBodyText: rawText,
      answers: earlierAnswers,
      answerBlockText: ''
    );
  }

  Set<int> _sourceNumbers(Iterable<String> lines) => {
        for (final line in lines)
          if (_sourceNumber.firstMatch(line) case final match?)
            int.parse(match[1]!),
      };

  int? _newStemAfterInlineAnswer(List<String> lines, _AnswerKey key,
      int section, Map<int, int> lastAnswerSection) {
    if (lines.isEmpty || key.sourceNumbers.isEmpty) return null;
    final first = _choiceAnswer.firstMatch(lines.first);
    final standaloneChoice = first != null && first.end == lines.first.length;
    final firstNumber = _numberPrefix.firstMatch(lines.first);
    final unnumberedLead = _isSafeSubjectiveAnswer(lines.first) &&
        (firstNumber == null || firstNumber.end == lines.first.length);
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i];
      final source = _sourceNumber.firstMatch(line);
      if (source == null ||
          _numberPrefix.firstMatch(line)?.namedGroup('label') != null) {
        continue;
      }
      final number = int.parse(source[1]!);
      if (key.sourceNumbers.contains(number)) continue;
      final value = line.substring(source.end).trim();
      if (value.isEmpty || _inlineExplanation.hasMatch(value)) continue;
      final answeredLater = (lastAnswerSection[number] ?? -1) > section;
      final asksQuestion = value.endsWith('?') || value.endsWith('？');
      if (answeredLater && asksQuestion) return i;
      // An unnumbered response can belong to the preceding question. A
      // later numbered key corroborates that the new number belongs in the body.
      if (i > 0 &&
          (standaloneChoice || (unnumberedLead && answeredLater)) &&
          !_choiceAnswer.hasMatch(value)) {
        return i;
      }
    }
    return null;
  }

  Map<int, int> _numberedOptionGroups(List<String> lines) {
    final groups = <int, int>{};
    int? stemIndex;
    var number = 0;
    var sawOptionA = false;
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i];
      final prefix = _numberPrefix.firstMatch(line);
      if (prefix != null) {
        final value = line.substring(prefix.end);
        number = int.parse(prefix.namedGroup('number')!);
        stemIndex = _inlineExplanation.hasMatch(value) ? null : i;
        sawOptionA = false;
      } else if (_explanationLine.hasMatch(line)) {
        stemIndex = null;
      } else if (stemIndex != null) {
        final option = _optionLine.firstMatch(line)?[1];
        if (option == 'A' || option == 'Ａ') sawOptionA = true;
        if (sawOptionA && (option == 'B' || option == 'Ｂ')) {
          groups[stemIndex] = number;
        }
      }
    }
    return groups;
  }

  void _readEntry(String line, _AnswerKey key, Set<int> parentAnswers) {
    if (_explanationLine.hasMatch(line)) {
      parentAnswers.addAll(key.protectAnswers());
      key.inExplanation = true;
      return;
    }
    final prefix = _numberPrefix.firstMatch(line);
    if (prefix == null) return;
    final number = int.parse(prefix.namedGroup('number')!);
    final labelled = prefix.namedGroup('label') != null;
    final hasMarker = prefix.namedGroup('marker') != null || labelled;
    final value = line.substring(prefix.end).trim();
    final choice = _choiceAnswer.firstMatch(value);
    // A labelled choice can resolve a parent's text answer. Other commentary
    // cannot replace it, and an established objective answer stays protected.
    if (parentAnswers.contains(number) &&
        (!labelled || choice == null || key.choices.containsKey(number))) {
      key.inExplanation = true;
      return;
    }
    if (choice != null) {
      final tail = value.substring(choice.end);
      if (hasMarker ||
          (_compactChoiceTail.hasMatch(tail) &&
              !(key.inExplanation && _variableRelation.hasMatch(tail)))) {
        key.choices[number] = choice[1]!;
        key.inExplanation = _noteContent.hasMatch(tail);
        key.lastSpaceNumber = null;
        return;
      }
    }
    final note = _inlineExplanation.firstMatch(value);
    final answer = value.substring(0, note?.start).trim();
    if (!_isSafeSubjectiveAnswer(answer)) return;
    if (!hasMarker) {
      if (prefix.namedGroup('gap') == '') return;
      // Only an established space-separated sequence can resume after a note.
      // A derivation that happens to start with a coefficient is not a new item.
      final previous = key.lastSpaceNumber;
      if (key.inExplanation &&
          (previous == null ||
              number <= previous ||
              (key.sourceNumbers.isNotEmpty &&
                  !key.sourceNumbers.contains(number)) ||
              _isDerivation(answer))) {
        return;
      }
      key.lastSpaceNumber = number;
    } else {
      if (!_startsSubjectiveItem(prefix, answer,
          inExplanation: key.inExplanation, hasNote: note != null)) {
        return;
      }
      key.subjective[number] = answer;
      key.lastSpaceNumber = null;
    }
    key.allSubjective[number] = answer;
    key.inExplanation = note != null;
  }

  bool _isDerivation(String text) =>
      _equality.hasMatch(text) ||
      _variableRelation.hasMatch(text) ||
      RegExp(r'^[+×÷*/\\^（(]|^[\-−]\s').hasMatch(text);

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
  _AnswerKey(this.start, this.sourceNumbers);
  final int start;
  final Set<int> sourceNumbers;
  final choices = <int, String>{};
  final subjective = <int, String>{};
  final allSubjective = <int, String>{};
  bool inExplanation = false;
  int? lastSpaceNumber;

  bool get hasAnswers => choices.isNotEmpty || allSubjective.isNotEmpty;
  bool hasAnswer(int number) =>
      choices.containsKey(number) ||
      (choices.isEmpty ? allSubjective : subjective).containsKey(number);
  Map<int, String> get answers =>
      choices.isEmpty ? allSubjective : {...subjective, ...choices};
  Set<int> protectAnswers() {
    // A following note can add evidence for a missing item but cannot change
    // which answers were admitted in the completed parent section.
    if (choices.isEmpty) subjective.addAll(allSubjective);
    return answers.keys.toSet();
  }

  Map<int, String> get confirmedSourceAnswers => Map.of(answers)
    ..removeWhere((number, _) => !sourceNumbers.contains(number));
}
