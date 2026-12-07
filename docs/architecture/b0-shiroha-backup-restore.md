# B0 `.shiroha` Backup / Restore — Focused Canonical Contract v0

Status: **Canonical B0 authority — B0 v0 CLOSED / FROZEN**.

This document freezes the B0 v0 package, export, restore, rollback, version
compatibility, exclusion/scrub, observability, and acceptance contract for the
`.shiroha` backup/restore capability.

Implementation status amendment: B0-P0 froze this contract as docs-only. The
serial implementation stages B0-D0 (package/manifest core), B0-E0 (export),
B0-I0 (whole restore + durable journal + crash recovery + rollback), B0-U0
(minimal backup/restore UI), B0-V0 (focused acceptance), and B0-CL (canonical
closure) are COMPLETE. B0 itself added no migration or dependency changes. At
that closure point the runtime schema was v23 because the additive
AnswerAttempt migration followed the original B0-P0 v22 freeze.

### Global practice rounds, schema v40

B0 v2 includes the global mode (`practice_mode_v1`), existing judging and
manual-rating settings, and each round's original mode, launch origin,
attribution, ordered presentations, cursor and phase. The v39→v40 migration
preserves old bank/filter concentrated rounds and pending immediate answers
as separate resumable rounds, including original item identities. The
migration does not replay learning facts. There is no concentrated-mode
limit on positions.

Validation checks the source identity, question ordering, cursor, mode and
phase-specific item state. An immediate round can contain confirmed
presentations alongside unanswered ones. Each confirmed answer must match
its original Attempt and grading receipt, including attribution. Repeated
question IDs in an immediate round have distinct presentation IDs. A skipped
position creates no Attempt. An explicitly submitted photo can precede its
grading receipt. Concentrated rounds retain the frozen answers, pending
judgements and atomic settlement contract.

### Local question snapshot import, schema v39

The profile database adds `snapshot_receipts` for the original local
import task and its accepted storage IDs. Its unique package/target identity
is independent of the current target witness. Receipt recovery survives local
terminal task cleanup. Ordinary restarts retain the pending ImportTask and its
typed ReviewDraft until local settlement.

Portable export scrubs all snapshot receipts and import tasks from the
candidate database. Restore validates the v39 schema and requires both tables
to be empty before installation. Confirmed Questions, sidecars, review states,
and ordered ImportedQuestionSet members retain their existing B0 inclusion.
Raw rollback retains the local receipts and task rows captured before restore.
Supported pre-v39 snapshots migrate in staging with an empty receipt table.
The B0 container version remains 2.

### Batch practice sessions, schema v38

The sanitized profile database includes `batch_practice_sessions` and
`batch_practice_items`. A session retains its bank and filter, ordered
question references, cursor, revision, chosen strategy, rating setting and
phase. Each item retains its original question fingerprint, saved answer,
judgement progress and user decision. The same payload column becomes the
submitted snapshot when the session enters review. Stable item IDs identify
formal learning confirmations through the existing Attempt and receipt tables.
Question references are soft so that removal or modification of a question
preserves the rest of the session and the user's saved input.

Portable validation checks the fixed order and cursor, decodes each answer
against its modality, and checks judging state against the session phase and
strategy. Every settled item must match its formal Attempt and confirmation.
Deleting a source question preserves the Attempt and receipt. Explicit cleanup
of all Attempts also removes their receipts and completed sessions. An in-flight AI request
retains its internal UUID for matching replies.
Recovery waits for an explicit retry or user judgement. Provider credentials,
raw request/response envelopes and live callbacks stay outside the snapshot.

The archive stays at package version 2, with existing version 1 reading rules.
Valid v37 databases migrate in staging with empty batch tables and preserve
the immediate draft, receipts and learning history. Earlier supported databases
follow the same ordered DatabaseHelper migration chain. Portable checks complete
before the live profile is replaced. Raw rollback uses the existing B0 policy.

### Bank practice confirmation, schema v37

The profile database includes one editable `practice_pending` row per bank
and type filter and an immutable `practice_confirmations` receipt per confirmed
presentation. The receipt links to the retained Attempt and records original
judgement, bounded feedback and applied grade. Include both tables and
`practice_preferences_v1` in the sanitized database. The receipt retains the original verdict and any validated provider feedback. Provider request
bodies, credentials and live callbacks are excluded. V36 and earlier staged
databases migrate through DatabaseHelper with empty new tables. Package
versions are unchanged. The pending question is revalidated after restore.
Question deletion cascades pending input; receipts follow Attempt retention.
When validating a portable backup before swap, use the live preference and
answer decoders to check the saved strategy, manual-rating flag and payload
for its declared modality. Opening practice rebuilds the remaining queue.

### Statistics authorization at schema v36

Schema v36 introduced the statistics authorization amendment in package format v2. The exact
four-category authorization CHECK and transactional v35→v36 migration are owned
by external boundary §16. Valid old packages upgrade in the staged database;
unknown constraints/data and residual active or revoked authorization still
reject before live replacement. Export does not mutate live policy.

Portable snapshots retain Proposal/Origin history (payload 1 and 2), questions,
Review, Receipt and original mappings. They validate and scrub
`external_access_preferences` plus the four original authorization tables,
including studyStatistics. Raw rollback preserves original local rows and
preferences. Neither path restores runtime admission, Contexts, approval or
credentials. No device-selection record or Windows-global-host barrier is added
by this foundation. Future Link/handoff/exchange remains the separate design
below; installed candidate data is not downgraded or cleared.

<a id="unified-access-successor"></a>
### Unified access and content exchange successor (design only)

