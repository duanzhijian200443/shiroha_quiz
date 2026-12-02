import 'question_presentation_read.dart';

/// Keyset for the descending list order. The row key disambiguates
/// historical legacy rows with missing storage IDs.
typedef QuestionListCursor = ({int sortTime, String storageId, int rowKey});

class QuestionListPage {
  const QuestionListPage(this.questions, {this.next, this.bankCount});

  static const size = 50;
  final List<QuestionPresentationRead> questions;
  final QuestionListCursor? next;

  /// Full membership count in the same SQLite snapshot as the first page.
  final int? bankCount;
}

/// Application query capability for the question-list surface.
///
/// This seam intentionally exposes no folder query or mutation capability.
abstract interface class QuestionListQueryPort {
  Future<QuestionListPage> readQuestionListPage(
    String bankName, {
    QuestionListCursor? after,
  });

  Future<List<QuestionPresentationRead>> listQuestionsForBank(
    String bankName,
  );
}
