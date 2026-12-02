import '../../application/questions/question_list_query_port.dart';
import 'persisted_question_view.dart';

/// Read enough successive bank pages to fill the requested visible window.
/// Sparse searches can reach the end of the bank. Non-matching views are
/// discarded as each page is scanned.
Future<
    ({
      List<PersistedQuestionView> views,
      QuestionListCursor? next,
      int? bankCount,
    })?> readQuestionListWindow({
  required QuestionListQueryPort port,
  required String bankName,
  required String query,
  required int targetSize,
  required bool Function() isCurrent,
  QuestionListCursor? after,
}) async {
  final views = <PersistedQuestionView>[];
  final needle = query.trim().toLowerCase();
  int? bankCount;
  var cursor = after;
  do {
    final page = await port.readQuestionListPage(bankName, after: cursor);
    if (!isCurrent()) return null;
    bankCount ??= page.bankCount;
    for (final row in page.questions) {
      final view = PersistedQuestionViewAdapter.fromApplication(row);
      if (needle.isEmpty || view.searchText.toLowerCase().contains(needle)) {
        views.add(view);
      }
    }
    cursor = page.next;
  } while (cursor != null && views.length < targetSize);
  return (views: views, next: cursor, bankCount: bankCount);
}
