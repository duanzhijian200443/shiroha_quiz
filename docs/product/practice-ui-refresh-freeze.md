# Practice presentation refresh

## Scope and authority

This focused contract supersedes the historical UI-R1 reuse-only restriction
for Practice presentation. Primary navigation and Today behavior remain governed
by their existing contracts. The formal-round sections below govern the
saved mode, launch identity, answer card and settlement behavior.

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

### Explicit variant previews

Both practice surfaces request a variant through the injected Application
preview service. The composition root supplies a compatibility adapter over
the existing `LLMService.generateVariantQuestion`; its prompt, model routing,
preview ID rules and automatic review-triggered generation remain unchanged.
The existing typed-aware interaction projection supplies the seed, including
explicit-empty content without V1 fallback. Application rejects null/non-preview
results and binds each accepted preview to the source question's actual bank,
independent of the launch label or the generator's returned bank.

Opening a page, opening the answer card and changing position do not generate
variants. Only the explicit More action starts one request; another request is
blocked while it is pending. Missing dependencies, failed generation and
rejected results leave the practice list unchanged. A result arriving after the
page closes is ignored, including an accepted route exit while its reverse
transition still keeps the page mounted. Neither successful nor failed late
results may publish feedback or change the queue. Cancelling an exit keeps the
page active and preserves normal result handling. The legacy immediate surface
may append a successful preview to its in-memory queue. The formal immediate
mode in `BatchPracticePage`
opens a separate preview route and retains its saved item list. The existing
mode-specific action availability is unchanged. Generation and discard do not
write questions, attempts, review logs or scheduling; only explicit 收入题库
uses the existing preview-save command.

Offline adapter/scope tests establish this wiring and interaction boundary.
They do not establish real-provider routing or generation quality.

## Formal practice and the global preference

In 我的 → 设置与数据 → 练习设置, the user chooses 即时答题 or 集中答题,
the judging strategy and optional manual grading. Immediate mode, Smart
judging and automatic grading are the defaults. A new round captures these
preferences. Reopening an unfinished round restores its saved mode, current
position, settings, answers and decisions even after the global preference changes.

Bank all-types, type-specific practice and the wrong book use the bank and
filter as the launch identity. Today's new questions use the category and
training content ID, category reviews use the category, and plan practice
uses the bank and adopted plan ID. Legacy ordinary pools retain their bank
and pool identity. A launch resumes only a round of its own origin.
Both modes use the ordered, typed-aware selection made by their launcher.
Daily quotas, category eligibility and the plan target remain with that
launcher. Concentrated practice imposes no additional question limit.

The upper-right answer card shows the current position and each
presentation's progress. Changing position saves any pending input first.
A failed save keeps the editor and its input at the current position.
Question previews and mock exams retain their own interaction and scoring.

## Immediate confirmation

Each position saves its input and reveal independently. The user can return
to a confirmed position to read it. Its presentation ID identifies one
settlement. Choosing Again appends a new presentation with its own identity
in the same transaction as confirmation. Changes to an unconfirmed source
invalidate that position.

Smart uses local choice/fill keys and explicitly requested single short-answer
text AI. Mixed uses the local keys and manual short-answer judgement. Full
self-review reveals the reference for manual judgement. Typed IDs and content
remain authoritative. Typed choice keys with multiple resolvable IDs permit
selecting the full set. Legacy fill answers containing a Markdown image or a
visual placeholder require manual judgement. The same rule applies to either
the stem or reference for text AI. Revealing a legacy subjective answer uses
the existing renderer for its images and formulas. A stored placeholder remains
visible when it is the only reference available. An absent or incomparable key,
partial verdict or AI failure requires an explicit user decision. After reveal,
Smart offers text AI for an eligible text answer with no final decision only
when its stored verdict is `none` or `failed`. For a partial text verdict or
an uncertain photo, the user decides correctness before confirming and
continuing. The user may correct either local or AI judgements before
confirming. Blank or skipped items produce no attempt, review log or
scheduling update.

Next confirms final correctness and applies Good (3) for correct or Again (1)
for incorrect by default. Optional manual rating exposes all four existing
grades; the chosen grade determines scheduling and requeue. A single transaction
reads current FSRS state, appends the final AnswerAttempt, records the grade and
receipt, and marks the presentation settled. The receipt retains the original
judgement. Revealing or editing alone does not affect wrong-book membership
or statistics in these entries. A selected historical wrong-book item with
no ReviewState receives its first state during confirmation. Resuming a draft
uses its saved strategy.

A pending text-model request is bound to its submitted input. An explicit
switch to a photo keeps the text draft through cancellation or failure.
Successful photo submission replaces that draft and appends its image Attempt
in one database transaction. Its file ingestion and rating follow the existing
photo contract. Choice and fill answers use local judgement or self-review.

