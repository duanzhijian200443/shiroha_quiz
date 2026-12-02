import 'dart:convert';

import '../../domain/attempt/answer_attempt.dart';
import '../../domain/training/category_key.dart';

enum PracticeMode { immediate, batch }

/// Stable identity of a formal launch. Display names of fused content and
/// the first question's bank are never substituted for its actual source.
final class PracticeOrigin {
  PracticeOrigin._(this._parts);
  final List<Object> _parts;

  factory PracticeOrigin.bank(String bank, int? filter) {
    if (!const {-1, 0, 1, 2, 3}.contains(filter ?? -1)) {
      throw const FormatException('Invalid question filter');
    }
    return PracticeOrigin._(['bank', bank, filter ?? -1]);
  }
  factory PracticeOrigin.trainingNew(String categoryKey, String contentId) {
    if (contentId.isEmpty) {
      throw const FormatException('Missing training content');
    }
    return PracticeOrigin._(
        ['trainingNew', _categoryIdentity(categoryKey), contentId]);
  }
  factory PracticeOrigin.categoryReview(String categoryKey) {
    return PracticeOrigin._(['categoryReview', _categoryIdentity(categoryKey)]);
  }
  factory PracticeOrigin.plan(String bank, String planId) {
    if (planId.isEmpty) throw const FormatException('Missing plan identity');
    return PracticeOrigin._(['plan', bank, planId]);
  }
  factory PracticeOrigin.ordinary(String bank, String pool) {
    if (!const {'mixed', 'newQuestions', 'dueReviews'}.contains(pool)) {
      throw const FormatException('Invalid practice pool');
    }
    return PracticeOrigin._(['ordinary', bank, pool]);
  }

  String get key => jsonEncode(_parts);
  bool get isBank => _parts.first == 'bank';
  int get filterType => isBank ? _parts[2] as int : -1;
  String? get sourceBank => switch (_parts.first) {
        'bank' || 'ordinary' || 'plan' => _parts[1] as String,
        _ => null,
      };

  static String _categoryIdentity(String categoryKey) {
    const codec = CategoryKeyCodec();
    return codec.encodeString(codec.decodeString(categoryKey));
  }

  AnswerAttemptSessionKind get sessionKind => _parts.first == 'plan'
      ? AnswerAttemptSessionKind.focused
      : AnswerAttemptSessionKind.normal;

  factory PracticeOrigin.parse(String key) {
    final origin = switch (jsonDecode(key)) {
      ['bank', String bank, int filter] => PracticeOrigin.bank(bank, filter),
      ['trainingNew', String category, String id] =>
        PracticeOrigin.trainingNew(category, id),
      ['categoryReview', String category] =>
        PracticeOrigin.categoryReview(category),
      ['plan', String bank, String id] => PracticeOrigin.plan(bank, id),
      ['ordinary', String bank, String pool] =>
        PracticeOrigin.ordinary(bank, pool),
      _ => throw const FormatException('Invalid practice origin'),
    };
    if (origin.key != key) {
      throw const FormatException('Noncanonical practice origin');
    }
    return origin;
  }
}
