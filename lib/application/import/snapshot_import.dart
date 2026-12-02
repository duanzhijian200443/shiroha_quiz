import 'dart:convert';
import 'dart:typed_data';

import '../../domain/content/rich_content.dart';
import '../../domain/content/rich_content_text_projection.dart';
import '../../domain/generated_question/generated_question_contract.dart';
import '../../domain/question/question_draft_v2.dart';
import '../../domain/question/question_draft_v2_codec.dart';
import '../import_review/question_draft_v2_review_session_adapter.dart';
import '../import_review/review_session.dart';
import '../import_review/typed_review_snapshot.dart';

export '../answer_completion/document_question_set_seed.dart'
    show snapshotEntry, snapshotReason;

final class SnapshotImportException implements Exception {
  const SnapshotImportException(this.code, {this.itemIndex});
  final String code;
  final int? itemIndex;
  @override
  String toString() => 'SnapshotImportException($code)';
}

abstract interface class SnapshotImport {
  Future<List<String>> banks();
  SnapshotPreview inspect(Uint8List bytes, {String displayName = '题目快照'});
  Future<Map<int, String>> conflicts(
      SnapshotPreview preview, SnapshotTarget target);
  Future<SnapshotTarget> target(String bankName);
  Future<SnapshotReview> adopt(SnapshotPreview preview, SnapshotTarget target);
  Future<SnapshotReview> open(String taskId);
  Future<SnapshotReview> save(SnapshotReview review, List<SnapshotItem> items);
  Future<SnapshotReview> finish(SnapshotReview review);
  Future<SnapshotReview> reconfirm(
      SnapshotReview review, SnapshotTarget observed);
}

final class SnapshotPreview {
  SnapshotPreview(this.packageId, this.fingerprint, this.displayName,
      Iterable<({String itemKey, QuestionDraftV2 draft})> items)
      : items = List.unmodifiable(items);
  final String packageId, fingerprint, displayName;
  final List<({String itemKey, QuestionDraftV2 draft})> items;
  List<QuestionDraftV2> get drafts =>
      items.map((i) => i.draft).toList(growable: false);
}

final class SnapshotTarget {
  const SnapshotTarget(
      this.bankName, this.folderName, this.anchor, this.projectRelationsDigest);
  final String bankName, anchor, projectRelationsDigest;
  final String? folderName;
  String get witness =>
      jsonEncode([anchor, folderName, projectRelationsDigest]);
}

final class SnapshotItem {
  const SnapshotItem(this.key, this.snapshot, this.working, this.decision);
  final String key;
  final TypedReviewSnapshot snapshot;
  final QuestionDraftV2 working;
  final ReviewDecision decision;
  QuestionDraftV2 get original => snapshot.draft;

  factory SnapshotItem.initial(
      String key, String reviewId, QuestionDraftV2 draft) {
    const projection = RichContentTextProjection();
    final answer = draft.answer;
    final baseline = LegacyReviewBaseline(
        type: switch (draft.kind) {
          QuestionKind.singleChoice => 0,
          QuestionKind.fillBlank => 2,
          QuestionKind.shortAnswer => 3
        },
        questionNumber: null,
        content: projection.project(draft.stem),
        options: [
          for (final o in draft.options)
            '${o.label}. ${projection.project(o.content)}'
        ],
        standardAnswer: switch (answer) {
          null => '',
          ContentAnswer(:final content) => projection.project(content),
          ChoiceAnswer(:final optionIds) => draft.options
              .singleWhere((o) => o.optionId == optionIds.single)
              .label
        },
        explanation: draft.explanation == null
            ? ''
            : projection.project(draft.explanation!));
    return SnapshotItem(
        key,
        TypedReviewSnapshot(
            reviewItemId: reviewId,
            questionId: draft.questionId,
            draft: draft,
            baselineLegacy: baseline),
        draft,
        ReviewDecision.unreviewed);
  }

  SnapshotItem change({QuestionDraftV2? working, ReviewDecision? decision}) =>
      SnapshotItem(
          key,
          snapshot,
          working ?? this.working,
          working != null && working != this.working
              ? ReviewDecision.unreviewed
              : decision ?? this.decision);

  Map<String, dynamic> toMap() => {
        'itemKey': key,
        TypedReviewSnapshotCodec.mapKey:
            const TypedReviewSnapshotCodec().encode(snapshot),
        '_reviewItemId': snapshot.reviewItemId,
        'working': const QuestionDraftV2Codec().encode(working),
        'decision': decision.name
      };

  factory SnapshotItem.decode(Map raw) {
    final s = const TypedReviewSnapshotCodec()
        .decodeRequired(raw[TypedReviewSnapshotCodec.mapKey]);
    final d = const QuestionDraftV2Codec().decode(raw['working']);
    if (raw['_reviewItemId'] != s.reviewItemId ||
        !generatedSameStructure(s.draft, d)) {
      throw const SnapshotImportException('invalid_draft');
    }
    validateSnapshotDraft(s.draft);
    validateSnapshotDraft(d);
    return SnapshotItem(generatedToken(raw['itemKey']), s, d,
        ReviewDecision.values.byName(raw['decision'] as String));
  }

  String get editableJson => const JsonEncoder.withIndent('  ').convert({
        'stem': generatedContentJson(working.stem),
        'options': [
          for (final o in working.options)
            {'label': o.label, 'content': generatedContentJson(o.content)}
        ],
        'answer': switch (working.answer) {
          null => null,
          ChoiceAnswer(:final optionIds) => working.options
              .singleWhere((o) => o.optionId == optionIds.single)
              .label,
          ContentAnswer(:final content) => generatedContentJson(content)
        },
        'explanation': working.explanation == null
            ? null
            : generatedContentJson(working.explanation!)
      });