<a id="fixed-list-bank-practice"></a>

## Concentrated practice

One saved concentrated session per launch origin holds the selected order,
current position, strategy, rating
preference and each answer. The answer card shows entered/blank and current
position and permits free navigation. Reference answers, explanations and
correctness become visible only after explicit submission. The submission dialog
counts answered, blank and invalid positions after pending input is saved. Users
can return to the first valid blank or submit with blanks. Submission freezes
the answers. Reopening a session restores its phase and position. Starting a
new round explicitly replaces a completed session. Profile’s explicit global
question-data purge clears sessions and answers in its guarded transaction.

Bank detail lists its unfinished concentrated rounds above the practice launch
controls, in filter order. An answering round shows saved answers among valid
positions; persisted invalid positions are counted separately. A review round
shows how many valid answered positions still need a final decision or required
manual grade. A round ready for confirmation remains available until settlement.
The summary reads stored session metadata and aggregate item counts only.

Selecting a round verifies its ID, bank, filter and unfinished phase together,
then resumes its latest position, answers, settings and judging state. A
completed, replaced or removed round returns to a refreshed bank detail.
Entering the detail, returning from practice and resuming the app refresh the
list. Only the latest query for the displayed bank supplies its entries.

When saving an edit encounters a newer session revision or an unavailable
source question, the screen keeps its latest local input, including a cleared
answer or changed selections. The user can select and copy this input and
compare it with the saved answer for the original item. Reapplying a draft
requires an explicit action against the displayed revision of the same
answering round, item and source fingerprint. A further conflict requires a
new comparison. Submitted, replaced, removed and invalid items cannot receive
the draft. Comparing progress never starts a round, sends answers or settles
learning records. Other save failures allow a normal retry. A draft displayed
as unsaved is held on screen until discarded, saved or the process ends.

Content and local keys use the same typed/legacy authority as immediate
practice. When a source question changes or disappears, its position retains the entered
answer and shows the item as unavailable. Settlement skips that item.
Changes to the source after confirmation preserve the completion count.
Blank positions also receive no grade. Smart and Mixed judge eligible choice
and fill locally. In Mixed, the user judges short answers. In Full self-review,
the user judges all answers. A missing key, partial judgement or model
failure needs a human decision. The review card distinguishes partial feedback
from the binary final decision. With manual rating enabled, the card marks answered
items still missing a grade and links to the first outstanding decision or grade.
The user can correct any judgement until
confirmation. Full self-review and Mixed work without a configured model.

Smart text judgement is explicit. Only eligible frozen short answers enter a
request. Each request is bounded by input and output budgets and matches results
by stable item identity. Completed items, including partial feedback, survive
interruption. An explicit retry may submit unresolved items with a new request
identity. Late results cannot overwrite a human decision or a newer request.
A frozen answer exceeding the current single-request budget goes directly to
self-review. Opening an older session applies the same budget to pending and
failed items before offering a retry. An uncertain or failed item is available for self-review. Opening or resuming
the page does not send any answers.

One confirmation settles all valid, answered items in a SQLite transaction.
The shared per-item settlement writes the final Attempt, FSRS state, ReviewLog
and original-verdict receipt. Default grades are Good for correct and Again for
incorrect. With manual rating enabled, each eligible item needs an explicit
four-level grade. The completion flag commits with the records so a retry can
recognize success after interruption. Again changes future scheduling. The
submitted list stays fixed. Both modes retain the original StudyActivity
scene and context. Settled plan attempts carry focused attribution. Other
formal practice carries normal attribution. Opening a round, navigating,
changing settings and resuming never request model judgement.

### Results and read-only recap

The completion page counts correct, incorrect, unanswered and invalid positions
from the saved round. A position invalidated before settlement counts as invalid
even if it contains an answer. The final binary decision classifies settled
answers, including human corrections to local or AI feedback.

The answer card preserves the round's numbering. Filtering for incorrect answers
and moving between positions change only the recap screen. Each item shows its
saved response, final outcome, original verdict and feedback when present. The
current source supplies the stem, options, reference and explanation only when
its typed/legacy content fingerprint matches the saved item. A modified, deleted
or unreadable source gets an explicit notice. Typed choice IDs can be shown as
saved identifiers when their original labels cannot be verified.

Recap reads are bound to the completed session ID. Replacing or clearing the
saved round makes that recap unavailable. Opening, filtering, navigating,
returning and reopening use local reads and create no model requests, learning
records, scheduling changes or settlement receipts. Starting the next round
remains an explicit action on the completion page.
