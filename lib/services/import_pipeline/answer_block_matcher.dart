import 'dart:convert';

import 'text_question_region.dart';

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
  static final RegExp _optionLine = RegExp(r'^[（(]?([A-DＡ-Ｄ])(?:[)）.．、])\s*\S');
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
  // An answer heading introduces another group in the same key. An explanation
  // may mention an answer too, so require the whole paragraph to be a heading.
  static final RegExp _answerGroupHeading = RegExp(
    '^(?:(?:以下|下面|下列)\\s*(?:$_count行)?(?:是|为|给出|列出)?\\s*)?'
    r'(?:(?:单项选择|多项选择|单选|多选|选择|判断|客观|填空|简答)(?:题)?(?:部分)?(?:的)?\s*)?'
    r'(?:正式(?:的)?)?(?:标准|正确|参考)?答案\s*(?:如下|见下表)?\s*[:：。]?$',
  );
  static final RegExp _resultLink = RegExp(
    r'(?:(?<inference>(?:计算|算|推|求|可)得|(?:得|算|推|求)(?:到|出)|可知|得)|(?<copula>等于|为|是)|有)\s*$',
  );
  static const _resultNames = {'答案', '结果', '结论'};
  static const _operation =
      r'(?:计算|化简|代入|合并|求[和差积商]|求解|解(?:方程|不等式)(?:组)?|移项|约分|通分|消元|验算|换算)';
  static final RegExp _completedOperation = RegExp(
    '^(?:(?:经(?:过)?|通过)?$_operation(?:.*(?:后|完毕))?|.+相[加减乘除](?:后)?)\$',
  );
  static final RegExp _inferenceInContext = RegExp(
    '^(?:(?:由|从|根据|依据|按照|结合|经过).+?|$_operation.*?)(?:可知|得知|推知|推出|推断)(.*)\$',
  );
  static final RegExp _resultSubject = RegExp(
    r'^(?:(?:这个|该|其|它的|所求|所得)?(?:数|数值|数量|值|结果|答案|结论|解)|'
    r'(?:其|它的|该|所求的?|所得的?)(?:(?![由从将把到至的是为])[\u4e00-\u9fff])*(?:量|度|率|值|数|积|径|长))?$',
  );
  static final RegExp _basisLead = RegExp(r'^(?:由|从|根据|依据|按照|结合)\s*\S');
  static final RegExp _clauseTail = RegExp(r'[，,；;：:]\s*$');
  static final RegExp _basisForBareVerb = RegExp(
    r'^(?:(?:根据|依据|按照|结合).+|(?:由|从)(?:此|.*(?:题意|题设|条件|公式|定理|定义|数据|图|表|等式|方程))(?:中)?)$',
  );
  static final RegExp _endPunctuation = RegExp(r'[。．.!！]$');
  static final RegExp _decimalAnswer = RegExp(r'^[0-9０-９]+[.．][0-9０-９]');
  static final RegExp _startsWithDigit = RegExp(r'^[0-9０-９]');
  static final RegExp _equality = RegExp(r'[=＝]');
  static final RegExp _questionForm = RegExp(r'[?？]\s*$|_{2,}');
  static final RegExp _instruction = RegExp(
    r'^(?:请|试问|试求|求|计算|证明|简述|写出|选出|选择|填写|判断|回答|比较|列举|说明)',
  );
  static final RegExp _explanatoryProse = RegExp(r'(本题|因为|所以|解析|分析|考查)');
  static const _count = r'([0-9]{1,2}|[一二两三四五六七八九十]+)\s*';
  static final RegExp _pointCount = RegExp('$_count(?:点|项|步|条|个方面)');
  static final RegExp _lineCount = RegExp('$_count行');
  static const _quoteVerb = r'(?:引用|引述|摘录|转引)';
  static final RegExp _quotationIntro = RegExp(
    '(?:以下|下面|下列|下述|接下来).*$_quoteVerb|'
    '$_quoteVerb.*(?:如下|以下|下列)|^(?:现|再)?$_quoteVerb.*[:：]\$',
  );
  static final RegExp _commentPurpose = RegExp(r'解析|说明|分析|点评|示例|错误|误答');
  static final RegExp _forwardExample = RegExp(
    r'^(?:下面|以下|下列|下述|接下来)|如下\s*[:：]?$',
  );
  static final RegExp _exampleRole = RegExp(
    r'反例|误答|错答|错误(?:的)?(?:作答|答案|答法|做法|示范|示例)|仅(?:作|供|用于)(?:解析|说明|分析|点评)|'
    r'(?:不(?:能|可|应)|不得|不是|并非)(?:作|视|当)?(?:为|成)?(?:正式|正确|标准|参考)答案',
  );
  static final RegExp _exampleLabel = RegExp(
    r'^(?:(?:学生|考生)(?:的)?)?(?:反例|误答|错答|错误)(?:示例|示范|作答)?\s*[:：]$',
  );
  static final RegExp _exampleEnd = RegExp(
    r'^(?:上述|上文|上面|以上|前述|前面)|'
    r'^(?:示例|反例|例子|举例)(?:到此)?结束',
  );
  static final RegExp _paragraph = RegExp(r'[^\r\n]+');
  static final RegExp _clauseBreak = RegExp(r'[，,；;。]');
  static final RegExp _operandStructure = RegExp(
    r'[\s\p{N}\p{S}一二两三四五六七八九十零百千的与（(]',
    unicode: true,
  );

  ({
    String questionBodyText,
    Map<int, String> answers,
    String answerBlockText
  }) splitAnswerBlock(String rawText, {List<DocxLocalSection>? localSections}) {
    final headings = _answerStart.allMatches(rawText).toList();
    if (headings.isEmpty) {
      return (
        questionBodyText: rawText,
        answers: const <int, String>{},
        answerBlockText: ''
      );
    }
    final examples = _exampleParagraphs(rawText, headings.first.start);
    final matches = headings
        .where((heading) => !examples.containsKey(heading.start))
        .toList();
    final omitted = examples.values.toSet();

    _AnswerKey? lastValid;
    _AnswerKey? pendingLocal;
    final earlierAnswers = <int, String>{};
    final localAnswers = <int, ({String answer, bool ownsStem})>{};
    final initialBody =
        LineSplitter.split(rawText.substring(0, matches.first.start))
            .where((line) => line.trim().isNotEmpty)
            .toList();
    final sourceQuestions = <int, _PhysicalQuantity?>{};
    var lastSource = _recordSourceQuestions(initialBody, sourceQuestions);
    var paragraph = initialBody.length;
    final sectionParagraphs = <({int heading, int contents})>[];
    final laterKeys = <int, ({int section, String answer})>{};
    final sections = <List<String>>[];
    final originalSections = <List<String>>[];
    final lineParagraphs = <List<int>>[];
    for (var i = 0; i < matches.length; i++) {
      final end =
          i + 1 < matches.length ? matches[i + 1].start : rawText.length;
      final original =
          LineSplitter.split(rawText.substring(matches[i].end, end))
              .map((line) => line.trim())
              .where((line) => line.isNotEmpty)
              .toList();
      final headingLines = LineSplitter.split(matches[i][0]!)
          .where((line) => line.trim().isNotEmpty)
          .length;
      sectionParagraphs
          .add((heading: paragraph, contents: paragraph + headingLines));
      final contents = paragraph + headingLines;
      final retained = [
        for (var j = 0; j < original.length; j++)
          if (!omitted.contains(contents + j)) contents + j,
      ];
      final lines = [for (final row in retained) original[row - contents]];
      originalSections.add(original);
      lineParagraphs.add(retained);
      sections.add(lines);
      paragraph += headingLines + original.length;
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
      final noteParent = lastValid ??
          (lines.isNotEmpty && _sourceNumber.firstMatch(lines.first) == null
              ? pendingLocal
              : null);
      final nestedNote = heading[1] == '解析' && noteParent != null;
      final key = nestedNote
          ? noteParent
          : _AnswerKey(heading.start, sourceQuestions.keys.toSet(),
              firstSection: i);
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
      final markers = lines.map(_sourceNumber.firstMatch).toList();
      final points = _ExplanationPoints(markers);
      for (var j = 0; j < lines.length; j++) {
        final afterResponse = j > 0 || nestedNote;
        final line = lines[j];
        if (afterResponse && key.hasAnswers && _opensAnswerGroup(line)) {
          // New entries may resolve previous text answers, but a choice already
          // confirmed in the preceding group keeps its authority.
          parentAnswers
            ..clear()
            ..addAll(key.protectAnswers(choicesOnly: true));
          points.reset();
          key.context = _SectionContext.appendix;
          key.inExplanation = false;
          key.lastSpaceNumber = null;
          continue;
        }
        final source = markers[j];
        final sourceNumber = source == null ? null : int.parse(source[1]!);
        final owner = key.sourceNumbers.lastOrNull;
        final later = laterKeys[sourceNumber];
        final corroborated = later != null && later.section > i;
        final mayResume = points.permitsStem(j, sourceNumber,
            explicitMarker: line.startsWith('第'), corroborated: corroborated);
        final localResponse =
            afterResponse && (!nestedNote || points.afterProse);
        if (mayResume && _isNewStem(line, key, localResponse, i, laterKeys)) {
          newStem = j;
          break;
        }
        if (points.afterProse &&
            sourceNumber != null &&
            owner != null &&
            !(mayResume && optionGroups.containsKey(j)) &&
            (points.last != null ||
                key.hasAnswer(sourceNumber) ||
                (key.context != _SectionContext.appendix &&
                    sourceNumber <= owner)) &&
            _numberPrefix.firstMatch(line)?.namedGroup('label') == null) {
          points.last = sourceNumber;
          continue;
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
        final entry = _numberPrefix.firstMatch(line);
        if (afterResponse &&
            entry == null &&
            source == null &&
            (key.context != _SectionContext.appendix || key.hasAnswers)) {
          // The prose belongs to the preceding response. A following
          // numbered explanation can restart at 1 independently of the body.
          points.afterProse = true;
          points.count = _declaredCount(_pointCount, line) ?? points.count;
          parentAnswers.addAll(key.protectAnswers());
        }
        final readingNote = nestedNote || key.inExplanation;
        _readEntry(line, key, parentAnswers);
        // A numbered list in a note, or a key for another source number,
        // belongs to the appendix. Its subsequent numbers cannot reopen the body.
        if (afterResponse &&
            key.context != _SectionContext.appendix &&
            entry != null &&
            !points.afterProse) {
          final sameOwner =
              int.parse(entry.namedGroup('number')!) == key.sourceNumbers.last;
          key.context = sameOwner &&
                  !readingNote &&
                  key.context != _SectionContext.needsLaterKey
              ? _SectionContext.numbered
              : _SectionContext.appendix;
        }
      }
      if (newStem != null) {
        // A rejected cut keeps the new stem in the body. Keep the answers
        // already attached to source questions before that cut.
        if (lastValid != null) {
          earlierAnswers.addAll(lastValid.confirmedSourceAnswers);
        }
        earlierAnswers.addAll(key.confirmedSourceAnswers);
        if (key.sourceNumbers.isNotEmpty) {
          final retained = <String>[];
          final stemParagraph = lineParagraphs[i][newStem];
          for (var k = key.firstSection; k <= i; k++) {
            if (k != key.firstSection) retained.add(matches[k][1]!);
            retained.addAll(k == i
                ? originalSections[k]
                    .take(stemParagraph - sectionParagraphs[k].contents)
                : originalSections[k]);
          }
          final owner = key.sourceNumbers.last;
          final local = _localSection(
              sectionParagraphs[key.firstSection].heading,
              stemParagraph,
              owner,
              retained,
              key);
          localSections?.add(local);
          if (local.answer case final String answer) {
            localAnswers[owner] =
                (answer: answer, ownsStem: owner == lastSource);
            if (earlierAnswers.containsKey(owner)) {
              earlierAnswers[owner] = answer;
            }
          }
        }
        lastSource =
            _recordSourceQuestions(lines.skip(newStem), sourceQuestions) ??
                lastSource;
        lastValid = null;
        pendingLocal = null;
        continue;
      }
      if (points.last != null &&
          key.context == _SectionContext.unnumbered &&
          key.sourceNumbers.isNotEmpty &&
          sections[key.firstSection].isNotEmpty) {
        // Even without a following real stem, a bare response can own a
        // numbered explanation. Its points must not be sent to the regionizer.
        final owner = key.sourceNumbers.last;
        final response = sections[key.firstSection].first;
        if (!key.hasAnswer(owner) || num.tryParse(response) != null) {
          key.allSubjective[owner] = response;
          key.subjective[owner] = response;
        }
      }
      if (key.hasAnswers) {
        lastValid = key;
        pendingLocal = null;
      } else if (i == matches.length - 1 &&
          lines.isEmpty &&
          originalSections[i].isNotEmpty &&
          key.sourceNumbers.isNotEmpty) {
        // A terminal example-only appendix has no eligible answers. Keep it
        // out of the body too, where its labels could attach to a source item.
        lastValid ??= key;
      } else if (key.context == _SectionContext.unnumbered) {
        pendingLocal = key;
      }
    }
    if (lastValid != null) {
      final answers = {...earlierAnswers, ...lastValid.answers};
      if (matches[lastValid.firstSection][1] == '解析') {
        for (final entry in localAnswers.entries) {
          final note = lastValid.allSubjective[entry.key];
          if (note != null &&
              !lastValid.choices.containsKey(entry.key) &&
              !lastValid.labelledAnswers.contains(entry.key) &&
              _restatesAnswer(note, entry.value.answer,
                  entry.value.ownsStem ? sourceQuestions[entry.key] : null)) {
            answers[entry.key] = entry.value.answer;
          }
        }
      }
      return (
        questionBodyText: rawText.substring(0, lastValid.start).trim(),
        answers: answers,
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

  int? _recordSourceQuestions(
      Iterable<String> lines, Map<int, _PhysicalQuantity?> questions) {
    int? number;
    final body = <String>[];
    void finish() {
      final id = number;
      if (id == null) return;
      // A duplicate source number cannot identify which prompt owns a local
      // response. Keep its number for the existing key and stem parsing.
      questions[id] = questions.containsKey(id)
          ? null
          : _PhysicalQuantity.requestedBy(body);
    }

    for (final line in lines) {
      final marker = _sourceNumber.firstMatch(line);
      if (marker != null) {
        finish();
        number = int.parse(marker[1]!);
        body
          ..clear()
          ..add(line.substring(marker.end));
      } else if (number != null) {
        body.add(line);
      }
    }
    finish();
    return number;
  }

  bool _restatesAnswer(
      String note, String localAnswer, _PhysicalQuantity? requested) {
    final statement = note.endsWith(localAnswer)
        ? note
        : note.replaceFirst(_endPunctuation, '').trimRight();
    if (!statement.endsWith(localAnswer)) return false;
    // A result clause can explain a known answer. In a longer number or noun
    // the same suffix is part of the new answer, including its punctuation.
    final prefix =
        statement.substring(0, statement.length - localAnswer.length);
    final predicate = _resultLink.firstMatch(prefix);
    if (predicate == null) return false;
    final context = prefix
        .substring(0, predicate.start)
        .replaceFirst(_clauseTail, '')
        .trim();
    // A change of state can have the same source preposition and final copula
    // as a derivation. The accepted row stays intact without a completed
    // operation or an inference explicitly tied to its basis.
    final inferred = _inferenceInContext.firstMatch(context);
    if (inferred != null) {
      // In “由题意可知这个数是二”, the subject points back to the result.
      // Any substantive relation after “可知” is part of the complete answer.
      final subject = inferred[1]!.trim();
      if (requested != null && predicate.namedGroup('copula') != null) {
        final sameQuantity = requested.matchesInference(subject);
        if (sameQuantity != null) return sameQuantity;
      }
      return _resultSubject.hasMatch(subject);
    }
    if (predicate.namedGroup('copula') != null &&
        _resultNames.contains(context)) {
      return true;
    }
    if (_completedOperation.hasMatch(context)) return true;
    final inference = predicate.namedGroup('inference');
    if (inference == null ||
        context.endsWith('的') ||
        _resultLink.hasMatch(context)) {
      return false;
    }
    return inference == '得'
        ? _basisForBareVerb.hasMatch(context)
        : _basisLead.hasMatch(context);
  }

  String? _exampleDirective(String line) {
    // A source stem, option or numbered key may itself discuss a mistake.
    // Only standalone prose can assign the following paragraphs to an example.
    if (_sourceNumber.hasMatch(line) ||
        _numberPrefix.hasMatch(line) ||
        _optionLine.hasMatch(line)) {
      return null;
    }
    // Scope belongs to the latest direction in the sentence. A reference to
    // earlier mistakes can introduce an official answer in its next clause.
    String? directive;
    for (final clause in line.split(_clauseBreak)) {
      final text = clause.trim();
      if (_forwardExample.hasMatch(text) ||
          _quotationIntro.hasMatch(text) ||
          _exampleLabel.hasMatch(text) ||
          _exampleEnd.hasMatch(text)) {
        directive = text;
      } else if (directive != null) {
        directive += text;
      }
    }
    if (directive == null || _exampleEnd.hasMatch(directive)) return null;
    if (_exampleLabel.hasMatch(directive) ||
        _exampleRole.hasMatch(directive) ||
        (_quotationIntro.hasMatch(directive) &&
            _commentPurpose.hasMatch(directive))) {
      return directive;
    }
    return null;
  }

  bool _opensAnswerGroup(String line) {
    if (_answerGroupHeading.hasMatch(line)) return true;
    if (!_exampleEnd.hasMatch(line)) return false;
    final finalClause = line
        .split(_clauseBreak)
        .map((part) => part.trim())
        .where((part) => part.isNotEmpty)
        .lastOrNull;
    return finalClause != null && _answerGroupHeading.hasMatch(finalClause);
  }

  Map<int, int> _exampleParagraphs(String rawText, int firstHeading) {
    // Keep the original paragraph ordinal for local Review explanations and
    // the original character offset for ignoring headings inside the example.
    final omitted = <int, int>{};
    var paragraph = -1;
    int? remaining = 0;
    var sawEntry = false;
    for (final match in _paragraph.allMatches(rawText)) {
      final line = match[0]!.trim();
      if (line.isEmpty) continue;
      paragraph++;
      if (match.start <= firstHeading) continue;
      if (remaining != null && remaining > 0) {
        // A counted example owns exactly these nonempty source paragraphs.
        // Its contents cannot start, shorten or extend their enclosing span.
        omitted[match.start] = paragraph;
        remaining--;
        continue;
      }
      final directive = _exampleDirective(line);
      if (directive != null) {
        omitted[match.start] = paragraph;
        remaining = _declaredCount(_lineCount, directive);
        sawEntry = false;
        continue;
      }
      if (remaining == 0) continue;
      final heading = _answerStart.hasMatch(line) || _opensAnswerGroup(line);
      final entry = _numberPrefix.firstMatch(line);
      if (_exampleEnd.hasMatch(line) ||
          sawEntry && (heading || entry == null || _startsSourcePrompt(line))) {
        remaining = 0;
        continue;
      }
      omitted[match.start] = paragraph;
      if (!heading) sawEntry = true;
    }
    return omitted;
  }

  bool _startsSourcePrompt(String line) {
    final source = _sourceNumber.firstMatch(line);
    if (source == null) return false;
    final value = line.substring(source.end);
    if (_questionForm.hasMatch(value)) return true;
    final command = _instruction.firstMatch(value);
    return command != null &&
        value.endsWith('。') &&
        (line.startsWith('第') ||
            _operandStructure.hasMatch(value.substring(command.end)));
  }

  int? _declaredCount(RegExp pattern, String line) {
    final count = pattern.firstMatch(line)?[1];
    if (count == null) return null;
    final arabic = int.tryParse(count);
    if (arabic != null) return arabic;
    const digits = '零一二三四五六七八九';
    final parts = count.replaceAll('两', '二').split('十');
    if (parts.length == 1) {
      final digit = digits.indexOf(parts.first);
      return digit > 0 ? digit : null;
    }
    if (parts.length != 2) return null;
    final tens = parts.first.isEmpty ? 1 : digits.indexOf(parts.first);
    final units = parts.last.isEmpty ? 0 : digits.indexOf(parts.last);
    return tens > 0 && units >= 0 ? tens * 10 + units : null;
  }

  DocxLocalSection _localSection(
      int start, int end, int owner, List<String> lines, _AnswerKey key) {
    final confirmed = key.choices[owner] ?? key.allSubjective[owner];
    String? bareAnswer;
    final note = <String>[];
    var readingNote = false;
    for (var j = 0; j < lines.length; j++) {
      final line = lines[j];
      final prefix = _numberPrefix.firstMatch(line);
      final numberedAnswer =
          prefix != null && int.parse(prefix.namedGroup('number')!) == owner;
      if (!readingNote &&
          (j == 0 || numberedAnswer) &&
          !_explanationLine.hasMatch(line)) {
        final inline = _inlineExplanation.firstMatch(line);
        if (j == 0 && (!numberedAnswer || num.tryParse(line) != null)) {
          bareAnswer = line.substring(0, inline?.start).trim();
        }
        if (inline != null) {
          readingNote = true;
          note.add(line.substring(inline.end).trim());
        }
        continue;
      }
      readingNote = true;
      final header = _explanationLine.firstMatch(line);
      final body = header == null ? line : line.substring(header.end).trim();
      if (body.isNotEmpty) note.add(body);
    }
    return (
      start: start,
      end: end,
      owner: owner,
      answer: bareAnswer != null && num.tryParse(bareAnswer) != null
          ? bareAnswer
          : (confirmed ?? bareAnswer),
      explanation: note.join('\n')
    );
  }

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
    final command = _instruction.firstMatch(value);
    final instruction = command != null;
    final completeSentence = value.endsWith('。');
    // A local response followed directly by a complete prompt supplies body
    // evidence even when the later table omits that item's answer.
    if (afterLocalResponse &&
        key.context != _SectionContext.needsLaterKey &&
        (question ||
            ((key.context == _SectionContext.unnumbered ||
                    line.startsWith('第') ||
                    (command != null &&
                        _operandStructure
                            .hasMatch(value.substring(command.end)))) &&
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
        if (labelled) key.labelledAnswers.add(number);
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
    if (labelled) {
      key.labelledAnswers.add(number);
    } else {
      key.labelledAnswers.remove(number);
    }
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

class _PhysicalQuantity {
  const _PhysicalQuantity(this.owner, this.measure);
  final String owner;
  final String measure;

  static final _measure = RegExp(
    r'(?:(?:平均|瞬时|初始|最终|最大|最小|总|净|相对|绝对))*'
    r'(?:质量|密度|速度|速率|温度|长度|宽度|高度|距离|路程|面积|体积|时间|加速度|压力|压强|功率|能量|电压|电流|电阻)$',
  );
  static final _ownerName = RegExp(r'^[\p{L}\p{N}]+$', unicode: true);
  static final _compound = RegExp(r'[的与和及或由从把将到至是为]|分别|同时');
  static final _command = RegExp(r'^(?:请)?(?:先|再|另|同时|分别)?(?:试求|求出?|计算出?)\s*');
  static final _howMuch = RegExp(r'(?:等于|是|为)?多少$');
  static final _clause = RegExp(r'[，,。；;：:\n？?!！]');
  static final _label = RegExp(r'^(?:[甲乙丙丁戊己庚辛壬癸A-ZＡ-Ｚ]|\d+号)(?=.)');
  static final _unmarkedOwner = RegExp(
    r'^(?:其|它|该|[甲乙丙丁戊己庚辛壬癸A-ZＡ-Ｚ]|(?:[甲乙丙丁戊己庚辛壬癸A-ZＡ-Ｚ]|\d+号|该)?(?:物体|物块|小球|球|小车|车))$',
  );
  static final _plural = RegExp(r'[甲乙丙丁戊己庚辛壬癸]{2}|各自|两个|两球|两车|多个');

  static _PhysicalQuantity? requestedBy(List<String> body) {
    final clauses = body
        .expand((line) => line.split(_clause))
        .map((part) => part.trim())
        .where((part) => part.isNotEmpty)
        .toList();
    if (clauses.isEmpty) return null;
    for (final part in clauses.take(clauses.length - 1)) {
      if (_command.hasMatch(part) || _howMuch.hasMatch(part)) return null;
    }
    final last = clauses.last;
    final command = _command.firstMatch(last);
    final howMuch = _howMuch.firstMatch(last);
    if (command == null && howMuch == null) return null;
    return parse(last.substring(command?.end ?? 0, howMuch?.start).trim());
  }

  static _PhysicalQuantity? parse(String phrase, {String? knownOwner}) {
    final quantity = _measure.firstMatch(phrase);
    if (quantity == null) return null;
    final possessive = phrase.indexOf('的');
    var owner = '';
    var measure = phrase;
    if (possessive >= 0) {
      owner = phrase.substring(0, possessive).trimRight();
      measure = phrase.substring(possessive + 1).trimLeft();
      if (owner.isEmpty) return null;
    } else {
      final prefix = phrase.substring(0, quantity.start).trimRight();
      if (knownOwner != null &&
          knownOwner.isNotEmpty &&
          prefix.startsWith(knownOwner)) {
        owner = knownOwner;
        measure = phrase.substring(owner.length).trimLeft();
      } else if (_unmarkedOwner.hasMatch(prefix)) {
        owner = prefix;
        measure = quantity[0]!;
      }
      // With no ownership boundary, keep the whole quantity name. Removing a
      // nominal modifier could turn angular velocity into velocity.
    }
    if (!_ownerName.hasMatch(measure) ||
        _compound.hasMatch(measure) ||
        _plural.hasMatch(phrase) ||
        (owner.isNotEmpty &&
            (!_ownerName.hasMatch(owner) || _compound.hasMatch(owner)))) {
      return null;
    }
    return _PhysicalQuantity(owner, measure);
  }

  bool? matchesInference(String text) {
    // Generic pointers such as 其值 use the existing result rule. A named
    // physical quantity must agree in full, including any owner or modifier.
    if (!_measure.hasMatch(text)) return null;
    final stated = parse(text, knownOwner: owner);
    if (stated == null || stated.measure != measure) return false;
    final subject = stated.owner;
    if (subject.isEmpty ||
        subject == owner ||
        subject == '其' ||
        subject == '它' ||
        subject == '该') {
      return true;
    }
    final namedOwner = owner.startsWith('该') ? owner.substring(1) : owner;
    if (subject == namedOwner) return true;
    if (!subject.startsWith('该') || namedOwner.isEmpty) return false;
    final referent = subject.substring(1);
    return referent == namedOwner ||
        referent == namedOwner.replaceFirst(_label, '');
  }
}

enum _SectionContext { appendix, needsLaterKey, unnumbered, numbered }

// Explanation points have their own numbering. Once a list starts, a source
// stem needs evidence that the list ended or that the number starts over.
class _ExplanationPoints {
  _ExplanationPoints(List<RegExpMatch?> markers) {
    for (var i = 0; i < markers.length; i++) {
      final marker = markers[i];
      if (marker != null) _lastOccurrence[int.parse(marker[1]!)] = i;
    }
  }

  final _lastOccurrence = <int, int>{};
  bool afterProse = false;
  int? last;
  int? count;

  void reset() {
    afterProse = false;
    last = null;
    count = null;
  }

  bool permitsStem(int position, int? number,
      {required bool explicitMarker, required bool corroborated}) {
    final previous = last;
    if (previous == null) return true;
    if (number == null || _lastOccurrence[number] != position) return false;
    final limit = count;
    if (limit != null && previous < limit && number == previous + 1) {
      return false;
    }
    return explicitMarker ||
        number <= previous ||
        previous == limit ||
        corroborated;
  }
}

class _AnswerKey {
  _AnswerKey(this.start, this.sourceNumbers, {this.firstSection = 0});
  final int start;
  final int firstSection;
  final Set<int> sourceNumbers;
  final choices = <int, String>{};
  final subjective = <int, String>{};
  final allSubjective = <int, String>{};
  final labelledAnswers = <int>{};
  _SectionContext context = _SectionContext.appendix;
  bool inExplanation = false;
  int? lastSpaceNumber;

  bool get hasAnswers => choices.isNotEmpty || allSubjective.isNotEmpty;
  bool hasAnswer(int number) =>
      choices.containsKey(number) ||
      (choices.isEmpty ? allSubjective : subjective).containsKey(number);
  Map<int, String> get answers =>
      choices.isEmpty ? allSubjective : {...subjective, ...choices};
  Set<int> protectAnswers({bool choicesOnly = false}) {
    // A following note can add evidence for a missing item but cannot change
    // which answers were admitted in the completed parent section.
    if (choices.isEmpty) subjective.addAll(allSubjective);
    return (choicesOnly ? choices : answers).keys.toSet();
  }

  Map<int, String> get confirmedSourceAnswers => Map.of(answers)
    ..removeWhere((number, _) => !sourceNumbers.contains(number));
}
