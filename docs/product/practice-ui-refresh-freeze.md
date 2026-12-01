# Practice presentation refresh

## Scope and authority

This focused contract supersedes the historical UI-R1 reuse-only restriction
for Practice presentation. Primary navigation and Today behavior remain governed
by their existing contracts. This refresh changes no Application, Domain,
persistence, provider, schema, or public Practice launch contract.

## Layout and actions

- Practice uses neutral surfaces and soft cards consistent with Today, with
  equivalent light/dark presentation. Reading and fixed action areas are centered
  and limited to 640 logical pixels on wide screens.
- The header identifies the practice/preview surface and real question bank.
  Generation and deletion live in the More menu; deletion keeps its existing
  confirmation and is disabled for preview questions.
- Question type and content remain distinct. Typed content uses RichContent;
  legacy content keeps its existing renderer. Formulas and images are preserved.
- Options are selectable across the row. Selection is neutral before reveal;
  revealed correctness uses text/icons as well as semantic color.
- Subjective questions group text and photo capture under 我的作答. Fill input
  remains single-line; short-answer input remains limited to five lines.
- Before reveal, fixed actions expose 查看答案 for choice questions, or
  查看答案并自评 plus optional 呼叫 AI 助教判卷 for subjective questions.
- Revealed answer/explanation and AI feedback occupy separate sections. Typed
  answer/explanation text uses a readable 16 logical pixel base size.
- Formal sessions retain exactly 重来 / 困难 / 顺利 / 极易, grades 1 / 2 / 3 / 4.
  The rating bar wraps to two columns for narrow/large-text layouts. Preview
  reveal retains 丢弃 / 收入题库 and exposes no FSRS rating bar.
- Content scrolls independently of the action footer, including with the
  keyboard visible. No fixed N/M completion indicator is inferred from a queue
  that may requeue questions.

## Preserved behavior

Typed sidecar authority, strict corrupt-sidecar failure, typed explicit-empty
semantics, option identity, reveal/attempt sequencing and duplicate guards,
normal/focused attribution, photo capture/history, AI invocation, FSRS writes,
requeue behavior and preview persistence retain their existing owners and rules.
Empty subjective self-review produces no invented attempt. AI judging remains
user initiated; relocating controls does not introduce a provider call.

This is a presentation pass; unrelated grading/provider defects and broad
Practice architecture decoupling require separate scope.

## P1 bank practice confirmation

The bank detail all-types and type-filtered entries use immediate confirmation
for text and choice answers. Each presentation saves its input and reveal in
the active profile. Reopening the same bank and filter restores that one item
ahead of a freshly selected queue. Changed content invalidates pending input.
Each bank route owns its queue. Only the first successful confirmation consumes
the next item or appends an Again revisit. Each revisit gets a fresh presentation
identity. A generated preview in this queue keeps the discard/save actions.
It produces no pending answer or learning records.

Smart uses local choice/fill keys and explicitly requested single short-answer
text AI. Mixed uses the local keys and manual short-answer judgement. Full
self-review reveals the reference for manual judgement. Typed IDs and content
remain authoritative. Typed choice keys with multiple resolvable IDs permit
selecting the full set. Legacy fill answers containing a Markdown image or a
visual placeholder require manual judgement. The same rule applies to either
the stem or reference for text AI. Revealing a legacy subjective answer uses
the existing renderer for its images and formulas. A stored placeholder remains
visible when it is the only reference available. An absent or incomparable key,
partial verdict or AI failure requires an explicit user decision. The user may
correct either local or AI judgements before confirming. Blank or skipped items
produce no attempt, review log or scheduling update.

Next confirms final correctness and applies Good (3) for correct or Again (1)
for incorrect by default. Optional manual rating exposes all four existing
grades; the chosen grade determines scheduling and requeue. A single transaction
reads current FSRS state, appends the final AnswerAttempt, records the grade and
receipt, and removes the pending answer. The receipt retains the original
judgement. Revealing or editing alone does not affect wrong-book membership
or statistics in these entries. A selected historical wrong-book item with
no ReviewState receives its first state during confirmation. Resuming a draft
uses its original strategy for that item. Fresh items use the current setting.

A pending text-model request is bound to its submitted input. An explicit
switch to a photo keeps the text draft through cancellation or failure.
Successful photo submission replaces that draft and appends its image Attempt
in one database transaction. Its file ingestion and rating follow the existing
photo contract. Prepared sessions retain their existing grading paths.
