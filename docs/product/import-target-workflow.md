# IMPORT-UX-1: import target and perfect-result workflow

## Bank identity and selection

The import surface uses **分类 → 题库**. A 分类 is the existing folder
organization backed by `bank_folders` / compatible custom folders. A 题库 is
the actual `QuestionBank` selected by `bankName`. The folder is display and
organization context; users select the bank directly before file or clipboard
parsing. `bankName` remains the current globally unique bank identity. Creating
a proposed bank with an existing name is rejected and the user selects the
existing bank instead. There is no `bankId`, registry, duplicate-name bank,
empty-bank writer, migration, or schema change.

The selector lists existing banks with their optional folder path and question
count. A new bank selection is a proposal (`bankName`, optional `folderName`)
until the first successful question commit creates it through the existing
question and `bank_folders` writer. The separate `last_import_target` setting
silently restores the next task's choice. A deleted previously existing bank
invalidates that remembered choice; it is never silently recreated. A proposed
target may survive restart before its first commit.

## Task and Review authority

Every new document task copies the selected `bankName` and `folderName` into
the existing durable ImportTask fields at dispatch. Every PDF in one independent
batch receives the same immutable snapshot. Retry, resume, Task Center, and
Review use the task fields, never the current `last_import_target` setting.
Existing banks keep their current folder mapping during import; moving a bank
belongs to the existing organization feature.

After parse, IMPORT-RD0 persists the typed document ReviewDraft and positive
revision before Review or optional auto commit. PR B does not initialize that
revision. A typed document task at `pendingReview` with revision 0 is a
lifecycle regression for this workflow. A document Review with a frozen target
shows the path read-only and confirms into that target without a second bank
name dialog. Historical tasks, photo capture, and other entries without a
frozen document target keep the compatible save-location flow.

## DOCX text-first answers and explanations

The DOCX text-first route attaches a passage to a question by its source number
or its position within that question. An answer in the question itself or in an
independent answer key can supply the standard answer. A section headed
`解析` supplies only explanations, even when it contains a result, an option
letter, or a quotation such as `答案：B`. A separate answer heading outside the
quotation can start a new answer key.

In `答案与解析` and `答案及解析`, an explicit answer label or a distinct answer
followed by an explanation marker identifies the answer. Without an answer
label, only a choice, judgment or unambiguous numeric key can precede that
marker. Thus `1. B 解析：理由` and `1. 答案：蓝色 解析：理由` supply both fields.
`1. 蓝色 解析：理由`, a narrative sentence and an unmarked `1. B` remain
explanation text for question 1. An independent answer section can supply
the ordinary text answer `蓝色`. A missing answer stays empty for Review.
Single-question structure repair must preserve these source-derived fields.
New document imports retain explanations for every question type. Historical
tasks apply their recorded retention policy to the source explanation.
For rows produced by these DOCX rules, opening or resuming Review leaves a
missing answer empty, including after a saved draft is reopened. Historical
rows keep their recorded behavior. Users can edit an answer or request
answer completion when eligible under the existing Review workflow.

## Optional perfect-result commit

`autoCommitPerfectImports` defaults to false. When enabled, only a current
document task with a frozen target, `pendingReview` / `readyForReview`, the
`typedV2` / `typed_candidate_ready` route, a positive durable ReviewDraft
revision, nonempty final items, existing final quality score 100, zero errors
and warnings, an unblocked current quality gate, no active commit lease, and a
valid typed review snapshot is eligible. Informational metadata alone does
not block eligibility or change the score algorithm.

The automatic attempt is made only for RD0's newly materialized revision 1.
If Review has already saved a later revision, its manual workflow retains
authority and auto commit is skipped.

The auto path consumes the current durable task ReviewDraft and calls the
existing `ImportCommitService.commitTyped`, typed attempt lease, persisted
revision/attempt CAS, and atomic QuestionRepository transaction. It has no
second question writer and never submits a legacy task. Ineligible or bounded
commit failures leave the task and its Review payload available for manual
Review; the existing completion behavior then decides whether to open Review
or notify. A successful auto commit completes the task and uses the existing
nonblocking notification pattern without opening Review.
## ANSWER-COMP-P0 planned per-document dispatch amendment

The future Answer Completion grouping contract is frozen by `docs/architecture/answer-completion-question-sets.md`.

For supported top-level document multi-select, target behavior becomes one source document -> one ImportTask -> one independent commit -> zero or one ImportedQuestionSet. PDF, DOCX, TXT, and Markdown dispatch independently; one task failure does not cancel siblings.

A multi-file batch may target only a bank that already exists at dispatch time. Multi-file + proposed-new bank fails before task/parser creation. The workflow must not rewrite targetKind after the first success, depend on task order, create empty-bank reservation, or treat the first task as batch owner. Single-file proposed-new behavior remains compatible.

New grouping-aware document tasks use separately versioned `document_v4` plus the strict seed envelope. Historical `document_v3` tasks keep compatibility semantics and do not gain inferred grouping.

ZIP remains one top-level task/set boundary. OCR retry keeps its current same-task/new-attempt contract; universal non-OCR same-task retry is not introduced here.

This is a P0 design freeze; current import dispatch remains unchanged until implementation.

## Local structured question packages

From data management the user chooses a local question snapshot and an existing bank. The package fixes the bank before Review. Content transfer requires explicit per-item decisions. A changed bank witness requires explicit reconfirmation on the same request. All-rejected can close an orphaned draft before selecting a different destination. See [the local snapshot contract](agent-refactor/unified-access-and-content-exchange-v1.md#s16).
