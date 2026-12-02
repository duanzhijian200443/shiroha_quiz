import '../../domain/content/rich_content.dart';

/// Practice interaction kind projected from the underlying row.
enum PracticeQuestionKind {
  singleChoice,
  multipleChoice,
  fillBlank,
  shortAnswer,
  unknown,
}

/// One selectable option in a practice session. Typed options carry their
/// `optionId` and rich content; legacy options carry the raw stored text that
/// the legacy render path parses exactly as before.
final class PracticeOptionView {
  const PracticeOptionView({
    required this.label,
    this.optionId,
    this.typedContent,
    this.legacyRaw,
  });

  /// Typed rows: the draft option label. Legacy rows: the A/B/C... letter.
  final String label;

  /// Non-null only for typed rows; interaction never derives it from legacy
  /// letter text.
  final String? optionId;
  final RichContent? typedContent;
  final String? legacyRaw;
}

/// Authoritative content and answer keys for one practice presentation.
abstract class PracticeQuestionContent {
  const PracticeQuestionContent({
    required this.isTyped,
    required this.kind,
    required this.typedStem,
    required this.legacyStem,
    required this.displayOptions,
    required this.typedAnswer,
    required this.legacyAnswer,
    required this.typedExplanation,
    required this.legacyRawExplanation,
    required this.legacyExplanation,
    required this.stemText,
    required this.answerText,
  });

  final bool isTyped;
  final PracticeQuestionKind kind;
  final RichContent? typedStem;
  final String legacyStem;
  final List<PracticeOptionView> displayOptions;
  final RichContent? typedAnswer;
  final String legacyAnswer;
  final RichContent? typedExplanation;
  final String? legacyRawExplanation;
  final String? legacyExplanation;
  final String stemText;
  final String answerText;

  /// Real source bank of this question, independent of the launch label.
  String get bankName;

  bool get allowsMultipleChoices;
  Set<String> get choiceKey;
  bool get canJudgeShortAnswerAsText;
  String? get comparableAnswer;
}
