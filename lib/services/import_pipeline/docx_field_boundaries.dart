const _quotes = {'“': '”', '‘': '’', '「': '」', '『': '』', '"': '"'};
final _pairedParagraphMarks = RegExp('[“”‘’「」『』]');

/// Source offsets of paragraphs that begin inside a matched pair of quotes.
/// The opening paragraph can still carry a real number or field label.
Set<int> quotedDocxParagraphStarts(List<RegExpMatch> paragraphs) {
  final pending = <({String close, int paragraph})>[];
  final changes = List<int>.filled(paragraphs.length + 1, 0);
  for (var i = 0; i < paragraphs.length; i++) {
    for (final mark in _pairedParagraphMarks.allMatches(paragraphs[i][0]!)) {
      final character = mark[0]!;
      if (pending.isNotEmpty && pending.last.close == character) {
        final opened = pending.removeLast().paragraph;
        if (opened < i) {
          changes[opened + 1]++;
          changes[i + 1]--;
        }
      } else if (_quotes[character] case final close?) {
        pending.add((close: close, paragraph: i));
      }
    }
  }
  final quoted = <int>{};
  var depth = 0;
  for (var i = 0; i < paragraphs.length; i++) {
    depth += changes[i];
    if (depth > 0) quoted.add(paragraphs[i].start);
  }
  return quoted;
}

/// Field labels quoted by the source are text, even when preceded by a field
/// separator. Keep the original offsets for callers extracting the two fields.
Iterable<RegExpMatch> unquotedDocxFields(String text, RegExp labels) sync* {
  final closing = <String>[];
  var offset = 0;
  for (final match in labels.allMatches(text)) {
    for (; offset < match.start; offset++) {
      final character = text[offset];
      if (closing.isNotEmpty && character == closing.last) {
        closing.removeLast();
      } else if (_quotes[character] case final end?) {
        closing.add(end);
      }
    }
    if (closing.isEmpty) yield match;
  }
}
