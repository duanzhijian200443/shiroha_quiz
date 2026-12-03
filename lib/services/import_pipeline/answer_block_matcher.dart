import 'dart:convert';

import 'docx_field_boundaries.dart';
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
    r'(?:(?<label>标准答案|正确答案|答案)(?=[:：\s]|$|'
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
  static final RegExp _decimalAnswer = RegExp(r'^[0-9０-９]+[.．][0-9０-９]');
  static final RegExp _decimalCalculation = RegExp(
    r'^[0-9０-９]+[.．][0-9０-９]+\s*(?:[+＋−－×÷*/^＝=\-]|\p{L}+\s*[=＝])',
    unicode: true,
  );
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

  ({String questionBodyText, Map<int, String> answers, String answerBlockText})
      splitAnswerBlock(String rawText,
          {List<DocxLocalSection>? localSections,
          Map<int, String>? explanations}) {
    final headings = _answerStart.allMatches(rawText).toList();
    final paragraphs = _paragraph
        .allMatches(rawText)
        .where((match) => match[0]!.trim().isNotEmpty)
        .toList();
    final quoted = quotedDocxParagraphStarts(paragraphs);
    final examples = _exampleParagraphs(paragraphs, quoted);
    final matches = headings
        .where((heading) =>
            !examples.containsKey(heading.start) &&
            !quoted.contains(heading.start))
        .toList();
    final exampleRows = examples.values.toSet();
    final omitted = {
      ...exampleRows,
      for (var i = 0; i < paragraphs.length; i++)
        if (quoted.contains(paragraphs[i].start)) i,
    };
    final initialBody = LineSplitter.split(
            rawText.substring(0, matches.firstOrNull?.start ?? rawText.length))
        .where((line) => line.trim().isNotEmpty)
        .toList();
    final sourceNumbers = <int>{};
    int? owner;
    for (var i = 0; i < initialBody.length;) {
      if (exampleRows.contains(i)) {
        final start = i;
        while (i < initialBody.length && exampleRows.contains(i)) {
          i++;
        }
        final quote =
            initialBody.sublist(start, i).map((line) => line.trim()).join('\n');
        // An illustration can precede the first real key (or be its only
        // apparent heading). Preserve its range without parsing its numbers.
        localSections?.add((
          start: start,
          end: i,
          owner: owner ?? -1,
          answer: null,
          explanation: quote
        ));
        if (owner != null && localSections == null && explanations != null) {
          explanations[owner] = [
            if (explanations[owner] case final prior?) prior,
            quote
          ].join('\n');
        }
      } else if (omitted.contains(i)) {
        // Inline source text remains with its stem for the assembler.
        i++;
      } else {
        final number = _sourceNumber.firstMatch(initialBody[i++]);
        if (number != null) {
          owner = int.parse(number[1]!);
          sourceNumbers.add(owner);
        }
      }
    }
    if (matches.isEmpty) {
      return (
        questionBodyText: rawText,
        answers: const <int, String>{},
        answerBlockText: ''
      );
    }

    _AnswerKey? lastValid;
    _AnswerKey? pendingLocal;
    final admittedAnswers = <Map<int, String>>[];
    final sources = <Set<int>>[];
    final limits = <int>[];
    final localRanges = <({int first, int last, int owner, int end})>[];
    var firstTerminal = 0;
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
      sources.add(Set.of(sourceNumbers));
      final noteParent = lastValid ??
          (lines.isNotEmpty && _sourceNumber.firstMatch(lines.first) == null
              ? pendingLocal
              : null);
      final nestedNote = heading[1] == '解析' && noteParent != null;
      final key = nestedNote
          ? noteParent
          : _AnswerKey(heading.start, Set.of(sourceNumbers), firstSection: i);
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
      final declared = _DeclaredPoints();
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
        if (heading[1] == '解析') {
          if (_decimalCalculation.hasMatch(line)) continue;
          if (declared.owns(line, sourceNumber)) continue;
          if (_pointIntro.hasMatch(line)) {
            declared.start(_declaredCount(_pointCount, line) ?? 0);
          }
        }
        final owner = key.sourceNumbers.lastOrNull;
        final later = laterKeys[sourceNumber];
        final corroborated = later != null && later.section > i;
        final mayResume = points.permitsStem(j, sourceNumber,
            explicitMarker: line.startsWith('第'), corroborated: corroborated);
        final localResponse =
            afterResponse && (!nestedNote || points.afterProse);
        final afterLocalNote = heading[1] == '解析' &&
            j > 0 &&
            (!_numberPrefix.hasMatch(lines.first) ||
                _decimalCalculation.hasMatch(lines.first));
        if (mayResume &&
            afterLocalNote &&
            line.startsWith('第') &&
            _startsSourcePrompt(line) &&
            !key.sourceNumbers.contains(sourceNumber)) {
          newStem = j;
          break;
        }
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
          if ((_role(heading[1]!) == _SectionRole.answer ||
                  (mayResume &&
                      afterLocalNote &&
                      value.isNotEmpty &&
                      !_noteLabel.hasMatch(value))) &&
              !parentAnswers.contains(number) &&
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
      admittedAnswers.add(_role(heading[1]!) == _SectionRole.answer
          ? Map.of(key.answers)
          : <int, String>{});
      limits.add(newStem == null
          ? originalSections[i].length
          : lineParagraphs[i][newStem] - sectionParagraphs[i].contents);
      if (newStem != null) {
        if (key.sourceNumbers.isNotEmpty) {
          localRanges.add((
            first: key.firstSection,
            last: i,
            owner: key.sourceNumbers.last,
            end: lineParagraphs[i][newStem]
          ));
        }
        sourceNumbers.addAll(_sourceNumbers(lines.skip(newStem)));
        firstTerminal = i + 1;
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
    // Layout discovery above identifies where source questions resume. Field
    // authority comes only from each original heading and its bounded rows.
    final answers = <int, String>{};
    final tailNotes = <int, List<String>>{};
    final localNotes = <int, List<String>>{};
    var rangeIndex = 0;
    int? tailCut;
    int? finalLocalOwner;
    for (var i = 0; i < matches.length; i++) {
      final range =
          rangeIndex < localRanges.length ? localRanges[rangeIndex] : null;
      final local = range != null && i >= range.first && i <= range.last;
      final role = _role(matches[i][1]!);
      final notes = local ? localNotes : tailNotes;
      final bodyNumbers = sources[i];
      final original = originalSections[i].take(limits[i]).toList();
      if (i == firstTerminal &&
          matches[i][1] == '答案' &&
          bodyNumbers.isNotEmpty &&
          sections[i].isNotEmpty &&
          sections[i].every((line) => !_fieldRow.hasMatch(line))) {
        // A standalone local answer at the end of the last question has no
        // subsequent source stem to close it. Its following note shares it.
        finalLocalOwner = bodyNumbers.last;
      } else if (role != _SectionRole.explanation) {
        finalLocalOwner = null;
      }
      final owner =
          local ? range.owner : finalLocalOwner ?? bodyNumbers.singleOrNull;
      if (role == _SectionRole.answer) {
        for (final entry in admittedAnswers[i].entries) {
          if (bodyNumbers.isEmpty || bodyNumbers.contains(entry.key)) {
            answers[entry.key] = entry.value;
          }
        }
      }
      _readSectionFields(role, original, sectionParagraphs[i].contents, omitted,
          bodyNumbers, owner, admittedAnswers[i], answers, notes);
      if (local && i == range.last) {
        localSections?.add((
          start: sectionParagraphs[range.first].heading,
          end: range.end,
          owner: range.owner,
          answer: answers[range.owner],
          explanation: localNotes.remove(range.owner)?.join('\n') ?? ''
        ));
        for (final entry in localNotes.entries) {
          (tailNotes[entry.key] ??= []).addAll(entry.value);
        }
        localNotes.clear();
        rangeIndex++;
      }
      if (i >= firstTerminal &&
          (role != _SectionRole.answer ||
              bodyNumbers.isNotEmpty ||
              admittedAnswers[i].isNotEmpty)) {
        tailCut ??= matches[i].start;
      }
    }
    for (final entry in tailNotes.entries) {
      explanations?[entry.key] = entry.value.join('\n');
    }
    return (
      questionBodyText:
          tailCut == null ? rawText : rawText.substring(0, tailCut).trim(),
      answers: answers,
      answerBlockText: tailCut == null ? '' : rawText.substring(tailCut),
    );
  }

  Set<int> _sourceNumbers(Iterable<String> lines) => {
        for (final line in lines)
          if (_sourceNumber.firstMatch(line) case final match?)
            int.parse(match[1]!),
      };

  _SectionRole _role(String heading) => switch (heading) {
        '解析' => _SectionRole.explanation,
        '答案与解析' || '答案及解析' => _SectionRole.mixed,
        _ => _SectionRole.answer,
      };

  static final _fieldRow = RegExp(
    r'^(?:[（(]\s*(\d{1,3})\s*[)）]\s*|(?:第\s*)?(\d{1,3})(?!\d)'
    r'(?:\s*(?:题\s*[:：]?|[.．、:：])\s*|\s+|(?=[A-DＡ-Ｄ√×]|(?:正确答案|标准答案|答案|解析)[:：])))',
  );
  static final _answerLabel = RegExp(r'^(?:标准答案|正确答案|参考答案|答案)\s*[:：]\s*');
  static final _noteLabel = RegExp(r'^(?:答案解析|解析|分析|详解)\s*[:：]\s*');
  static final _mixedShortKey = RegExp(
    '^$_choiceToken\$|'
    r'^[+＋−－\-]?[0-9０-９]+(?:[.．][0-9０-９]+)?(?:[/／][0-9０-９]+)?[%％]?$',
  );
  static final _noteBoundary =
      RegExp(r'(?:\s+|[，,。．.;；]\s*)(?:答案解析|解析|分析|详解)\s*[:：]\s*');
  static final _answerBoundary =
      RegExp(r'(?:([。.!！])\s*|[，,；;]\s*|\s+)(?:标准答案|正确答案|答案)\s*[:：]\s*');
  static final _pointIntro =
      RegExp(r'以下|下面|下列|接下来|如下|按(?:照)?[^，。；]{0,8}(?:点|步|条)说明');

  ({String? answer, String note}) _mixedFields(String text) {
    final answerLabel = _answerLabel.firstMatch(text);
    final noteLabel = _noteLabel.firstMatch(text);
    if (noteLabel != null) {
      final body = text.substring(noteLabel.end);
      final boundary = unquotedDocxFields(body, _answerBoundary).firstOrNull;
      return boundary == null
          ? (answer: null, note: body)
          : (
              answer: body.substring(boundary.end).trim(),
              note: body
                  .substring(0, boundary.start + (boundary[1]?.length ?? 0))
                  .trim()
            );
    }
    final body = text.substring(answerLabel?.end ?? 0);
    final boundary = unquotedDocxFields(body, _noteBoundary).firstOrNull;
    final value = body.substring(0, boundary?.start).trim();
    if (answerLabel != null ||
        (boundary != null && _mixedShortKey.hasMatch(value))) {
      return (
        answer: value,
        note: boundary == null ? '' : body.substring(boundary.end)
      );
    }
    return (answer: null, note: text);
  }

  void _readSectionFields(
      _SectionRole role,
      List<String> lines,
      int firstParagraph,
      Set<int> omitted,
      Set<int> sources,
      int? defaultOwner,
      Map<int, String> admitted,
      Map<int, String> answers,
      Map<int, List<String>> notes) {
    var owner = defaultOwner;
    var inNote = false;
    final declared = _DeclaredPoints();
    void append(String text) {
      final number = owner;
      if (number != null && text.isNotEmpty && sources.contains(number)) {
        (notes[number] ??= []).add(text);
      }
    }

    for (var i = 0; i < lines.length; i++) {
      final line = lines[i];
      if (omitted.contains(firstParagraph + i) ||
          (role == _SectionRole.explanation &&
              owner != null &&
              _decimalCalculation.hasMatch(line))) {
        append(line);
        continue;
      }
      final row = _fieldRow.firstMatch(line);
      final number = row == null ? null : int.parse((row[1] ?? row[2])!);
      if (declared.owns(line, number)) {
        append(line);
        continue;
      }
      if (role == _SectionRole.answer &&
          i == 0 &&
          defaultOwner != null &&
          (row == null ||
              num.tryParse(line) != null ||
              RegExp(r'^\d+[.．]\d+\s*\p{L}+$', unicode: true).hasMatch(line)) &&
          !_explanationLine.hasMatch(line) &&
          !_opensAnswerGroup(line) &&
          _isSafeSubjectiveAnswer(line)) {
        final boundary = _noteBoundary.firstMatch(line);
        answers.putIfAbsent(
            defaultOwner, () => line.substring(0, boundary?.start).trim());
        if (boundary != null) append(line.substring(boundary.end));
        continue;
      }
      final value = row == null ? line : line.substring(row.end).trim();
      if (number != null) {
        if (role != _SectionRole.answer || admitted.containsKey(number)) {
          owner = sources.contains(number) || sources.isEmpty ? number : null;
          inNote = false;
        }
      }
      switch (role) {
        case _SectionRole.explanation:
          append(value);
        case _SectionRole.mixed:
          final fields = _mixedFields(value);
          final answer = fields.answer;
          if (answer != null && answer.isNotEmpty && owner != null) {
            answers[owner] = answer;
          }
          append(fields.note);
        case _SectionRole.answer:
          if (_opensAnswerGroup(line)) continue;
          final boundary = _noteBoundary.firstMatch(value);
          final label = _noteLabel.firstMatch(value);
          if (boundary != null || label != null) {
            inNote = true;
            append(value.substring((boundary ?? label)!.end));
          } else if (row == null || inNote) {
            append(line);
            inNote = true;
          } else {
            final answerPart =
                value.substring(_answerLabel.firstMatch(value)?.end ?? 0);
            final choice = _choiceAnswer.firstMatch(answerPart);
            if (choice != null) {
              final tail = answerPart
                  .substring(choice.end)
                  .replaceFirst(RegExp(r'^[\s，,。.;；]+'), '');
              if (tail.isNotEmpty) {
                append(tail);
                inNote = true;
              }
            }
          }
      }
      if ((role != _SectionRole.answer || row == null || inNote) &&
          _pointIntro.hasMatch(value)) {
        declared.start(_declaredCount(_pointCount, line) ?? 0);
      }
    }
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
    final prose = line.substring(_noteLabel.firstMatch(line)?.end ?? 0);
    for (final clause in prose.split(_clauseBreak)) {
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

  Map<int, int> _exampleParagraphs(
      List<RegExpMatch> paragraphs, Set<int> quoted) {
    // Keep the original paragraph ordinal for local Review explanations and
    // the original character offset for ignoring headings inside the example.
    final omitted = <int, int>{};
    int? remaining = 0;
    var sawEntry = false;
    for (var paragraph = 0; paragraph < paragraphs.length; paragraph++) {
      final match = paragraphs[paragraph];
      final line = match[0]!.trim();
      if (remaining != null && remaining > 0) {
        // A counted example owns exactly these nonempty source paragraphs.
        // Its contents cannot start, shorten or extend their enclosing span.
        omitted[match.start] = paragraph;
        remaining--;
        continue;
      }
      if (quoted.contains(match.start)) {
        if (remaining == null) {
          omitted[match.start] = paragraph;
          sawEntry = true;
        }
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

enum _SectionRole { answer, explanation, mixed }

enum _SectionContext { appendix, needsLaterKey, unnumbered, numbered }

// A declared list owns its numbered points during both layout discovery and
// field extraction. An explicit question marker or a different number ends it.
class _DeclaredPoints {
  var _remaining = 0;
  var _next = 1;

  void start(int count) {
    _remaining = count;
    _next = 1;
  }

  bool owns(String line, int? number) {
    if (_remaining == 0) return false;
    if (number == null) return true;
    if (number != _next || line.startsWith('第')) {
      _remaining = 0;
      return false;
    }
    _remaining--;
    _next++;
    return true;
  }
}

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
