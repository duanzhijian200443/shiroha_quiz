/// Paragraph positions in the original DOCX text, counting nonempty paragraphs.
/// The first position is a local heading; the end is the next source stem.
typedef DocxLocalSection = ({
  int start,
  int end,
  int owner,
  String? answer,
  String explanation,
});

enum TextQuestionKind {
  choice,
  multiChoice,
  trueFalse,
  fillBlank,
  subjective,
  unknown,
}

enum RegionHealth {
  clean,
  repairable,
  rejected,
}

class TextQuestionRegion {
  final int number;
  final String rawText;
  final String? assemblyText;
  final String? localExplanation;
  final int startOffset;
  final int endOffset;
  final String? answerText;
  final TextQuestionKind kind;
  final RegionHealth health;
  final List<String> diagnostics;

  const TextQuestionRegion({
    required this.number,
    required this.rawText,
    this.assemblyText,
    this.localExplanation,
    required this.startOffset,
    required this.endOffset,
    this.answerText,
    required this.kind,
    required this.health,
    this.diagnostics = const [],
  });

  TextQuestionRegion copyWith({
    int? number,
    String? rawText,
    String? localExplanation,
    int? startOffset,
    int? endOffset,
    String? answerText,
    TextQuestionKind? kind,
    RegionHealth? health,
    List<String>? diagnostics,
  }) {
    return TextQuestionRegion(
      number: number ?? this.number,
      rawText: rawText ?? this.rawText,
      assemblyText: assemblyText,
      localExplanation: localExplanation ?? this.localExplanation,
      startOffset: startOffset ?? this.startOffset,
      endOffset: endOffset ?? this.endOffset,
      answerText: answerText ?? this.answerText,
      kind: kind ?? this.kind,
      health: health ?? this.health,
      diagnostics: diagnostics ?? this.diagnostics,
    );
  }
}
