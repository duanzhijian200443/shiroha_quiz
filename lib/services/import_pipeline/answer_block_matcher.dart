import 'dart:convert';

class AnswerBlockMatcher {
  const AnswerBlockMatcher();

  static final RegExp _answerStart = RegExp(
    r'^(参考答案|答案与解析|答案及解析|答案|解析)[\s:：]*$',
    multiLine: true,
  );

  static const _choiceToken = r'(?:[A-DＡ-Ｄ]{1,4}|[√×]|对|错|正确|错误)';
  static const _choiceBoundary = r'(?=[\s，,。．.;；]|$)';
  static final RegExp _compactNumericLabel = RegExp(
    r'^(?:正确答案|答案)(?=[+＋\-−－]?[.．]?[0-9０-９])',
  );
  static final RegExp _numberPrefix = RegExp(
    r'^\s*(?:第\s*)?(?<number>\d{1,3})(?!\d)(?<gap>\s*)'
    r'(?:(?<marker>题|[、:：.．])(?<spacing>\s*))?'
    r'(?:(?<label>正确答案|答案)(?=[:：\s]|$|'
    '$_choiceToken$_choiceBoundary'
    r')\s*)?[:：]?\s*',
  );

  static final RegExp _choiceAnswer =
      RegExp('^($_choiceToken)$_choiceBoundary');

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
  static final RegExp _questionForm = RegExp(r'[?？]\s*$|_{2,}');
  static final RegExp _instruction = RegExp(
    r'^(?:请|试问|试求|求|计算|证明|简述|写出|选出|选择|填写|判断|回答|比较|列举|说明)',
  );
  static final RegExp _explanatoryProse = RegExp(r'(本题|因为|所以|解析|分析|考查)');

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
    final laterKeys = <int, ({int section, String answer})>{};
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
        for (final entry in candidate.answers.entries) {
          laterKeys[entry.key] = (section: i, answer: entry.value);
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
      final parentAnswers = nestedNote ? key.protectAnswers() : <int>{};
      final optionGroups = _numberedOptionGroups(lines);
      if (!nestedNote) {
        key.context = _sectionContext(
            heading[1]!, lines, key.sourceNumbers, i, laterKeys);
      }
      // A numbered stem with its options is body evidence. For a number
      // already present before the cut, the same layout can explain its options.
      int? newStem;
      key.inExplanation = nestedNote;
      for (var j = 0; j < lines.length; j++) {
        final afterResponse = j > 0 || nestedNote;
        final readingNote = nestedNote || key.inExplanation;
        final localResponse = j > 0 && !readingNote;
        if (_isNewStem(lines[j], key, localResponse, i, laterKeys)) {
          newStem = j;
          break;
        }
        final number = optionGroups[j];
        if (number != null) {
          final prefix = _numberPrefix.firstMatch(lines[j])!;
          final value = lines[j].substring(prefix.end).trim();
          final choice = _choiceAnswer.firstMatch(value);
          if (!parentAnswers.contains(number) &&
              !key.sourceNumbers.contains(number) &&
              prefix.namedGroup('label') == null &&
              choice == null &&
              !((nestedNote || key.inExplanation) &&
                  _explanatoryProse.hasMatch(value)) &&
              (key.context != _SectionContext.appendix || !key.hasAnswers) &&
              (key.sourceNumbers.isNotEmpty ||
                  !(key.hasAnswer(number) ||
                      (key.inExplanation && key.hasAnswers)))) {
            newStem = j;
            break;
          }
          // A single objective token may introduce commentary on the options.
          if (choice != null &&
              (prefix.namedGroup('label') != null ||
                  (!key.inExplanation &&
                      !_noteContent.hasMatch(value.substring(choice.end))))) {
            _readEntry(lines[j], key, parentAnswers);
          }
          key.inExplanation = true;
          key.context = _SectionContext.appendix;
          continue;
        }
        final line = lines[j];
        _readEntry(line, key, parentAnswers);
        // A numbered list in a note, or a key for another source number,
        // belongs to the appendix. Its subsequent numbers cannot reopen the body.
        if (afterResponse && key.context != _SectionContext.appendix) {
          final entry = _numberPrefix.firstMatch(line);
          if (_explanationLine.hasMatch(line)) {
            key.context = _SectionContext.appendix;
          } else if (entry != null) {
            final sameOwner = int.parse(entry.namedGroup('number')!) ==
                key.sourceNumbers.last;
            key.context = sameOwner &&
                    !readingNote &&
                    key.context != _SectionContext.needsLaterKey
                ? _SectionContext.numbered
                : _SectionContext.appendix;
          }
        }
      }
      if (newStem != null) {
        // A rejected cut keeps the new stem in the body. Keep the answers
        // already attached to source questions before that cut.
        if (lastValid != null) {
          earlierAnswers.addAll(lastValid.confirmedSourceAnswers);
        }
        earlierAnswers.addAll(key.confirmedSourceAnswers);
        precedingNumbers.addAll(_sourceNumbers(lines.skip(newStem)));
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

  _SectionContext _sectionContext(
      String heading,
      List<String> lines,
      Set<int> body,
      int section,
      Map<int, ({int section, String answer})> laterKeys) {
    if (lines.isEmpty || body.isEmpty) return _SectionContext.appendix;
    final first = lines.first;
    final prefix = _numberPrefix.firstMatch(first);
    final ownerKey = laterKeys[body.last];
    final isAnswerHeading = heading != '解析';
    if (prefix == null ||
        num.tryParse(first) != null ||
        (ownerKey != null &&
            ownerKey.section > section &&
            ownerKey.answer == first)) {
      if (!_isSafeSubjectiveAnswer(first)) return _SectionContext.appendix;
      return isAnswerHeading
          ? _SectionContext.unnumbered
          : _SectionContext.needsLaterKey;
    }
    final number = int.parse(prefix.namedGroup('number')!);
    if (body.contains(number)) {
      return isAnswerHeading && number == body.last
          ? _SectionContext.numbered
          : _SectionContext.appendix;
    }
    // The first row can itself follow an empty local answer heading. A
    // possible local heading needs a later key before it can restore any stem.
    if (isAnswerHeading) return _SectionContext.needsLaterKey;
    return _SectionContext.appendix;
  }

  bool _isNewStem(String line, _AnswerKey key, bool afterLocalResponse,
      int section, Map<int, ({int section, String answer})> laterKeys) {
    if (key.context == _SectionContext.appendix) return false;
    final source = _sourceNumber.firstMatch(line);
    if (source == null) return false;
    final number = int.parse(source[1]!);
    if (key.sourceNumbers.contains(number) ||
        _numberPrefix.firstMatch(line)?.namedGroup('label') != null) {
      return false;
    }
    final value = line.substring(source.end).trim();
    if (_inlineExplanation.hasMatch(value)) return false;
    final choice = _choiceAnswer.firstMatch(value);
    if (choice != null && !_noteContent.hasMatch(value.substring(choice.end))) {
      return false;
    }
    final question = _questionForm.hasMatch(value);
    final instruction = _instruction.hasMatch(value);
    final completeSentence = value.endsWith('。');
    // A local response followed directly by a complete prompt supplies body
    // evidence even when the later table omits that item's answer.
    if (afterLocalResponse &&
        key.context != _SectionContext.needsLaterKey &&
        (question ||
            (key.context == _SectionContext.unnumbered &&
                instruction &&
                completeSentence))) {
      return true;
    }
    // A later key can corroborate a declarative sentence or an unpunctuated
    // instruction. Repeating an orphan answer does not create a source stem.
    final later = laterKeys[number];
    if (later == null ||
        later.section <= section ||
        (!question && !instruction && !completeSentence)) {
      return false;
    }
    final sentence = completeSentence
        ? value.substring(0, value.length - 1).trimRight()
        : value;
    return !_explanatoryProse.hasMatch(value) &&
        later.answer != value &&
        later.answer != sentence;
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
    final rawValue = line.substring(prefix.end).trim();
    // At this point the numbered line belongs to the key. A compact numeric
    // label can be removed without changing the grammar used to admit a stem
    // such as "答案42是否正确？" in the body.
    final compactLabel = _compactNumericLabel.firstMatch(rawValue);
    final labelled = prefix.namedGroup('label') != null || compactLabel != null;
    final hasMarker = prefix.namedGroup('marker') != null || labelled;
    final value =
        compactLabel == null ? rawValue : rawValue.substring(compactLabel.end);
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
    if (_explanatoryProse.hasMatch(text)) {
      return false;
    }
    return true;
  }
}

enum _SectionContext { appendix, needsLaterKey, unnumbered, numbered }

class _AnswerKey {
  _AnswerKey(this.start, this.sourceNumbers);
  final int start;
  final Set<int> sourceNumbers;
  final choices = <int, String>{};
  final subjective = <int, String>{};
  final allSubjective = <int, String>{};
  _SectionContext context = _SectionContext.appendix;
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
