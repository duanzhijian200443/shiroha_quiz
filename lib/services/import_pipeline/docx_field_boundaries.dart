/// Field labels quoted by the source are text, even when preceded by a field
/// separator. Keep the original offsets for callers extracting the two fields.
Iterable<RegExpMatch> unquotedDocxFields(String text, RegExp labels) sync* {
  const quotes = {'“': '”', '‘': '’', '「': '」', '『': '』', '"': '"'};
  final closing = <String>[];
  var offset = 0;
  for (final match in labels.allMatches(text)) {
    for (; offset < match.start; offset++) {
      final character = text[offset];
      if (closing.isNotEmpty && character == closing.last) {
        closing.removeLast();
      } else if (quotes[character] case final end?) {
        closing.add(end);
      }
    }
    if (closing.isEmpty) yield match;
  }
}