  SnapshotItem editJson(String text) {
    final m = generatedObject(
        generatedDecode(text, maxBytes: GeneratedLimits.itemBytes),
        ['stem', 'options', 'answer', 'explanation']);
    final values = generatedList(m['options'], max: 26);
    if (values.length != working.options.length) {
      throw const SnapshotImportException('invalid_options');
    }
    final options = <QuestionOption>[];
    for (var i = 0; i < values.length; i++) {
      final old = working.options[i],
          o = generatedObject(values[i], ['label', 'content']);
      if (o['label'] != old.label) {
        throw const SnapshotImportException('invalid_options');
      }
      options.add(QuestionOption(
          optionId: old.optionId,
          label: old.label,
          content: generatedContent(o['content'], nonempty: true)));
    }
    QuestionAnswer? answer;
    if (m['answer'] != null) {
      answer = working.kind == QuestionKind.singleChoice
          ? ChoiceAnswer(optionIds: [
              options.singleWhere((o) => o.label == m['answer']).optionId
            ])
          : ContentAnswer(content: generatedContent(m['answer']));
    }
    final d = QuestionDraftV2(
        questionId: working.questionId,
        kind: working.kind,
        stem: generatedContent(m['stem'], nonempty: true),
        options: options,
        answer: answer,
        explanation: m['explanation'] == null
            ? null
            : generatedContent(m['explanation']));
    validateSnapshotDraft(d);
    return change(working: d);
  }
}

void validateSnapshotDraft(QuestionDraftV2 d) {
  if (d.assetRefs.isNotEmpty ||
      d.sourceRefs.isNotEmpty ||
      d.issues.isNotEmpty ||
      d.questionNumber != null ||
      !isCanonicalUuidV4(d.questionId)) {
    throw const SnapshotImportException('invalid_draft');
  }
  generatedContent(generatedContentJson(d.stem), nonempty: true);
  if (d.kind == QuestionKind.singleChoice
      ? d.options.length < 2 || d.options.length > 26
      : d.options.isNotEmpty) {
    throw const SnapshotImportException('invalid_options');
  }
  final labels = <String>{};
  for (final o in d.options) {
    if (o.label.isEmpty ||
        !labels.add(o.label) ||
        o.sourceRef != null ||
        !isCanonicalUuidV4(o.optionId)) {
      throw const SnapshotImportException('invalid_options');
    }
    generatedContent(generatedContentJson(o.content), nonempty: true);
  }
  switch (d.answer) {
    case ChoiceAnswer(:final optionIds):
      if (d.kind != QuestionKind.singleChoice ||
          optionIds.length != 1 ||
          !d.options.any((o) => o.optionId == optionIds.single)) {
        throw const SnapshotImportException('invalid_answer');
      }
    case ContentAnswer(:final content):
      if (d.kind == QuestionKind.singleChoice) {
        throw const SnapshotImportException('invalid_answer');
      }
      generatedContent(generatedContentJson(content));
    case null:
      break;
  }
  if (d.explanation != null) {
    generatedContent(generatedContentJson(d.explanation!));
  }
}

final class SnapshotReview {
  SnapshotReview(
      {required this.taskId,
      required this.bankName,
      required this.revision,
      required this.state,
      required this.itemCount,
      this.attemptToken = '',
      this.traceId = '',
      Iterable<SnapshotItem> items = const [],
      Map<String, String> mapping = const {},
      this.setId})
      : items = List.unmodifiable(items),
        mapping = Map.unmodifiable(mapping);
  final String taskId, bankName, state, attemptToken, traceId;
  final int revision, itemCount;
  final String? setId;
  final List<SnapshotItem> items;
  final Map<String, String> mapping;
  int get acceptedCount => mapping.length;

  List<QuestionDraftV2> acceptedDrafts() {
    var session = const QuestionDraftV2ReviewSessionAdapter().openSession(
        sessionId: taskId,
        taskId: taskId,
        attemptToken: attemptToken,
        attemptNumber: 1,
        items: [
          for (final i in items)
            (itemId: i.snapshot.reviewItemId, draft: i.original)
        ]);
    for (final i in items) {
      if (i.decision != ReviewDecision.accepted &&
          i.decision != ReviewDecision.rejected) {
        throw const SnapshotImportException('review_incomplete');
      }
      final w = i.working, id = i.snapshot.reviewItemId;
      if (w != i.original) {
        session = session.edit(
            itemId: id,
            expectedRevision: session.revision,
            edit: ReviewEdit(
                stem: ReviewFieldEdit.replace(w.stem),
                options: ReviewFieldEdit.replace(w.options),
                answer: w.answer == null
                    ? const ReviewFieldEdit<QuestionAnswer?>.clear()
                    : ReviewFieldEdit<QuestionAnswer?>.replace(w.answer),
                explanation: w.explanation == null
                    ? const ReviewFieldEdit<RichContent?>.clear()
                    : ReviewFieldEdit<RichContent?>.replace(w.explanation)));
      }
      session = session.decide(
          itemId: id, decision: i.decision, expectedRevision: session.revision);
    }
    final result = session.complete(
        expectedRevision: session.revision,
        assessment: ReviewCompletionAssessment(
            sessionId: session.sessionId,
            assessedRevision: session.revision,
            items: [
              for (final i in session.items)
                ReviewItemCompletionAssessment(
                    itemId: i.itemId, decision: i.decision, issueCount: 0)
            ]));
    return [
      for (final i in result.result.items)
        if (i.decision == ReviewDecision.accepted) i.finalDraft!
    ];
  }
}