The [unified access target](../product/agent-refactor/unified-access-and-content-exchange-v1.md#s07)
defines future Link/handoff and exchange boundaries; this amendment implements
no migration, new B0 codec or runtime maintenance barrier. Existing restore,
rollback and original-owner settlement continue unchanged.

Independent LinkStateStore, SlotOwnershipRecord, retained legacy source records,
format-upgrade journals, retirement intents/fences, pairing secrets, tunnel keys,
RemoteBinding/ExchangePermit runtime authority, temporary URLs/bytes and network
in-flight state are excluded from portable `.shiroha` content. Link does not
read Windows SQLite; Android routing must not depend on unrelated Windows B0.
Restore/reinstall of the actual target still invalidates old Context and runtime
authorization. Existing machine-local restore/rollback state is not permission
to overwrite Link's independent fence or resurrect an old host. Acquisition
must recheck current slot ownership and persistent retirement intent/fences even
after restoring an old App database or configuration. Normal initialization does
not manufacture a legacy handoff. Already CLAIMED Link ownership and dirty state
remain with their original owner through compatibility reading; neither B0 nor
format upgrade is settlement. See target design §§7.2–7.4. This design amendment
does not add a runtime scrub, database migration or recovery implementation.

Formally imported Questions and LibraryFiles follow their existing INCLUDE
rules. Pending import/Review content follows its real owner's existing B0
policy; it does not acquire GeneratedQuestion Proposal inclusion by analogy.
Local snapshot receipts and transfer control records are local recovery state:
portable B0 excludes them by default, while raw rollback retains the original
local records. Portable provenance would need a separately defined safe history
projection, not export of active tasks/permissions. Restore never automatically
resumes transfer, restores a Permit or grants a new actor access to old results.
The source adapter, minimal schema and precise scrub/rollback validation must
be delivered together if exchange persistence is implemented.

### Current-state amendment: AnswerAttempt schema v26

This amendment raised the runtime to v26; the current runtime is v40 as stated
below. Staged v25 databases rebuild `answer_attempts` inside
DatabaseHelper's upgrade transaction, preserving all rows and both indexes;
only the modality CHECK gains `image`. Image payload v1 uses `source_file_id`
as a soft LibraryFile evidence reference. Transcription is optional, and
correctness remains exclusively on AnswerAttempt. Missing/cleaned evidence does
not invalidate a backup or delete history. Retained images use the existing
LibraryFile byte inventory. Package versions/layout, credential scrubbing and
restore/rollback authority are unchanged. The v24 amendment below records the
prior schema boundary.

### Current-state amendment: Answer Completion schema v28

ANSWER-COMP-D1 implemented the frozen Answer Completion relation as the
additive v28 schema; **the current runtime is v40**. `imported_question_sets` /
`imported_question_set_items` — with their constraints, bank lookup index and
required relationship triggers — are durable INCLUDE state, protected by the
existing strict schema validator and by B0 portable-data relationship
validation (§3, §9). Historical questions stay ungrouped, provenance
(`source_file_id`) remains soft evidence, and `import_tasks` /
`parsed_artifacts` scrubbing is unchanged. No package-version change and no
credential behavior change are involved.

### Current-state amendment: home training schema v29

P1c implements v29 `training_contents`, `training_content_members` and
`training_category_preferences`, plus the independent
`app_settings.current_training_category` key. These are durable INCLUDE state:
weights, positions, binding status/reason, visual preference and current-content
reference are retained exactly. Package versions/layout and all existing SCRUB
rules remain unchanged. DatabaseHelper owns the additive upgrade and one-time
old-current-bank seed; restore migrates only the staged database.

Export and pre-swap staged validation share the strict v29 shape and portable
data validators. They require canonical CategoryKey strings, non-empty unique
members, 0..100 weights totaling 100 with a positive member, and valid-binding
real-bank existence/ordinary eligibility/exact Category. Invalidated bindings
may retain missing, moved or ineligible banks. A preference must reference an
existing same-Category content, which may be unavailable; the global Category
only needs valid encoding and may no longer be displayable. Validation never
repairs configuration or persists runtime fallback.

### Current-state amendment: StudyActivity schema v30

P4b raises the runtime to v30. StudyActivity sessions and segments are durable
INCLUDE facts; package version remains 2, and existing credential/import-task
SCRUB rules remain unchanged. Session context is soft historical reference,
not an existence requirement. Only the four enabled scenes are stored; shared
schema/Domain validation enforces the lifecycle/reason/null matrix, canonical
nullable CategoryKey, valid local dates, nonnegative integer duration and segment
sequence uniqueness. Segment-to-session is the only Activity foreign key.
Checkpoint and segment sequences are independent; duration is not inferred from
UTC boundaries, and cross-segment UTC chronology is not required.

Export validates Activity before closing active/paused sessions only in the
snapshot copy as interrupted/snapshotInterrupted at their last successful
checkpoint. Revision advances once, checkpoint sequence and segments stay
unchanged; live state is untouched. Portable validation rejects remaining
active/paused sessions and malformed Activity before restore swap. Rollback
baselines may retain live active/paused rows. Migration is confined to staged
copies and creates empty Activity for older schemas, with no duration backfill
or owner/queue reconstruction. Startup recovery is a separate gated live writer
using processInterrupted, never a query side effect. P4b has since passed its
independent acceptance and merged; Practice/MockExam production Activity wiring is
still a later package. ImportTask event timestamps are now implemented in runtime
v31 under `docs/product/home-training-v3.md`; ImportTask remains scrubbed.

### Current-state amendment: ImportTask schema v31

B1 adds only nullable INTEGER UTC-second `attempt_started_at`, `parsed_at`, and
`failed_at` columns to `import_tasks`, preserving old columns/status/attempt
identity and all historical rows without guessed event times. This amendment
raised runtime to v31; AR-R5A now adds v32. Package version remains 2. DatabaseHelper's staged migration chain remains the
only schema upgrade authority; portable candidates must also pass the shared
v31 schema validator. ImportTask remains entirely SCRUB state, including all
new event fields. Snapshot export does not mutate live tasks. The prior v30 paragraph records P4b delivery; P4b has since passed independent
acceptance and merged. B1 fixed-head CI and independent T3 verification passed and
PR #227 merged; no TaskCenter UI or production composition is claimed.

### Current-state amendment: external historical Origin schema v34

P2 adds a bounded, tagged historical Origin format under
[GeneratedQuestion section 10](../product/agent-refactor/generated-question-proposals.md#10-p2-external-historical-origin-and-v34-compatibility).
Proposal/Origin stays INCLUDE; v33 Profile/Grant policy stays SCRUB; credentials
and runtime Context remain EXCLUDED. External history has soft Profile references
and remains readable after scrub/revoke or without any current Profile. It grants
no external access, pairing, runtime Enablement or local approval authority.

That historical amendment introduced v34. Old legitimate v32/v33 packages upgrade in staging through
DatabaseHelper's existing transaction and physical-schema authorities, preserving
items, review, terminal receipts/mappings and Questions/sidecars. Malformed Origin
rejects live open, export or staged admission before live replacement. Existing
raw rollback retains original live policy and historical Origin. Package stays
v2; container/layout and secure credential store behavior are unchanged.

### Current-state amendment: external STAGE at unchanged v34

P3 is accepted through merged PR #250. P4's unpublished READ foundation shares
its runtime admission; composition closes that admission and drains pending
operations before live replacement, clearing all process-local target/cursor/
Context references. Successful Restore or raw rollback cannot recreate those
references or runtime enablement. Target READ metadata adds no portable state;
Profile/Grant SCRUB and credentials/Context EXCLUDED remain unchanged, at schema
v34 and package v2. External Context rules are owned by external-agent-boundary §3.

P4 is accepted in merged PR #251. P5's accepted unpublished Question READ (merged PR #253) keeps
QuestionRefs/search cursors in that same process-local Registry; close/drain and
Restore invalidation apply to all dependent references. They and bounded query
state remain EXCLUDED, with no schema/package or Question-writer change. Real
synthetic Restore/raw rollback verifies learning-data retention and no reference
or runtime reauthorization; the governing semantics remain in the external contract.

P6's unpublished File READ candidate retains file selections, approved generation
snapshots, PassageRefs and continuation cursors in the same process-local Registry.
Existing admission close/drain before Restore/raw rollback invalidates all of them;
they remain EXCLUDED. Derived RAG Index rows retain their existing exclusion and
raw-rollback rules. P6 changes no B0 behavior, package v2 or SQLite v34 format.

P3's unpublished external STAGE Application/Data candidate reuses v34 with no
new table, Stage Receipt, migration or B0 package change. The owning Proposal
transaction publishes trusted historical Origin and retains the existing local
data owner. Proposal/Origin remains INCLUDE, current Profile/Grant SCRUB, and
credential/Context EXCLUDED. Actual generated external publication is covered by
portable restore and fault-injected raw rollback tests. Restored history alone
cannot bind/authenticate a client or recover a scrubbed Grant; composition must
invalidate runtime services before live replacement, as with existing local
generated-review sessions. Narrow reconciliation requires fresh authentication,
App binding and current durable authorization. See GeneratedQuestion §11.

### Historical amendment: external authorization schema v33

P1, accepted in merged PR #248, raised runtime to v33 through the
existing DatabaseHelper chain. The non-secret Profile/Grant physical contract is
owned by [external-agent-boundary](../product/agent-refactor/external-agent-boundary.md#non-secret-authorization-storage-p1).
`external_client_profiles`, `external_grants`, `external_grant_scopes` and
`external_grant_egress` are **SCRUB** state: validate schema/typed data first, then
delete all rows (including revoked metadata) from the export copy, child-first.
The live database remains unchanged. No secure credential store is accessed;
these tables hold no credentials, pairing secrets, handles or runtime Enablement.

Portable admission requires all four tables to be empty after staged upgrade.
A checksummed package containing active or revoked authorization metadata is
rejected before live swap; Restore does not automatically repair/sanitize it.
Older valid packages migrate to empty v33 authorization tables using the same
upgrade authority. Raw rollback snapshots retain and validate the original local
Profile/Grant data. This distinction preserves existing rollback behavior.
Historical generated Proposal Profile ids stay soft references; missing Profiles
do not invalidate retained Proposal/Question data. Package version/layout remain
v2, and no external Origin codec or durable Receipt integration is added here.

### Historical amendment: AR-R5A generated Proposal schema v32

AR-R5A is accepted through merged PR #244, governed by
`../product/agent-refactor/generated-question-proposals.md`. Its five generated
Proposal tables are durable INCLUDE data: immutable originals/resolved soft
evidence/origin metadata, working copies, decisions/revisions/targets, terminal
status, receipts and historical item-to-Question mappings. Strict shape and
cross-row codec/data validation runs at export and staged admission even when
the runtime contribution is removed. Schema upgrades happen only through the
shared DatabaseHelper staged chain before swap; old v31 packages remain accepted.

Historical source, client-profile, target and Question references are soft and
do not require current existence for portable decode. Restore does not restore
local confirmation or external authority. Any future approval revalidates current
local authorization, target, review revision/selection, evidence and duplicates.
Corrupt payload/shape/receipt relationships reject before live replacement.
Package remains v2 (v1 reader retained); container/layout/checksums, global FK
checks, earlier data invariants, credential exclusion, SCRUB rules and durable
restore/rollback journal are unchanged. No active grant, handle, pairing secret,
provider response or credential is introduced.

AR-R5B-P0 retains the non-secret `generated_proposal_local_owner` UUID through
existing `app_settings` INCLUDE behavior (appearance `app_theme` and versioned `app_appearance` remain scrubbed).
The generated-question contract owns initialization and fail-closed checks:
missing identity with retained Proposals, malformed identity or inconsistent
Proposal owners stop first-party session entry without repair or data adoption.
Restore preserves ownership data only. Old generated-review factories, sessions
and target-confirmation Contexts are invalidated during production recomposition
before COMMITTED publication; maintenance prevents their use during swap.
New first-party access reloads the restored identity and requires fresh explicit
target confirmation for commands. Restore never approves a Proposal or restores
a running session/confirmation. Package v2, v32 schema, portable validators and
credential SCRUB rules remain unchanged.

### ContentAsset lifecycle successor (docs-only)

`dm-p0-content-asset-lifecycle.md` distinguishes runtime retention from the
B0 package-required ContentAsset set. B0 scrubs current ParsedArtifact and
revision-head rows and excludes derived sidecars, so an Artifact-only asset can
be live at runtime without entering the package. B0 includes structurally
reachable assets required by packaged QuestionDraftV2 payloads; restore must
validate and restore those bytes. Export uses fail-fast maintenance admission:
an active mutation yields a fixed busy failure before snapshot work begins, and
an admitted export blocks new mutations, so a destructive ContentAsset pass
cannot overlap package construction. B0G is implemented, and the successor
document records its acceptance evidence.

Restore commit is a separate journaled ContentAsset recovery writer. It copies
validated staged manifest assets into the live managed root under B0 exclusive
authority and mutation quiescence, with rollback/recovery and post-swap
verification. It does not use the ordinary OCR candidate ownership protocol.

**B0 asset-set closure:**
`BackupSnapshotRepository._readReferencedContentAssetIdentities` no longer
skips an uninterpretable sidecar. An unsupported `QuestionDraftV2` schema, a
corrupt payload, or a payload the codec structurally rejects fails the export
before package publication, and a declared inventory that does not cover the
reachable images does the same. Fail-fast export admission and this validation
closure are both implemented; the successor document records the evidence.
Export, restore preview and recovery inspection read sidecars in bounded pages
from their respective private database copies, resuming after the last
`question_id`. They return the set of distinct `(sourceId, localAssetId)`
pairs only after every sidecar passes validation.

Export skips the content asset inventory when this set is empty. Otherwise
it matches the source ID and local asset ID before reading image bytes. Each
selected image must be a regular file under plain managed directories. Export
records its size and SHA-256, reopens it for copying and verifies the staged
file against that record before publication. The snapshot's registered
LibraryFile originals are copied independently of these Question references.

### Historical amendment: AI Config schema v24

At that amendment's closure, runtime and current-runtime backup fixtures used
schema **v24**; the current runtime is v40 as stated above.
The four additive AI configuration tables (`ai_providers`, `ai_models`,
`ai_model_capability_claims`, `ai_capability_bindings`) are authoritative
INCLUDE state. None has a credential column. Legacy `ai_engines.api_key` and
`ai_profiles` credential columns remain scrubbed. A v23 package is migrated
only by DatabaseHelper against the staged DB; restore never reads or mutates
the secure credential store. Older references to v23 below are historical
stage context unless a compatibility fixture is explicitly discussed.

### Current-state amendment: Rich content asset package v2

B0 package version **1 remains frozen and readable** with exactly the original
library-only layout. The bounded P2-B1T2 production activation adds package
version **2** as an additive strict DTO extension. Version 2 preserves every
version 1 field and adds the optional `contentAssets[]` manifest inventory plus
the matching `files/content_assets/<sourceId>/<localAssetId>` archive entries.
Version 2 is required whenever referenced durable `ImageNode` bytes are
present; version 1 manifests must not contain `contentAssets`.

The package reader remains backward-compatible with version 1. Unknown package
versions and unknown manifest fields remain fail-closed. No database schema or
typed-sidecar migration is introduced by this amendment.

### Current-state amendment: DM-D3A

- At DM-D3A closure, runtime and backup fixtures used schema **v23**.
- `answer_attempts` is included in the portable snapshot as append-only
  AnswerAttempt history.
- The existing `backup_acceptance_test.dart` export/restore roundtrip is the
  acceptance evidence for AnswerAttempt preservation; DM-D3A does not duplicate
  that scenario.
- v22 fixtures remain only where they exercise the v22-to-v23 migration or
  older-schema compatibility path.

The frozen implementation order was:

```text
B0-D0 -> B0-E0 -> B0-I0 -> B0-U0 -> B0-V0 -> B0-CL
```

## 1. Package identity and versioning

- `.shiroha` is a **ZIP-compatible archive with a custom extension name**.
- The project already has the `archive` dependency. B0 v0 must use that
  dependency and must not add or upgrade dependencies.
- Two independent version numbers remain separate and must never be merged:

```text
packageVersion = 1 (frozen baseline) or 2 (additive content-assets package)
schemaVersion  = SQLite PRAGMA user_version
```

- `packageVersion` versions the container/manifest protocol.
- `schemaVersion` versions the SQLite schema carried inside the snapshot.
- The manifest carries both; compatibility checks for each are separate
  (§8).
- Current SQLite schema is **v40**. Version 27 added the derived ContentAsset
  reclamation-observation ledger, which the package excludes and scrubs like
  other derived state, and v28 is the additive durable `ImportedQuestionSet` /
  ordered-membership schema. v29 adds durable TrainingContent configuration;
  v30 adds durable StudyActivity session/segment facts; v31 adds nullable
  ImportTask event times and v32 durable generated Proposal originals, review,
  receipts and mappings. v33 adds non-secret external authorization metadata
  under SCRUB; v34 adds tagged external historical Origin under INCLUDE.
  Version 35 adds external access preferences and v36 adds study-statistics
  egress policy. Both follow the external authorization SCRUB rules. Version
  37 includes immediate pending answers and confirmation receipts. Version 38
  includes batch sessions and their ordered items.
  v24 and v26 references below retain their
  historical amendment or compatibility-fixture meaning.

## 2. Frozen package structure

A `.shiroha` package contains exactly the v1 entry layout below:

```text
<backup>.shiroha

manifest.json

database/
  shiroha.db

files/
  library/
    <fileId>
```

Version 1 contains exactly the layout above. Version 2 additionally permits:

```text
files/
  content_assets/
    <sourceId>/
      <localAssetId>
```

Every version 2 content asset entry is declared by `manifest.json`, uses the
source-qualified identity `(sourceId, localAssetId)`, and is verified by size
and SHA-256 before publication or restore success. No provider URL, DataURL,
Base64 payload, absolute path, or provider response body is stored in the
manifest or archive.

Rules:

- Archive entry paths never use user `displayName`; managed original files are
  addressed by `files/library/<fileId>`.
- `database/shiroha.db` is the sanitized SQLite snapshot.
- Each packaged original must be the immutable managed bytes for one
  `library_files` row and must match its snapshot DB `fileId`, `storageKey`,
  `sizeBytes`, and `sha256` exactly (§3, §5).
- The package carries no file outside this layout unless a later package
  version explicitly adds it to the version contract.

Archive/path safety is fail-closed:

- no absolute path;
- no `..` path segment;
- no drive path (for example `C:` / `C|`);
- no symlink/junction/link entry, and extraction must never follow or create
  links;
- no duplicate entry path, including duplicates that survive normalization
  (`a//b`, `a/../b`, `.`-segment cleanup); case-insensitive collision must
  also fail on Windows/Android extraction;
- no unknown executable payload. v1 accepts only the regular-file entries
  named by this contract; no package payload is interpreted or executed.
- `manifest.json` is a regular JSON file entry, not a directory or link.

Resource admission for entry count, manifest bytes, declared sizes,
compression methods, streaming output, and free-space preflight is frozen in
§12 and is enforced before and during extraction.

The manifest must not copy Conversation text, Question text, typed sidecar
payloads, or user file bytes. Those bytes remain only inside
`database/shiroha.db` or `files/library/<fileId>` as applicable.

## 3. Portable snapshot — INCLUDE

The sanitized SQLite snapshot must preserve all authoritative durable user
state. The v40 runtime retains the following authoritative rows.

| Durable state | Current schema rows |
|---|---|
| Questions | `questions` compatibility rows and all question columns |
| Question V2 typed persistence | `question_v2_payloads` (typed sidecar remains authority) |
| Answer Completion question sets | `imported_question_sets` and ordered `imported_question_set_items` membership |
| TrainingContent configuration | `training_contents`, `training_content_members`, `training_category_preferences`; binding status/reason, weights/positions and visual/current-content preferences |
| Question-bank compatibility data | `questions.bank_name`, `bank_folders`, `custom_folders` |
| Review / FSRS | `review_states` |
| Review logs / learning history | `review_logs` |
| AnswerAttempt / append-only answer history | `answer_attempts` |
| Immediate practice and shared confirmations | `practice_pending`, `practice_confirmations`, `practice_preferences_v1` in `app_settings` |
| Batch practice | `batch_practice_sessions` and `batch_practice_items`, including frozen answers and review progress |
| Durable study statistics/history | `pomodoro_sessions`, `exam_papers`, `paper_questions` |
| LibraryFile metadata | `library_files` |
| Library Folder relations | `library_folders`, `library_file_folders` |
| Projects and relations | `projects`, `project_files`, `project_banks` |
| Conversations | `conversations` |
| Conversation Messages | `conversation_messages` |
| Conversation-file relations | `conversation_files` |
| Active StudyPlan | `study_plans` |
| Non-secret AI engine metadata | `ai_engines` metadata columns only; credential columns scrubbed (§4) |
| Provider / Model Registry authority | `ai_providers`, `ai_models`, `ai_model_capability_claims`, `ai_capability_bindings` |
| Legacy AI metadata compatibility | `ai_profiles` metadata columns only, if retained; credential columns scrubbed (§4) |
| Non-secret durable app/Agent configuration | audited `app_settings` rows such as `agent_config_v0`, active engine ids, current-bank and daily-quota settings, and V3 `current_training_category`; purely UI-local keys (`app_theme` and versioned `app_appearance`) are excluded |

Additional SQLite rows may be included only after an explicit B0-D0/E0 audit
confirms they are authoritative durable user state and are not in the EXCLUDE
sets below. Unclassified authoritative rows must never be silently dropped;
when the audit cannot confirm either way, B0-D0 must classify before E0 ships.

For every `library_files` row in the snapshot, the corresponding managed
original bytes must be packaged. The packaged original and snapshot row must
agree on:

```text
fileId
storageKey
sizeBytes
sha256
```

`sha256` is lowercase hex. A `library_files` row with missing, extra,
unreadable, or digest/size-mismatched packaged bytes makes the export or
restore fail (§5, §9).

## 4. Explicit EXCLUDE / SCRUB

### Credentials

The package must never contain:

- the secure credential store contents;
- API keys;
- Authorization values;
- access tokens;
- secrets.

In the sanitized snapshot, all legacy/current credential columns must be in an
empty/null safe state. For schema v38 this includes at least:

```text
ai_engines.api_key
ai_profiles.text_api_key
ai_profiles.vision_api_key
```

No credential column may retain a non-empty value. Restore must not modify the
target device secure credential store. Existing credentials remain
device-local. After restore, runtime may rehydrate an engine only when the
target device secure store already contains a credential for the same
`engineId`, through the existing S0 authority. B0 v0 must never infer,
generate, migrate, or copy a credential from package contents.

### ParsedArtifact

B0 v0 chooses the F1-permitted route:

```text
exclude artifact sidecars
+
strip artifact metadata from the backup DB copy
```

In the sanitized snapshot:

```text
parsed_artifacts
parsed_artifact_heads
```

must contain **zero rows** — no current artifact state and no revision head
state. Their schema objects may remain. Artifact sidecars are never packaged.
The live DB is never changed by this scrubbing. After restore, artifacts can
be rebuilt through the F1 Application lifecycle seam; existing `SourceRef`
values remain provenance records with the same F1 no-re-dereference promise.

### Retrieval / derived lexical cache

The following are rebuildable derived cache and package no data rows:

```text
retrieval_index_builds
retrieval_index_heads
retrieval_chunks
retrieval_chunks_fts
```

and any other RAG-1 derived state. Schema objects (tables, FTS5 objects, and
the frozen triggers) may remain in the DB snapshot, but business/cache rows
must be scrubbed to zero so restore can rebuild them. The legacy `questions_fts`
cache, when present in the copied DB, is also rebuildable derived cache: its
schema objects may remain, but its cache rows must be scrubbed.

### Import transient state

ImportTask / pending import Review / attempt diagnostics are not B0 v0
portable state. All `import_tasks` rows are removed from the sanitized
snapshot; the table schema object may remain. The package must not carry:

- `parsedData`;
- pending/failed chunks;
- attempt diagnostics;
- task correlation logs.

### Other exclusions

The package must not carry:

- OBS / application logs;
- temporary files or partial export/import artifacts;
- provider raw responses;
- OCR raw payload;
- reasoning / chain-of-thought content;
- Replay private/cache payload;
- SharedPreferences / purely UI-local state (except where an audited SQLite
  setting is explicitly INCLUDE above);
- any other rebuildable derived cache.

## 5. Export consistency

Copying the live `shiroha_core_v1.db` directly while WAL/runtime is active is
forbidden. B0-E0 must obtain a consistent SQLite snapshot using a
SQLite/runtime-recognized snapshot strategy, for example an engine-level
consistent snapshot API or a quiesced/checkpointed copy.

The exact technical choice is frozen in D0/E0 only after feasibility is
verified on current Windows + Android runtimes. If the existing `sqflite` seam
cannot reliably produce a consistent snapshot:

```text
STOP
SNAPSHOT_PRIMITIVE_UNAVAILABLE
```

No silent fallback to a bare file copy is permitted.

Export order is frozen:

```text
T0
consistent DB snapshot

| sanitize snapshot copy

| enumerate LibraryFiles FROM SNAPSHOT

| copy immutable managed originals

| verify digest + size

| build manifest

| build temporary archive

| verify completed archive

| atomic publish/rename to final .shiroha
```

On Android the final package in this sequence is the private backup.
External directory delivery follows the observation and retry rules below.

- Export has **ZERO MUTATION** against live user data. Sanitization happens
  only on the snapshot copy.
- Data committed after T0 may legitimately be absent from this snapshot.
- If, after T0, an original referenced by the snapshot is concurrently
  deleted or changed, this export must fail and delete the temporary package.
  It must never publish an incomplete backup.
- The archive writer owns each input and output handle as soon as it opens
  the file. It writes the manifest, database and payload entries using ZIP
  STORE and closes each input before opening the next. At most one input
  handle and one temporary output handle are live during packing. The ZIP
  encoder retains directory metadata until it finalizes the archive.
  On stream construction, encoding, write or final flush failure the writer
  discards pending output and closes every acquired handle before returning.
  A close error still allows the remaining handles to be closed. The caller
  attempts cleanup of the workspace and temporary package independently.
  The first failure and its stack reach the existing safe error mapping.
- A previous destination moved to a sibling `.bak` is eligible for deletion
  after the verified replacement has been renamed into place. If publication
  fails and the previous destination cannot be restored, that sibling stays
  available for recovery.

### Android directory export

Android first generates a complete B0 package in private, persistent storage.
The existing exclusive snapshot, scrub, originals, storage reserve, archive
validation and atomic rename in §5 apply to this private generation. The
native adapter owns the installation's `noBackupFilesDir/shiroha-b0-export-v1`
delivery directory. Its production and development profiles follow the
composition's environment. System backup and device transfer exclude this
directory. The portable archive contains business data from the original B0
inventory. Delivery receipts, grants and retained copies stay outside it.

Each generation has an immutable random ID and archive. Its sealed SHA-256
binds every later external attempt to the same bytes. Recovery after the
private atomic rename and before sealing validates the complete B0 archive
before adopting its digest. The backup page lists the retained generations
with their generation time, short identifier and delivery state. Generating a
current backup always snapshots current LIVE data. It requires no directory
selection and can succeed while a prior generation is still generated or
unconfirmed. A separate per-generation export action selects a target and
delivers exactly the chosen immutable generation without reading current LIVE.

Each profile retains up to two committed generations. At capacity, creating
another requires the user to select the exact private generation to replace.
The replacement is built and verified in a private candidate. The new seal
and atomic publication of its canonical filename precede retirement of the
chosen generation. An interrupted pair record settles only this original
pair. Before admission to the private commit, a failed or withdrawn generation
leaves both prior archives available. An admitted publication can finish while
close joins it. The refreshed list identifies the committed generations.
After interruption, retirement rechecks the new canonical archive against its
seal. A failed check preserves the available old generation for retry.
Replacing a private copy performs no external deletion or replacement.
The first access in the next app process can remove this profile's abandoned
B0 temporary archive and receipt files. A completed archive survives even if
the process stopped before its seal was recorded.

The system directory picker supplies a temporary read/write grant. Android
11 and later accept selectable locations in the primary local Documents
directory, including its root, and subdirectories of Download. Android 10
accepts Download subdirectories. Other providers, versions, rewritten path
components and unprovable tree identities produce a safe refusal. The user
can select again. Cancelling the picker retains the private package.

Each external attempt uses an independent random pending item and final name.
The publisher validates the selected system external-storage tree, maps its
directory to a MediaStore row, and checks the pending item's actual owner,
primary volume, relative directory and parent row. It checks available space
including the §12 reserve, streams, syncs, closes and reads back the item.
After receiving the final-name/publication update receipt, it opens the actual
final child through the original SAF tree. The child's document ID and actual
basename, original MediaStore object, volume and exact parent must agree.
The final bytes must match the private package's length and sealed SHA-256.
A second identity check closes the observation. Another authorized writer
can change external content after or during an attempt. Confirmation concerns
only the bytes and identity actually observed at delivery.

The durable delivery states are:

- **Backup generated** — the private, atomically published B0 package exists.
- **External export unconfirmed** — persisted before the first external
  mutation. A lost provider receipt, interruption, cancellation during
  external work, partial write, metadata ambiguity or incomplete/failing
  final check leaves this state. The original package is available for manual
  retry after checking the selected directory. The file may already exist.
- **External export confirmed** — the actual external basename and the
  original generation are recorded only after the original live caller has
  received the completed final verification. A superseded or cancelled
  attempt cannot acknowledge a different delivery.

A retry creates a new object. It never opens an old external destination for
replacement or deletes a possible previous delivery. Pending MediaStore rows
can expire under the system's policy. Android 10 receives an explicit one-day
pending expiry, cleared in the final-name update. The update's filesystem
rename and MediaStore database write can fail independently. An old pending
row does not establish that the final file is absent. Windows uses its
existing selected-save-path sibling replacement and recovery procedure.

Each directory export submits its initial reservation once. If Flutter has
no handler for that first call, generation fails immediately. Android can
also return the original failure with a token- and profile-bound receipt
when it rejected the request before registering an owner, or after draining
and releasing that request's provisional slot. Either outcome settles a
concurrent close and releases the B0 command before any Dart archive write.
An unanswered reservation, an unqualified platform error, or a missing
method after admission still requires the original drain.

Activity or engine teardown retires the channel before unregistering its
handler. A fresh reservation delivered to the retired handler from Flutter's
queue receives a refusal for its token and profile before private storage
access. Previously admitted work drains on the original owner. The retired
handler can join that owner's drain, as can a replacement presenting the
matching token and profile.

Closing a directory export withdraws its original token from new native
actions. A process-wide serial worker joins native work already admitted,
including after Activity or Flutter engine replacement. The matching token
and profile in the completed drain receipt can settle the Dart caller while
an original publication reply remains missing. Dart separately joins its
actual private archive writer and the original exclusive B0 command.
Missing or mismatched drain evidence keeps the waiter pending. Reopening can
request the same fence again. An old reply cannot confirm a newer operation.

Platform references include the [system directory picker](https://developer.android.com/training/data-storage/shared/documents-files#grant-access-directory),
[document to MediaStore identity](https://developer.android.com/reference/android/provider/MediaStore#getMediaUri(android.content.Context,%20android.net.Uri))
and [pending item ownership](https://developer.android.com/reference/android/provider/MediaStore.MediaColumns#IS_PENDING).
See the [Android 10](https://android.googlesource.com/platform/packages/providers/MediaProvider/+/refs/tags/android-10.0.0_r47/src/com/android/providers/media/MediaProvider.java)
and [Android 11](https://android.googlesource.com/platform/packages/providers/MediaProvider/+/refs/tags/android-11.0.0_r1/src/com/android/providers/media/MediaProvider.java)
MediaProvider publication implementations.

## 6. Manifest v1

`manifest.json` is a strict versioned DTO. B0 v0 must not leak free-form
`Map<String, dynamic>` manifest data into Application/UI layers.

Frozen v1 fields:

```text
format = "shiroha-backup"
packageVersion
schemaVersion
createdAtUtc
database:
  archivePath
  sizeBytes
  sha256

managedFiles[]:
  fileId
  storageKey
  archivePath
  sizeBytes
  sha256
```

Type/format rules:

- The frozen v1 baseline uses integer `packageVersion = 1`; current export uses
  `2`, and the strict decoder accepts v1 and v2. Version 2 adds the bounded
  `contentAssets[]` extension described above.
- `schemaVersion` is the integer SQLite `PRAGMA user_version` of the sanitized
  snapshot.
- `createdAtUtc` is a deterministic UTC timestamp.
- `database.archivePath` is `database/shiroha.db`.
- `database.sizeBytes`/`database.sha256` describe the exact packaged DB entry.
- `managedFiles[].archivePath` is `files/library/<fileId>`.
- `managedFiles[].fileId`/`storageKey` match the snapshot `library_files` row;
  `storageKey` must pass the F0 safe-storage-key validation.
- `sizeBytes` are non-negative integers; `sha256` values are lowercase hex.
- Every declared `sizeBytes` value must pass the v0 entry and package ceilings
  in §12 before extraction.
- v1 emits no extra root fields. Any future bounded format metadata must use a
  separately versioned strict DTO and an unknown metadata version must fail
  closed.

Forbidden in the manifest:

- user text, displayName, question/conversation/StudyPlan bodies;
- absolute paths;
- credentials or secret material.

Validation is fail-closed:

- unknown `format` or unsupported/unknown required version -> fail;
- duplicate `fileId`, `storageKey`, or `archivePath` -> fail;
- unsafe path -> fail;
- invalid digest or size -> fail;
- missing declared entry -> fail;
- unexpected package entry -> fail unless explicitly permitted by this
  package-version contract.

B0 v0 provides corruption/integrity detection. It does not claim cryptographic
authenticity or signatures.

### 6.1 Manifest v2 content asset extension

Version 2 retains all v1 fields and may add `contentAssets[]`. Each entry is a
strict DTO containing:

```text
sourceId
localAssetId
storageKey = content_assets/<sourceId>/<localAssetId>
archivePath = files/content_assets/<sourceId>/<localAssetId>
sizeBytes
sha256
```

The entry is allowed only for a source-qualified asset referenced by the
sanitized typed sidecar payload. Duplicate identities, storage keys, archive
paths, missing entries, extra entries, unsafe identities, and digest/size
mismatches fail closed. Version 1 emits no extra root fields.

## 7. Restore semantics

B0 v0 is **WHOLE RESTORE ONLY**. The following are explicitly not in v0:

- merge restore;
- selective restore;
- Project-only restore;
- question-only restore;
- conflict merge;
- sync;
- cloud restore.

Frozen restore pipeline:

```text
package
| strict manifest validation
| archive resource admission
| extract to isolated staging root
| digest / size validation
| validate staged DB
| migrate staged DB if supported
| validate staged managed files
| quiesce app
| commit swap
| reopen / validate
| success
```

- Extraction is isolated; no package path is used to access anything outside
  the staging root.
- Resource admission (§12) is fail-closed: limit breaches stop extraction
  immediately and clean staging with the fixed safe failure
  `resourceLimitExceeded`.
- Every pre-commit failure leaves live DB, live managed files, and secure
  credentials unchanged.
- Only after all staged validation succeeds may LIVE be touched.

## 8. Schema compatibility

`packageVersion` and `schemaVersion` are checked independently.

```text
packageVersion > supported package version
-> reject

schemaVersion > current runtime schema
-> reject as newer backup

schemaVersion <= current runtime schema
-> only use the existing DatabaseHelper / schema migration authority
   to migrate the STAGED database
```

- At B0-P0 the supported package versions are `1` and additive version `2`.
  Version `1` is the frozen library-only baseline; version `2` is required
  when the package carries the `contentAssets[]` extension. Any other package
  version is unsupported.
- B0 v0 creates no second migration logic and never runs package migration
  directly against the live DB.
- If the current app cannot legally migrate the candidate through the existing
  authority, restore rejects safely.

## 9. Staged DB validation

Before commit, the staged DB must pass at least:

- SQLite `PRAGMA integrity_check` or `PRAGMA quick_check` -> `ok`;
- `PRAGMA foreign_key_check` -> zero violations;
- supported schema version and the existing schema validation authority;
- current migration authority success (staged only);
- credential scrub invariant (§4);
- excluded derived/transient-state invariant (§4): all named derived/cache/
  transient tables contain zero portable rows;
- Answer Completion relation invariant (§3): `imported_question_sets` /
  `imported_question_set_items` contain non-empty, duplicate-free, same-bank
  ordered membership whose set and question references are intact;
- TrainingContent relation invariant: canonical Category identities, non-empty
  unique weighted members, valid-binding existence/eligibility/same-Category,
  and non-dangling same-Category preferences; invalidated bindings and
  unavailable current content remain legal (§ current-state v29 amendment);
- `library_files` rows and manifest `managedFiles[]` are exactly 1:1, with
  matching `fileId`, `storageKey`, `sizeBytes`, and `sha256`;
- every staged managed original exists and matches manifest/snapshot size and
  SHA-256.

No absolute path from the package may be used for file access. On mismatch,
restore fails before commit and LIVE remains untouched.

## 10. Restore commit / rollback

This is the hard B0-I0 invariant. Commit may begin only after the app has
reached a maintenance/quiescent state where:

- no new user mutation may start;
- no active Agent turn exists;
- no active Import/OCR/ParsedArtifact mutation exists;
- no Conversation move/delete/write exists;
- no concurrent second backup/restore exists.

Restore and startup recovery withdraw the current in-memory LIVE generation
before waiting for admitted offline semantic requests. The request owner holds
a lease until admitted work settles. Reopening creates a fresh generation even
after byte-identical raw rollback. Terminal recovery failure keeps admission
closed. [RAG-2 request lifetime](rag2-semantic-retrieval.md#request-close-and-b0-maintenance)

If quiescent state cannot be reached, restore does not enter commit.

Commit must use staging + rollback copy/swap:

```text
LIVE
DB + managed files

STAGED
validated DB + managed files

ROLLBACK
pre-restore DB + managed files
```

- LIVE may be touched only after the staged package has been fully validated.
- Complete rollback copies of the pre-restore DB and managed files must be
  prepared and verified before the first live mutation.
- Before publishing `PREPARED`, the copied tree must pass the same database
  inventory checks used for rollback. Each registered original must match its
  size and SHA-256, and every referenced content asset must be present. Failure
  leaves the old LIVE database and its files intact.
- New private rollback copies retain a SHA-256 receipt bound to the operation,
  rollback keys, raw database digest and sorted managed-tree entries (relative
  identity, file size and SHA-256). Cleanup removes it with that operation's
  rollback DB directory. This preserves local-only files and content assets.
- The durable restore journal (§11) must be in `SWAPPING` state before the
  first live mutation. Live mutation without a durable `SWAPPING` journal is
  forbidden.
- If DB replacement fails, managed-file replacement fails, reopen fails, or
  post-swap validation fails, the implementation must transition the journal
  to `ROLLING_BACK` and attempt to restore the complete ROLLBACK state.
- Rollback success transitions the journal to `ROLLED_BACK`; rollback failure
  transitions it to the terminal `ROLLBACK_FAILED` state. In either case,
  restore is not reported as success.

Restore success may be reported only when all are true:

```text
new DB valid
+
new managed originals valid
+
application reopened/reinitialized successfully
+
journal durably COMMITTED
```

After `COMMITTED`, old rollback state cleanup is best-effort. A cleanup
failure leaves the journal in `COMMITTED` for startup retry and does not
invalidate the already-committed durable state. Normal use can create new
questions, import tasks and receipts, Activity sessions and derived data.
A later whole restore must wait for the outstanding journal to clear.

## 11. Durable restore journal and startup recovery

B0-I0 must persist a **durable restore journal** for every whole-restore
commit. Crash recovery is frozen by this contract, not left as an I0
implementation choice.

### Journal placement and integrity

- The journal lives outside all swapped roots: not inside the live DB
  directory, not inside the live managed-files root, and not inside package
  staging. A DB or managed-files swap must never delete or replace it.
- The journal is local device state and is never packaged inside `.shiroha`.
- It is a strict versioned DTO with `restoreJournalVersion = 1`; an unknown
  required version, unknown state, or malformed journal fails closed.
- Every state transition is flushed/fsynced durably before the corresponding
  filesystem action may begin.
- Journal content is bounded metadata only: journal version, operationId,
  package format/`packageVersion`/`schemaVersion`, package or manifest digest,
  state, `updatedAt`, counts, byte counts, and safe relative rollback/staging
  identities. It must never contain displayName, absolute paths, user content,
  credential material, or a manifest body.

### Frozen state machine

```text
PREPARED -> SWAPPING -> COMMITTED
                |
                v
          ROLLING_BACK -> ROLLED_BACK
                |
                v
          ROLLBACK_FAILED
```

- `PREPARED`: staged package validated; complete pre-restore DB + managed-file
  rollback state copied and verified; no live mutation has begun. Startup
  recovery in `PREPARED` is equivalent to pre-commit cancellation and is a
  ZERO LIVE MUTATION path.
- `SWAPPING`: journal durably `SWAPPING` before the first live mutation;
  replacement, reopen, and post-swap validation are in progress.
- `COMMITTED`: new DB and managed originals valid and the application has
  reopened/reinitialized successfully. Only then may restore report success.
- `ROLLING_BACK`: failure or crash after `SWAPPING`; restoration of the old
  state is in progress.
- `ROLLED_BACK`: the complete old state is restored and verified; restore has
  failed safely and is never reported as success.
- `ROLLBACK_FAILED`: rollback itself could not restore the complete old state.
  This is a terminal failure; the journal is retained.

Commit-success ordering:

```text
staged package fully validated
-> rollback copies complete + verified
-> journal durably PREPARED
-> journal durably SWAPPING
-> live swap + reopen + post-swap validation
-> journal durably COMMITTED
-> report success
-> best-effort cleanup
```

No live DB or managed-file mutation may begin before `PREPARED` exists and
`SWAPPING` is durably recorded.

### Startup recovery

The journal check must run **before production database initialization** and
before normal Application composition enters service. It is forbidden to open
the live DB and enter normal operation while an unfinished restore journal
exists.

When the journal is absent, startup checks the current environment's private
`restore/staging` before admitting work. A successful preview keeps a locked
local ownership receipt bound to its fresh directory and validated manifest.
Commit transfers ownership to the durable `PREPARED` journal. Cancellation
releases the receipt after attempting to remove the preview.

Startup readers share OS journal access for this environment. A publisher or
journal recovery needs exclusive journal access and exclusive LIVE access.
Normal production startup acquires shared LIVE access before releasing journal
access and retains it through database open and normal use. Multiple admitted
processes can coexist. Restore in an admitted process temporarily releases its
own shared access under the journal lock. Another admitted process prevents the
restore from starting. The original shared admission is restored before the
journal lock is released, including after a refused upgrade or recomposition.
Normal engine-group teardown releases its admission even if the OS process
continues. Process exit releases any remaining handles. A process that cannot establish journal or
LIVE access stays in maintenance. These private locks stay outside swapped roots.

Startup may discard a released, unjournaled preview without opening LIVE.
It verifies that the stage has exactly one receipt, takes its lock, checks for
journal evidence again, and validates the manifest digest. Competing receipts,
including entries with uncertain types, leave the stage intact. Startup checks
the journal again after both successful and deferred cleanup. A newly observed
journal requires exclusive recovery or blocks LIVE admission.

The primary, backup and clear marker are looked up by fixed OS pathname with
no-follow type checks. An occupied slot with an invalid type blocks startup.
Only a missing primary allows fallback to the backup. Ordinary scratch files
defer orphan cleanup. A scratch directory cannot establish journal absence.
An obstructed cleanup of an already valid committed journal remains retryable.

Only listed staged files and their directories may be removed. Windows opens
the child relative to its verified physical parent and requests disposition on
that child handle. Linux and Android traverse known ancestors with search-only,
no-follow descriptors. They serialize orphan sweeps on the environment's
private restore directory. Normal engine-group teardown closes the sweep lock
and all native descriptors held across asynchronous entry removal, including
when the host process continues. The sweeper binds the candidate, then uses
the kernel's no-replace rename to move the public entry into a fresh owner-only
directory beside it. This requires the same filesystem operation for capture
and return, including on Android 10 where libc lacks the wrapper. For a regular
file it compares the captured entry with a private hard link to the bound file.
For a directory it compares the captured directory with its open descriptor.
Only the matched private entry may be unlinked. A replacement is returned
without overwriting its public name. If that name is occupied again, the
new arrival and the captured object both survive. A private record ties the
transfer directory to its environment-relative source. After interruption a
sweep returns any pending entry to its original physical parent before
rechecking preview ownership. When an earlier hard-link return left two names
for one inode, recovery checks their identity without following either leaf
and removes the redundant private name. Unresolved transfers retain the affected
preview.
A platform or filesystem that cannot establish the binding leaves the entry
for retry. Filesystem links, Windows reparse points, unexpected entries and unmarked
legacy directories are retained. The composition root resolves OS aliases at
the application-support boundary. Exports, rollback copies, other environments
and external packages are outside the cleanup scope. The manifest and receipt
survive partial cleanup so startup can retry remaining files. An ordinary
cleanup I/O failure leaves LIVE available once journal absence is established.
Uncertain journal identity blocks startup. A successful no-journal check
records no recovered journal state or formal restore success.

Valid journal:

- `PREPARED`: verify the journal is valid, then recover with **ZERO LIVE
  MUTATION**:

```text
PREPARED
-> verify journal is valid
-> DO NOT modify LIVE DB
-> DO NOT modify LIVE managed files
-> delete staging
-> delete temporary rollback copies
-> clear journal
-> normal startup using untouched LIVE state
```

  Hard invariant: `PREPARED startup recovery = ZERO LIVE MUTATION`.
  `PREPARED` is equivalent to pre-commit cancellation because `SWAPPING` has
  not been durably entered, therefore the contract guarantees no LIVE
  mutation was permitted. Startup must not overwrite LIVE with the rollback
  copy merely "for safety".

- `SWAPPING`: LIVE may be partially replaced. Startup must transition/recover
  through `ROLLING_BACK` and restore the complete pre-restore durable state
  before normal startup.

- `ROLLING_BACK`: startup resumes rollback, verifies the old DB and old
  managed originals, transitions to `ROLLED_BACK`, and only then may normal
  startup proceed with the old state.

  For both interrupted states, unavailable rollback inputs before the first
  LIVE rollback write block this startup and retain the journal for retry.
  If a running swap needs rollback and hits the same condition, the process
  enters maintenance until restart. Confirmed invalid inputs or failure after
  rollback starts replacing LIVE require terminal isolation.

- `ROLLED_BACK`: startup verifies the restored old state, cleans staging and
  rollback temporary state, clears the journal, and enters normal startup with
  the old state. A cleanup failure retains this completed state for retry on
  startup, even when part of the temporary state has already been removed.

- `COMMITTED`: startup opens the existing LIVE file read-only without
  initialization callbacks. It checks SQLite identity, integrity and durable
  relationships before normal reopen. Write probes and any supported
  historical migration run on a private consistent snapshot during inspection.
  A lock, access failure, unsupported version or inconclusive probe blocks
  startup with the original journal and LIVE intact for retry. A schema owner
  that successfully reads the current definition and finds a required table,
  column or relationship malformed establishes corruption. A driver error
  redacted by the same owner cannot establish that result. Portable scrub requirements
  apply to the staged database and its first installation. Startup preserves
  valid data created since the commit, including active or paused Activity.
  It retries cleanup, clears the journal when cleanup succeeds, and enters
  normal operation. Confirmed damage permits rollback only after verification
  of the existing rollback DB and files, before any replacement of LIVE.
  A truncated DB is invalid. Every registered original must match the
  rollback database's size and SHA-256. New private copies must also match
  their whole-tree receipt, including content assets. Legacy copies without a
  receipt qualify only when their managed files can be fully established from
  library registrations, with no unproven content asset or local asset owner.
  Incomplete rollback evidence retains LIVE and enters `ROLLBACK_FAILED`. Cleanup
  failure does not change the already-committed success state; a retained
  `COMMITTED` journal is retried at next startup.

- `ROLLBACK_FAILED`: the running process immediately blocks business writes
  and further restore operations, including a second commit of the original
  stage. The data center's subject-tree query holds a mutation lease during
  its legacy review-state and folder repairs, so maintenance drains admitted
  queries and rejects subsequent repairs. The root UI enters maintenance and exposes the OBS `diagnosticId`.
  The journal, staged files and rollback copies remain available for
  maintenance. If the terminal journal update itself fails, the process
  stays blocked and retains the last durable journal. Startup with a
  `ROLLBACK_FAILED` journal remains blocked pending maintenance intervention.

A malformed or unknown-version journal is fail-closed: normal startup is
blocked, the journal evidence is retained, and only a safe diagnostic summary
may be surfaced.

During journal recovery the app remains quiescent: no user mutation, Agent
turn, Import/OCR/ParsedArtifact mutation, Conversation mutation, or second
backup/restore may start.

## 12. Archive resource admission and disk-exhaustion defense

ZIP path safety alone is insufficient. B0 v0 enforces fail-closed resource
admission before and during extraction.

Frozen v0 limits:

```text
maxArchiveEntries                     = 65,536
manifestEntryMaxBytes                 = 16 MiB (16,777,216 bytes)
databaseMaxDeclaredSizeBytes          = 4 GiB  (4,294,967,296 bytes)
singleManagedFileMaxDeclaredSizeBytes = 8 GiB  (8,589,934,592 bytes)
packageMaxDeclaredUncompressedBytes   = 16 GiB (17,179,869,184 bytes)
```

- `maxArchiveEntries` counts every archive entry: manifest, database, and all
  managed originals.
- The manifest entry's compressed and uncompressed bytes are each limited to
  `manifestEntryMaxBytes`; the parser never buffers more.
- `database.sizeBytes` and each `managedFiles[].sizeBytes` must respect their
  entry ceilings and their sum must respect the package ceiling.
- These limits are the frozen `packageVersion = 1` baseline and are also
  enforced for additive `packageVersion = 2`. A later version may raise them
  only through a new package-version contract.

Enforcement before extraction:

- validate the archive entry count and reject `resourceLimitExceeded` when the
  bound is exceeded;
- reject encrypted entries and any compression method not explicitly allowed.
  v0 accepts only ZIP stored and deflate methods; anything else is a fixed
  `unsupportedCompression` safe failure;
- `manifest.json` has no `sizeBytes` field for itself. For this entry only,
  require ZIP declared uncompressed size `<= manifestEntryMaxBytes`; it must
  not be compared against a nonexistent manifest field;
- for `database/shiroha.db` and every `files/library/<fileId>` entry, require
  ZIP declared uncompressed size `==` the corresponding manifest `sizeBytes`;
  mismatch fails closed;
- enforce all declared-size ceilings before writing any staged bytes.

Streaming extraction:

- decompression/output is streamed while counting bytes per entry and total;
  actual output is the authority, never the ZIP header alone;
- `manifest.json`: actual streamed bytes must be
  `<= manifestEntryMaxBytes`. Exceeding it terminates extraction immediately,
  deletes staging, and returns `resourceLimitExceeded`;
- `database/shiroha.db` and `files/library/<fileId>`: actual streamed bytes
  must equal the corresponding manifest `sizeBytes`. If the stream would
  exceed `sizeBytes`, the entry ceiling, or the package ceiling, extraction
  terminates immediately and returns `resourceLimitExceeded`; an actual byte
  count below `sizeBytes` also fails closed before commit;
- SHA-256 and package total ceiling checks remain mandatory after streaming;
- a disk-write failure such as out-of-space is normalized to
  `resourceLimitExceeded`, never a raw OS error/path.

Export must apply the same entry-count, manifest-byte, entry-size, and package
ceiling checks before building the temporary archive. A library whose snapshot
or manifest would exceed a v0 limit fails `resourceLimitExceeded` with zero
live mutation.

Free-space preflight:

- Export: before building the temporary archive, verify available space covers
  the snapshot DB size + packaged original bytes + final/temporary package
  coexistence + working reserve. Failure -> `resourceLimitExceeded`, zero live
  mutation.
- Restore extraction: before extraction, verify available space covers the
  declared package uncompressed total + working reserve.
- Restore commit: before creating rollback copies and touching LIVE, verify
  available space covers the current live DB + current live managed originals
  + working reserve.
- The working reserve is `max(512 MiB, 10% of the operation's durable byte
  requirement)` and is a contract floor, not a suggestion.

`resourceLimitExceeded` is a fixed safe failureCode. It must flow through the
existing OBS diagnostic summary without logging entry names, manifest body,
absolute paths, or user content.

## 13. Cancellation

Before commit (journal absent or `PREPARED`, and before any live mutation):

```text
cancel
-> delete staging
-> clear any PREPARED journal
-> ZERO LIVE MUTATION
```

After the journal durably enters `SWAPPING`, cancellation is disabled. The
operation must either complete successfully or execute rollback through
`ROLLING_BACK`; it may not stop half-way and leave a mixed state.

## 14. In-memory state

Restore success freezes the following behavior:

- all pre-restore Controller/projection caches are stale;
- pending Import tasks, transient Agent proposals, and transient StudyPlan
  drafts are cleared;
- Application composition is reinitialized or performs an equivalent reload;
- pre-restore activeThread/file/project projections must not be reused.

The implementation mechanism is chosen in B0-I0, but this behavior is frozen.

## 15. Idempotency

Restoring the same `.shiroha` twice must produce the same durable state:

```text
restore -> restore again
=> identical durable state
```

Restore must not duplicate Questions, Conversations, LibraryFiles, or
StudyPlans.

## 16. OBS-1 observability

B0 Export and Restore must enter the unified operation trace. The bounded
operation kinds are:

```text
backupExport
backupRestore
```

Only these fields may be recorded:

- package stage;
- counts;
- byte counts;
- duration;
- status;
- fixed failureCode.

Fixed safe failureCodes include the restore journal terminal states
(`ROLLBACK_FAILED`) and resource admission (`resourceLimitExceeded`,
`unsupportedCompression`); failureCode values must remain fixed enum-like
tokens, never derived from an exception message or path.

OBS must never log:

- file displayName;
- absolute path;
- question/conversation content;
- manifest body;
- restore journal body;
- API key.

Failures must be able to return the existing OBS `diagnosticId` and safe
diagnostic summary. OBS-1 remains governed by its own schema contract; B0-P0
adds no telemetry or log schema.

Android logs private generation and reuse separately as `private_generated`
and `private_reused`. Only verified external delivery logs
`external_confirmed`. An uncertain outcome logs `external_unconfirmed`
with its fixed failure code after the original operation settles. These
`backupExport` events use the existing OBS stage, status, count and byte-count
fields. The private generation ID, operation token, tree URI, path and
display name stay out of diagnostic records.

## 17. Non-goals

B0 v0 explicitly excludes:

- Sync;
- Device Transfer;
- LAN transfer;
- cloud backup;
- automatic scheduled backup;
- backup history manager;
- encryption/password-protected archive;
- package signing;
- merge restore;
- selective restore;
- credential backup;
- ParsedArtifact backup;
- RAG cache backup;
- future database schema migrations beyond the current runtime (v40);
- DATA-MGMT destructive features;
- UI redesign.

The ordering `Package -> Transfer -> Sync` remains unchanged.

## 18. Stage graph and risk

Frozen stage graph:

```text
B0-P0 Contract Freeze
|
B0-D0 Package / Manifest Core
|
B0-E0 Export
|
B0-I0 Whole Restore + Rollback
|
B0-U0 Minimal UI
|
B0-V0 Round-trip / corruption acceptance
|
B0-CL Closure
```

Risk:

```text
P0/D0 = T2
E0    = T2
I0    = T3 / HIGH RISK
U0    = T1
V0/CL = T2
```

All B0 implementation stages are `SERIAL`. A later stage never auto-activates
before the previous checkpoint closes. B0-P0 is docs-only and already satisfies
that boundary.

Stage closure status:

```text
B0-P0 Contract Freeze — COMPLETE
B0-D0 Package / Manifest Core — COMPLETE
B0-E0 Export — COMPLETE
B0-I0 Whole Restore + Rollback — COMPLETE
B0-U0 Minimal UI — COMPLETE
B0-V0 Round-trip / corruption acceptance — COMPLETE
B0-CL Closure — COMPLETE

B0 .shiroha Backup / Restore — CLOSED / FROZEN
```

## 19. Required B0-V0 acceptance matrix

The B0-V0 acceptance suite must cover:

1. empty/fresh app export + restore;
2. realistic populated current-schema v40 round trip;
3. Questions + typed sidecars + `answer_attempts` preserved;
4. FSRS/review history preserved;
5. Library files + bytes/digests preserved;
6. Folder/Project relations preserved;
7. Conversations/messages/file relations preserved;
8. Active StudyPlan preserved;
9. credentials absent from package;
10. target device secure credential store not mutated;
11. ParsedArtifact excluded and rebuildable;
12. RAG cache excluded and rebuildable;
13. ImportTask transient state excluded;
14. same package restored twice remains identical;
15. corrupt manifest rejected;
16. corrupt DB rejected;
17. missing original rejected;
18. tampered original rejected;
19. unsafe/Zip-Slip archive path rejected;
20. duplicate manifest/archive entry rejected;
21. newer packageVersion rejected;
22. newer schemaVersion rejected;
23. supported older-schema candidate migrates in staging;
24. pre-commit cancellation = zero live mutation;
25. DB swap failure restores original live state;
26. managed-file swap failure restores original live state;
27. post-swap reopen failure restores original live state;
28. restore success invalidates/reloads stale in-memory state;
29. crash after DB swap but before managed-file swap recovers the complete
    pre-restore durable state at next startup;
30. startup detects an unfinished restore journal before production DB
    initialization and never opens a mixed LIVE state;
31. `ROLLING_BACK` interrupted by another crash resumes rollback at next
    startup and ends in `ROLLED_BACK`;
32. rollback failure leaves `ROLLBACK_FAILED` terminal state and blocks normal
    startup without deleting the journal;
33. a small archive declaring oversized total/manifest/entry sizes is rejected
    as `resourceLimitExceeded` before staged bytes are written;
34. entry-count overflow, encrypted entry, or unsupported compression method
    is rejected before extraction;
35. actual streamed decompressed bytes exceeding declared size or package
    ceiling terminate immediately and delete staging;
36. export/restore free-space preflight failure returns
    `resourceLimitExceeded` with zero live mutation;
37. crash after durable `PREPARED` but before `SWAPPING`: startup performs
    zero live DB writes and zero live managed-file writes, deletes transient
    staging/rollback state, clears the journal, and boots the untouched
    pre-restore LIVE state;
38. archive size admission distinguishes `manifest.json` (bounded only by
    `manifestEntryMaxBytes`, declared and streamed) from
    `database/shiroha.db` / `files/library/<fileId>` (ZIP declared size and
    streamed actual size must each equal manifest `sizeBytes`);
39. startup after a completed preview and pre-commit exit reclaims only the
    released preview, preserves active, unowned and journal-dependent material,
    retries partial cleanup, and leaves LIVE DB, originals and content assets intact.
    This includes concurrent startup readers, publication during successful or
    deferred cleanup, a refused LIVE upgrade and its handback, occupied primary
    slots with an older backup, duplicate stage receipts and a namespace change
    after the OS deletion handle or directory descriptor has been bound.
    Linux exercises search-only ancestors under an unprivileged UID, a
    replacement leaf link, an occupied return name, and process exit while a file
    or directory is held. It covers a previously published hard-link return, a
    distinct symbolic link to the captured file, an occupied empty directory,
    and engine-group exit during the receipt scan or entry transfer while its
    host process remains alive.

## 20. Contract authorities

- `ARCHITECTURE.md` — repository-wide architecture boundary; this document is
  the focused B0 package and schema-version authority.
- This document — focused B0 `.shiroha` contract authority.
- `docs/architecture/shiroha-project-roadmap.md` — stage ordering and current B0
  status.
- `docs/architecture/f1-parsed-artifact-lifecycle.md` — ParsedArtifact
  lifecycle authority; B0 v0 uses the allowed
  `exclude sidecars + strip backup DB metadata` route.
- `docs/architecture/rag1-project-retrieval.md` — derived lexical-cache
  authority; B0 v0 scrubs and rebuilds that cache.
- `docs/architecture/s0-secure-credential-storage.md` — credential authority;
  B0 v0 never packages or restores credentials.
- `docs/architecture/obs-1-unified-operation-trace-v0.md` — privacy-safe
  operation trace authority extended with bounded B0 kinds.
- F0 managed-storage contract (`ARCHITECTURE.md`, `adr-002`, `LibraryFile`):
  safe relative `fileId + storageKey` identity; B0 v0 never uses absolute
  paths.

B0-P0 changes only the canonical B0 contract and the roadmap. Production code,
tests, UI, migrations, schema, CI, and dependencies are intentionally
untouched.
## ANSWER-COMP-P0 planned portable-state amendment

`docs/architecture/answer-completion-question-sets.md` freezes a future durable `ImportedQuestionSet` relation. Once its schema implementation merges, set rows and ordered membership become B0 INCLUDE state because they are confirmed organizational learning data independent of ImportTask, ParsedArtifact, and source-file continued existence.

Implementation must preserve `setId`, ordered positions, and membership across round-trip; keep ImportTask/ParsedArtifact scrubbed; permit missing soft `sourceFileId`; and extend staged validation to the new tables, indexes, FKs, required triggers, non-empty sets, same-bank membership, and duplicate/dangling-member rejection.

**Status update: implemented at v28.** ANSWER-COMP-D1 implemented the additive v28 schema, and B0 now includes `imported_question_sets` / `imported_question_set_items` as durable INCLUDE state (§3) with the staged relationship validation above (§9); `import_tasks` and `parsed_artifacts` remain scrubbed, and a missing soft `sourceFileId` stays legal. The earlier "runtime is still v27" statement described this P0 docs-only freeze and is superseded by the implemented v28 relation; the backup package version is unchanged by it.
