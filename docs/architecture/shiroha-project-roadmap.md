# Shiroha Canonical Project Roadmap

Status: **Canonical project stage/status authority**.

This file evolved from the former N0 post-P5 roadmap. It now serves as the repository-wide authority for project stage ordering, completion/deferred status, and cross-stage follow-up work. Focused architecture/product contracts remain authoritative inside their own domains, while merged code and tests provide implementation evidence.

R1–R8 core refactor and P5 typed manual answer repair are complete. The historical post-P5 sequence is retained below as provenance, but historical plans must not be treated as current scheduling authority.

## Current stage status snapshot

The runtime database uses SQLite schema **v40**. `DatabaseHelper` opens it at
`formalPracticeSchemaVersion`. [DatabaseHelper](../../lib/core/database/database_helper.dart) · [Schema version](../../lib/core/database/formal_practice_v40_schema.dart)

Current product availability amendment: **P6 file supplemental answering is
SHELVED**. Ordinary Answer Completion exposes queue/set detail and
single-question P7 AI generation/review/commit only; supplemental file
selection and matching/review launch are closed for every file format.
P6 implementation, dependency wiring, diagnostic entrypoint and offline
coverage remain retained. File Library, normal document import, committed
data and shared Candidate/Review/typed persistence contracts are preserved.
The COMPLETE rows below record delivery history, not P6 availability;
restoration requires separately authorized implementation and acceptance.
See `p6-supplemental-answer-matching.md` and
`answer-completion-question-sets.md` for the current availability boundary.

The canonical sequence below records the original post-P5 dependency and stage
decisions. Delivery has since advanced some independent read-side stages ahead
of that historical order. The following stages are now complete:

```text
F0
F0.1
J0
T0
M0 / M0.1
U1-R1
U1-P0
C0
A0
```

Current implementation snapshot:

```text
C0 Conversation Foundation — COMPLETE
A0 Built-in Agent v0 — COMPLETE
W0 Safe Agent Write — COMPLETE
F1-P0 Parsed Artifact canonical contract — COMPLETE
F1-D0 Parsed Artifact domain/codec — COMPLETE
F1-D1 v20 parsed artifact persistence — COMPLETE
F1-A1 Parsed Artifact lifecycle orchestration — COMPLETE
F1-I1 Deterministic generation adapter — COMPLETE
F1-I2 Explicit OCR generation — COMPLETE
F1-CL Parsed Artifact closure — COMPLETE
F1 Parsed Artifact Lifecycle — COMPLETE
S0-P0 Secure credential storage canonical contract — COMPLETE
S0-D0 Secure credential core seam — COMPLETE
S0-D1 Secure storage adapter — COMPLETE
S0-D2 Legacy migration + production wiring — COMPLETE
S0-CL Secure credential storage closure — COMPLETE
S0 Secure Credential Storage — COMPLETE
P6-P0 Supplemental-answer matching canonical contract — COMPLETE
P6-D0 Supplemental-answer transient domain — COMPLETE
P6-X0 Supplemental-answer SourceDocument projector — COMPLETE
P6-Q0 Supplemental-answer typed target snapshot — COMPLETE
P6-M0 Supplemental-answer deterministic matcher — COMPLETE
P6-R0 Supplemental-answer review lifecycle — COMPLETE
P6-C0 Supplemental-answer confirm/CAS/typed commit — COMPLETE
P6-U0 Supplemental-answer bounded Preview/Review activation — COMPLETE
P6-V0 Supplemental-answer offline acceptance/closure — COMPLETE
P6 Supplemental-answer matching — COMPLETE
P6-SV-C1 Source inspection authority — COMPLETE
P6-SV-A Explicit source verification authority — COMPLETE
P6-SV-C2 Read-only original source viewer — COMPLETE
P6-SV-B Source verification Review flow — COMPLETE
P7-P0 AI answer candidates canonical contract — COMPLETE
P7-D0a Producer-neutral Candidate/origin — COMPLETE
P7-D0b Generic review-decision core — COMPLETE
P7-D1 Bounded AI answer provider port + strict HTTP adapter — COMPLETE
P7-I0 AI generation Application use case — COMPLETE
P7-C0 Confirmation + transactional answer-only persistence — COMPLETE
P7-U0 Minimal typed-question Presentation integration — COMPLETE
P7-V0 Focused validation / privacy / concurrency / acceptance — COMPLETE
P7-CL Canonical closure — COMPLETE
P7 v0 — CLOSED / FROZEN
UI-R0 Final IA Sync / Freeze — COMPLETE
UI-R1 Today modes + bounded navigation migration — COMPLETE
UI-CL Focused UI closure — COMPLETE
UI Finalization v0 — CLOSED / FROZEN (historical three-mode Today)
Today refresh — unified dashboard + independent ordinary pools + singleton-plan detail implemented
Today deferred — new statistics, multiple plans and full plan management
RAG1-P0 through RAG1-CL — COMPLETE
RAG-1 Lexical Retrieval — COMPLETE
RAG-2 offline semantic ranking — implemented with an injected encoder; production activation deferred
RAG-3 Hybrid Retrieval / Rerank — DEFERRED
SPL-1-P0 StudyPlan Agent Tool v0 contract freeze — COMPLETE
SPL-1-D0 Domain + transient draft + planning/candidate read seams — COMPLETE
SPL-1-D1 v22 persistence + durable CAS commands — COMPLETE
SPL-1-I0 Agent planning tool + draft/adoption Presentation — COMPLETE
SPL-1-U0 Today / 特训 + dynamic selection + Practice seam — COMPLETE
SPL-1-V0 Focused acceptance — COMPLETE
AGENT-FB Bounded Fallback v0 — COMPLETE / CLOSED
OCR-UX Explicit OCR Activation v0 — COMPLETE / CLOSED
CONV-MOVE Conversation Relocation v0 — COMPLETE / CLOSED
U1-LIFECYCLE-UX Closure v0 — COMPLETE / CLOSED
OBS-1 Unified Operation Trace v0 — COMPLETE / CLOSED
B0-P0 .shiroha Backup / Restore canonical contract — COMPLETE
B0-D0 Package / Manifest Core — COMPLETE
B0-E0 Export — COMPLETE
B0-I0 Whole Restore + Rollback — COMPLETE
B0-U0 Minimal UI — COMPLETE
B0-V0 Round-trip / corruption acceptance — COMPLETE
B0-CL Closure — COMPLETE
B0 .shiroha Backup / Restore — CLOSED / FROZEN
```

B0-P0 through B0-CL are COMPLETE and B0 v0 is CLOSED / FROZEN. The canonical
contract and closure status are in
`docs/architecture/b0-shiroha-backup-restore.md`. The C0-era note that
persisted User Messages predated a `.shiroha` package remains historical
rationale, not a current deferral.

The current UI Finalization route is `UI-R0 -> UI-R1 -> UI-CL`. The old
UI-R2 / UI-R3 large redesign plans are superseded and are not current
implementation stages. The final Presentation / Navigation IA authority is
`docs/product/ui-finalization-ia-freeze.md`.

This amendment updates current scheduling status without rewriting the
historical sequence as if it had originally been delivered in this order.
`docs/product/u1-agent-first-ia-freeze.md` is the current authority for U1
Presentation and Navigation semantics; retained U0 domain/lifecycle semantics
remain valid as described there.
`docs/product/A0 Built-in Agent v0.md` is the current authority for the bounded
A0 runtime/product contract.
`docs/product/W0 Safe Agent Write.md` is the focused authority for the current
W0 proposal, approval, scope, replay and typed-write contract.

## Agent refactor frozen target route

### Limited Windows development use and maintenance (2026-10-27)

**Limited Windows/Codex development use: COMPLETE; MAINTENANCE.**
This milestone is limited to the user's existing normal Windows Debug
App and normally signed-in Codex through MCP §17.12. It does not close the wider
Windows functional/production route retained below. The accepted path includes
an already committed generated question entering existing Practice, answer/reveal
and learning-record persistence under the current rules. Empty subjective
self-review creates no invented AnswerAttempt; explicit rating and learning
activity retain their separate existing records.

Reuse the merged normal-instance evidence for Question/File READ, independent
STAGE and local Review, original SubmissionKey queries and clean reconnection.
The [normal-instance acceptance](https://github.com/duanzhijian200443/shiroha_quiz/pull/348#issuecomment-6436664353)
and its [final-target applicability assessment](https://github.com/duanzhijian200443/shiroha_quiz/pull/348#issuecomment-6438542238)
retain their actual targets and historical failures. Do not regenerate twenty
questions, repeat two batches or rerun the complete integration acceptance to
close the remaining learning-use check. Reviewed typed content remains the
formal content authority; Practice uses the existing AnswerAttempt,
ReviewState/ReviewLog and StudyActivity owners. No new study entry, statistics,
Agent tool or persistence rule is part of this milestone.

With this bounded usage closure, Windows/Codex development integration enters
**MAINTENANCE**: repair only reproduced defects that directly block the accepted
path. No defect means no production-code change. Completion does not select or
automatically start another Windows feature.

Current scheduling supersedes the earlier functionality-first priority below:

- OCR optimization is **PAUSED**; existing OCR/import behavior is retained.
- Built-in Agent new-feature expansion is **PAUSED**; existing capabilities and
  approval boundaries are retained.
- Computer/tablet UI proceeds as an **independent workstream**, with its own
  scope, evidence and delivery; its completion is not this milestone's gate.
- Android foreground device access is an **independent capability** under
  [its focused contract](../product/agent-refactor/android-device-access-v0.md).
  The approved design selects one LAN path and preserves Application, saved-policy
  and persistence owners. Its dedicated Debug question READ subset now has
  physical-device, normal-Codex and manual focus-recovery evidence. Android
  generation/Proposal reuses original saved-policy and transaction owners, with
  selected-device draft/Review/direct, precise response-loss original-key recovery
  and independent practice evidence. New normal-Codex current-file retrieval,
  continuation and file-backed generation/READ complete the finite seven-tool
  usage loop for this dedicated installation, with explicit file consent and
  manual client/adapter shutdown. Full Android v0, arbitrary client-exit cleanup,
  other devices and release acceptance remain pending. This capability
  was not a prerequisite for Windows.
- Hosted remote/ChatGPT runtime remains **DEFERRED**; the adopted design below
  defines its bounded feasibility and same-phone gates. General background
  receipt, offline queues and device synchronization remain **DEFERRED**.
- Windows high-assurance/security verification remains **DEFERRED**. The current
  admission and independent human identity/Enable/STAGE/Review decisions remain
  mandatory; this closeout grants no external permission or credential operation.

<a id="unified-access-design"></a>
The [unified access and content exchange v1.4 target](../product/agent-refactor/unified-access-and-content-exchange-v1.md)
is adopted as design, with three independently bounded capabilities: local
Shiroha Link decoupling, official remote-channel feasibility, and controlled
file/question snapshot exchange. Local Android use requires Codex and Link on
the computer, but no Windows Shiroha; remote final acceptance requires the same
Android phone's ChatGPT browser flow without any computer relay. A phone server
called from another device is only preliminary evidence. READ, write and file
input/output each need their actual platform/account evidence. System
selection/sharing is the first exchange route; it does not prove automatic
ChatGPT attachments or device-to-device transport. The shared business foundation
now implements explicit Profile 3, independent statistics and v36/Origin/B0
compatibility through the original owners, with real isolated SQLite/MCP SDK
checks. Normal six/seven-tool defaults remain. The v1.4 local target separates
normal initialization from one-time #356 retirement and existing Link owner
recovery, with source-preserving #359 format adaptation and distinct control/
adapter resource locks. [PR #359](https://github.com/duanzhijian200443/shiroha_quiz/pull/359)
owns its candidate implementation and bounded runtime evidence; it does not
close new-installation, full recovery or the remaining L01–L16 requirements.
Phone remote use and exchange retain their separate implementation/acceptance.
The bounded normal-initialization source in `tool/link` reuses the standalone
frontend and original Android adapter, with independent state/provenance and
explicit Android Profile 3 selection. It provides no Windows-global host and
does not retire #356, migrate #359 formats or recover dirty slots. New-user and
historical-pairing device/client evidence, including Windows database isolation,
remain separate from its offline/source checks.
The target design itself adds no runtime admission. Existing OCR/Agent pauses,
high-assurance/security gates and current finite-use limits remain unchanged.

The wider route remains open: #327 short-deadline cancellation, general client
qualification (Direct/Hosted support sets remain empty), AR-R9B/reference-client
distribution, formal production support and Windows security acceptance are
**not resolved**. HOST_STABILITY_HALT remains ACTIVE, TRANSPORT BLOCKED and
AR-R6A NOT_ACCEPTED. Trial 1A and G0-L1/L2/I do not resume. Existing finite
development admission is not production authorization. Exact usage and delivery
facts belong to the task/PR evidence, not a new closeout contract.

### Development-instance Codex integration priority (2026-10-25)

Retained implementation/admission history; current scheduling is superseded by
the limited-development maintenance amendment above.

Prioritize the user's ordinary, normally signed-in Codex connecting to the
existing Windows Shiroha development instance. Development question data may
be used for this authorized integration; that permission does not authorize
database deletion, access to account secrets or unrelated files. This scheduling
amendment supersedes the requirement to make every functional check a separate
isolated App/database/model experiment below. Reuse the existing protocol,
business, process and recovery evidence; retain historical failures as failures.

First connect the existing exactly-six READ_ONLY MCP v0 entry to the same
development database as the normal Debug/Profile App. Use project-local MCP
configuration and the user's existing Codex login. Verify one actual model tool
call against an App-visible question and report the two entrypoints' data scope.
Do not replace this usage check with direct RPC, scripted Responses or another
model service. Working read-only access is a separate deliverable, not vNext
acceptance. Existing v0 functionality needs no duplicate implementation.

For vNext, the original focus was official-client forced termination/competing
Discovery and missing normal App/Bridge composition. The separately authorized
App-owned development path now connects that composition to original STAGE
confirmation and first-party Proposal Review. A change to client
support, process custody/recovery or transport requires a specific proposal and
separate authorization; do not bypass selection or promote the isolated patch.
Autonomous model usage is acceptance of the normal integration, not a new
independent model-test project. Independent patched-client login, additional
model APIs and further layers of Fake validation are not the current mainline.

HOST_STABILITY_HALT remains ACTIVE, TRANSPORT BLOCKED and AR-R6A NOT_ACCEPTED.
The scheduling amendment alone grants no protected-operation or production
activation authority. The separate explicit 2026-10-26 development grant is
bounded by MCP §17.12 and Windows readiness §§6/8/9.F: the normal Debug App,
fixed-adjacent original children, one fixed loopback Host and a selected
development test bank. It includes independently confirmed initial P25/P27
setup and, under readiness §9.C.8/external boundary §12, fresh first-party
confirmation of an existing credential for a new runtime. That confirmation
uses the original Host/P15/P0, writes no new credential/association and restores
no old Session or approval; finite Enable and fresh authentication follow.
Only the existing P26 high-water update is retained by that confirmation. A
separate explicit grant under readiness §9.C.8 admits original Host/P15
revoke-first recovery of a selected association left before initial Bridge Pin
save, followed by full close, normal App reopen and new P27 manual pairing.
It preserves the original tombstone/CAS rules and does not restore a lost key.
The first-party public handoff distinguishes Trust/Completion copying and reports
its result; shutdown retains original barriers through Windows window teardown.
Normal existing-credential use is guided in the main authorization page;
connection preparation, identity confirmation and explicit access remain distinct.
The separately approved eight-hour normal App-owned development default/ceiling
shows actual access expiry capped at the deployment deadline, with no automatic
renewal. Exact resource and outgoing content choices are reviewed together before
policy save; STAGE confirmation and the original Review inbox are visibly separate.
First-time pairing remains advanced and keeps both independent comparisons; its
window does not activate itself or resize the main App. After clean original
settlement, the same adapter can make a new explicit connection on a later call;
failed/unknown cleanup still blocks replacement and unknown STAGE is never replayed.
Business-stage failure diagnostics remain observations, separate from original
process settlement and actual normal-client acceptance.
The bounded Native peer-policy repair corrects crypt32 signature-order and
OID-pointer handling, with a separately authorized eight-call public-vector
comparison under readiness section 6. This does not reopen a G0 experiment batch
or change certificate acceptance, credential persistence or business authority.
No other credential recovery/rotation, security experiment, destructive Restore
or formal activation is added.
The bounded Question pagination repair preserves each reference's authorization
and merges only identical full selection keys before the original final Data
release. It changes neither READ limits nor persistence, credentials or Review.
Source/offline completion, real normal-Codex business closure and formal security
acceptance must be reported separately; only actual model tools and explicit
local STAGE/Review decisions can establish the second result.
That bounded normal-instance workflow has exercised actual existing-question
READ, independent STAGE rejection/approval, pending persistence over normal App
reopen, local Review/COMMIT and original-key committed reconciliation. Exact
execution facts remain in the task/PR evidence. This does not complete the wider
Windows/client/security acceptance route retained below.
Pairing/authentication, finite enablement, exact-Session STAGE confirmation,
App-only Review/COMMIT and original SubmissionKey recovery remain mandatory.
#327 stays outside this work with its existing failure and repair budget.
The [development connection procedure](mcp-vnext-windows-codex.md#normal-codex-read-only-development-connection)
distinguishes configuration readiness, actual Codex reading and vNext admission.

### Windows MCP first scheduling amendment (2026-10-19)

**Prioritize Windows desktop MCP functional development; defer Windows
high-assurance real security experiments as a whole.** This supersedes scheduling
in the retained route/history below, without relaxing production prerequisites.
MCP v0 retains its exactly six READ_ONLY tools and completed local actual-use
validation. MCP vNext prioritizes the seven-tool protocol, READ/STAGE, Proposal
queries, controlled App composition, user Review and Windows Codex integration.
Reuse existing Application, Proposal, Review, Gateway, IPC and permission owners;
do not rebuild the business layer or create another writer.

Before asking the user whether to resume security experiments, Windows MCP
functional development must satisfy all of the following:

- Implement the complete vNext target tools and protocol behavior, including the
  target Proposal lifecycle/status query, not only historical STAGED publication.
- Complete isolated end-to-end validation with a real MCP client.
- Validate STAGE, durable Proposal persistence, explicit user Review/approval,
  idempotency and original-key recovery across disconnect/restart.
- Complete necessary Windows Codex client integration, launch, connection,
  disconnection and error-handling functional validation.
- Attribute every remaining blocker specifically to production authentication,
  transport admission or formal security acceptance, with no unfinished MCP
  business functionality described as a security-only blocker.

These are **functional completion** conditions, not production enablement or
formal security acceptance. PR #309's bounded source/synthetic stdio evidence
below is retained and does not alone satisfy this checklist. Functional runtime
validation needs its own authorized isolated scope; this amendment starts none.
If a frozen admission contract blocks a required real-client check, record that
exact blocker and leave the condition open rather than inventing an exemption.

Defer follow-up Trial 1A real experiments and all G0-L1, G0-L2 and G0-I batches.
Do not schedule new Windows high-assurance experiment infrastructure, repeated
preflights or separate experiment-preparation tasks during this priority.
Retain existing Native Helper, DLL, Pin, Custodian, authentication and transport
candidates, security specifications and historical acceptance records; no deletion
or rollback. After the functional conditions above are met, the user separately
decides whether to resume experiments and their exact scope; nothing restarts
automatically and no earlier batch grant is inherited.

**HOST_STABILITY_HALT = ACTIVE; TRANSPORT = BLOCKED; AR-R6A = NOT_ACCEPTED;
MCP vNext production entry remains disabled.** Authentication, authorized Context,
bank Scope, STAGE Review and App-only writes remain mandatory. Production access
still requires admitted authenticated App/Bridge transport, trusted pairing,
finite enablement and target approval, followed by production exposure acceptance
under [MCP contract §7](../product/agent-refactor/mcp-vnext-contract.md#7-bounded-stage-stdio-source-composition).
Deferral or functional/synthetic success changes none of these gates or the
existing formal security acceptance criteria.

### Retained implementation history and production dependencies

The 2026-10-20 Windows App functional smoke adds actual dormant desktop controls
and user-attested cold restart/ordinary synthetic bank evidence, recorded with
its isolation procedure and limits in the
[Windows MCP guide](mcp-vnext-windows-codex.md#isolated-windows-flutter-app-smoke).
The following assessment supplements the scheduling amendment and retained
history; it does not mark full AR-R6B or Windows functional completion accepted.

| Existing evidence | Delivered bounded capability |
|---|---|
| Merged [#309](https://github.com/duanzhijian200443/shiroha_quiz/pull/309) | Seven-tool stdio projection, App-owned READ/STAGE and synthetic Proposal/Review/idempotency/recovery; no production transport. |
| Merged [#310](https://github.com/duanzhijian200443/shiroha_quiz/pull/310) | Windows functionality-first scheduling and deferred security experiments; no runtime acceptance. |
| Merged [#311](https://github.com/duanzhijian200443/shiroha_quiz/pull/311) | Independent authorized READ Proposal lifecycle/status/counts by original key, including after Review/reopen. |
| Merged [#312](https://github.com/duanzhijian200443/shiroha_quiz/pull/312) | Installed Windows Codex launch/discovery/schemas, actual production refusal, EOF/reconnect and launch failures. |
| Merged [#313](https://github.com/duanzhijian200443/shiroha_quiz/pull/313) | Actual installed-Codex synthetic STAGE, durable Proposal, local Review, idempotency and lost-reply/original-key recovery. |
| Merged [#314](https://github.com/duanzhijian200443/shiroha_quiz/pull/314) | Installed-Codex synthetic File selection/READ/passages with real F1/FTS5, scope/source invalidation and process cleanup. |
| Merged [#315](https://github.com/duanzhijian200443/shiroha_quiz/pull/315) | Dormant product App composition, first-party controls, exact-Session target approval and close/B0/rebuild barriers, with deterministic synthetic acceptance. |

Current remote facts and PR CI/evidence were checked for all seven merged PRs;
#312-#315 include fixed-target Windows Verifier evidence. Historical merged-stage
acceptance is preserved without manufacturing missing older approval markers.

| Windows completion condition / remaining scope | Current assessment |
|---|---|
| Complete seven-tool business surface including lifecycle query | Implemented with bounded source/protocol evidence in #309/#311; no business rewrite needed. |
| Real-client isolated E2E | Installed-Codex synthetic workflows have executed evidence in #312-#314 and #315's independent Windows verification. |
| STAGE/persistence/local Review/idempotency/disconnect-restart recovery | Covered through the same App owners in #309/#311/#313 and subsequent regressions. |
| Windows launch/connection/disconnection/errors and App controls | Installed-client fixture accepted in #312-#314; #315 supplies the original controls. MCP §17.12 adds separately authorized normal App-owned development wiring and actual normal-Codex business use. Formal production/client qualification remains unproved. |
| Ordinary Windows subprocess lifecycle | MCP §17.1 records an actual 12/12 Executor Windows PASS over temporary Dart children, with EOF/exit/raw streams, creation cancellation, repeated close and Fake Owner/App database-barrier settlement. Those ordinary-child checks do not prove protected runtime behavior. MCP §17.12's real normal-development Bridge/authentication/settlement observations remain separate from formal AOT/Loader/security and production cross-process qualification. |
| Remaining blockers are exclusively production admission/security | **Not satisfied for the wider route.** MCP §17.12's bounded normal-instance Question READ/STAGE/Review/original-key workflow has actual evidence, while #327's short-deadline cancellation, general client compatibility and formal admission remain outside this completed development-use scope. Limited development authorization is not global production admission. |
| Separate reference-client scope | MCP §17.11 retains isolated orchestration evidence. MCP §17.12 additionally has normal model tool calls and first-party Desktop decisions; MCP §5/AR-R9 reference-package distribution and general supported-version acceptance remain unfinished. |
| Admission-only remainder | Formal Windows credential/storage/isolation/transport/lifecycle and AR-R6A/AR-R6B production exposure acceptance remain pending independently of implementation. |

The overall Windows completion condition therefore remains open independently
of the limited-development milestone above. No Trial 1A or
G0-L1/L2/I work resumes, and all production/security gates above remain unchanged.

The bounded MCP-vNext STAGE source slice under
[MCP contract §7](../product/agent-refactor/mcp-vnext-contract.md#7-bounded-stage-stdio-source-composition)
provides independent stdio projection and explicit App-side composition for
synthetic end-to-end Proposal/Review acceptance. It preserves the original
production Host/Transport/AR-R6A gates and does not complete or activate full
AR-R6B; the standalone production entry defaults to unavailable.

The bounded Proposal lifecycle source extension supplies get_question_proposal
through a separately authorized READ/Proposal-metadata path, with persisted
pending_review/committed/rejected status and safe counts after local Review or
reopen. GeneratedQuestion §12 and MCP §§7/14 own its profile-v2, retained IPC-v2
and explicit IPC-v3 original-key selection compatibility. Actual-client acceptance
remains the separately executed isolated evidence. The full functional checklist
above and all production/security gates remain open; this extension does not
authorize a subsequent task or experiment.

The bounded [Windows Codex compatibility slice](mcp-vnext-windows-codex.md)
adds isolated installed-client discovery, actual profile-v2 production refusal,
Windows launch/error handling, repeated sessions and EOF/reconnect checks.
Its original private-notification gap is addressed by an opt-in installed-client
synthetic STAGE fixture: a test-only disposable mailbox reaches the SAME App-owned
Session/approved target/Application composition, without modifying production.
Actual Codex calls exercise durable pending Proposal, duplicate/conflict, existing
local Review UI approval/rejection and original-key lifecycle after response loss,
disconnect and real database reopen. SDK evidence remains separate; skipped
installed-client cases prove nothing about that client.

The separate opt-in installed-client File READ fixture now reuses that mailbox
and existing P6/F1/RAG/FTS5 for authorized selection, independent File Contexts,
retrieval/passages, coverage/exclusions, policy/source invalidation and cleanup.
Only actual executed Windows client cases count; skipped/SDK results do not.
The bounded [first-party App composition](../product/agent-refactor/mcp-vnext-contract.md#9-first-party-app-composition-and-controls)
adds dormant product controls over the existing App owners, with offline-proven
Profile selection, finite enablement and explicit STAGE target confirmation.
Its source-only [pairing extension](../product/agent-refactor/mcp-vnext-contract.md#10-inactive-first-party-pairing-integration)
adds request/confirmation/proof/status controls, the existing P27 adapter and
separate P15-authenticated Session custody. Synthetic/offline checks cover those
local boundaries. The [Bridge local onboarding controls](../product/agent-refactor/mcp-vnext-contract.md#11-inactive-first-party-bridge-onboarding-controls)
now connect the same Enrollment, two explicit full-digest/Revision comparisons,
Proof and Missing-only Pin save, with cancel/expiry/close and late-input isolation.
This is inactive product source wiring with public mathematical/Fake Native
evidence. The [public handoff adapter](../product/agent-refactor/mcp-vnext-contract.md#12-inactive-app-bridge-pairing-handoff)
now passes the original Submission, copied public export and freshly queried
actual completion between those controls, retaining both human confirmations
and original close/drain. The [bounded Bridge IPC client](../product/agent-refactor/mcp-vnext-contract.md#13-inactive-bounded-bridge-ipc-client)
adds single-request P9 communication to the same verified transport, with
Fake TLS/SQLite checks through real P10/P8 READ/STAGE. This completes only that
inactive communication source boundary. The [Bridge protocol projection](../product/agent-refactor/mcp-vnext-contract.md#14-inactive-bridge-seven-tool-protocol-projection)
reuses one App/Bridge mapping and strict P10 decoding. Explicit P10 v3 carries
READ Context and original-key selections to App, which reuses P8/P7 authentication,
Context creation, policy and final release. The six READ/File/lifecycle tools have
inactive source integration; Windows Bridge STAGE remains explicitly blocked
before serialization/send because a different connection's Session cannot inherit
approval. Synthetic same-Session approval proves only conditional App binding.
P9/v1, legacy P10 v1/v2 and all identity/resource limits remain frozen. The
[Windows process-side functional composition](../product/agent-refactor/mcp-vnext-contract.md#15-inactive-windows-process-side-functional-composition)
wires inactive App/Bridge process-boundary ownership (`McpVnextWindowsTransport`
and `McpVnextWindowsBridge`) across all seven tools, opt-in same-Session STAGE
approval, auxiliary local-connection drain and B0 Restore barriers, with offline
and installed-Codex (`0.144.1` / `0.163.0-alpha.11.1`) mailbox/Fake-TLS evidence.
The [dormant startup/credential handoff root](../product/agent-refactor/mcp-vnext-contract.md#16-dormant-windows-startup-and-credential-handoff-composition)
adds source wiring over the same exclusive Owners/Stores/Runtime, with pending
local authentication and process settlement interfaces, construction without I/O
and Fake regressions. The subsequent dormant
[protected acquisition/process custody adapters](../product/agent-refactor/mcp-vnext-contract.md#17-dormant-protected-acquisition-and-child-process-custody)
reuse Native Owners and P20/P25/P24/P27, existing-only credentials and the fixed
Bridge package inspection plus original SDK child/stdio/exit settlement. Their
constructors perform no OS operations and they have no normal startup consumer.
SOURCE WIRED/Fake evidence never means REAL WINDOWS VERIFIED or FORMAL ADMISSION
PASSED, full AR-R6B completion or AR-R9B prerequisite acceptance.
The subsequent [ordinary-child lifecycle evidence](../product/agent-refactor/mcp-vnext-contract.md#171-windows-ordinary-child-lifecycle-evidence)
proves only temporary Dart subprocess behavior on Windows, including the bounded
SDK empty-environment repair and App/Bridge shutdown over Fake protected resources.
It runs no formal Bridge/private adjacent launcher or production security path;
Linux standing CI cannot replace its independent fixed-target Windows Verifier.
The subsequent [AOT integration](../product/agent-refactor/mcp-vnext-contract.md#172-fixed-adjacent-aot-protocol-integration-without-business-activation)
adds a repeatable local build and joins the formal Bridge to the existing
unavailable seven-tool stdio profile. Windows checks exercise its private
adjacent launcher/EOF and the real Native ABI loader separately; installed Codex
discovers/reconnects to that formal AOT but receives no business authority.
The existing Mailbox/Fake TLS product-root check additionally covers local
Review/Approve and original-key committed recovery after client restart.
This does not close the remaining product or admission gaps below.
[MCP §17.3](../product/agent-refactor/mcp-vnext-contract.md#173-bridge-stdio-settlement-and-remaining-process-bindings)
adds the dormant Bridge stdio entry and joins EOF/explicit close to the original
business/Owner barrier. Actual independent-process public Pairing handoff and
local-I/O/process dependency assembly remain implementation work; protected
acquisition, TLS and formal exposure retain their separate admission gates.
The later [MCP §17.4 public export/import](../product/agent-refactor/mcp-vnext-contract.md#174-independent-process-public-pairing-exportimport)
removes the requirement that the App public-export adapter retain a Bridge Dart
object. Original-request trust/completion exports and existing Bridge import
controls support independent-process delivery with both human actions retained.
The Windows lab uses separate Enrollment custody and Fake Native/P22 public-data
replication. Production delivery UI/transport and local accepted-channel/process
assembly remain incomplete; no production Pairing/security admission follows.
The subsequent [MCP §17.5 runtime assembly](../product/agent-refactor/mcp-vnext-contract.md#175-explicit-runtime-assembly-and-accepted-server-channel-acquisition)
implements explicit App/Bridge dependency assembly, original App child launch and
accepted server-Session acquisition without raw opener placeholders. Separate
Windows processes consume the original public exports and run P26/P15/P8/P9/P10
READ/reconnect/shutdown over Fake Native/TLS/storage. Formal AOT child custody and
its refusal profile are separate evidence. This closes that bounded functional
assembly scope, not full AR-R6B: user-facing public delivery/comparison controls,
pending Enable/Bridge interaction and trusted formal-entry bootstrap/client-stdio
handoff remain product work at that checkpoint; real protected/TLS/native/Windows
admission remains pending. The bounded [MCP §17.6 integration](../product/agent-refactor/mcp-vnext-contract.md#176-single-consumer-child-stdio-and-interruptible-pending-enable)
supplies actual single-consumer forwarding for the SAME App-owned adjacent child,
plus observable/cancellable/expiring pending Enable and fresh-Session acquisition.
Direct and hosted formal-AOT refusal/reconnect execute with installed Codex; separate
Windows App/Bridge processes exercise cancellation/READ/reconnect with simulated
security. No second Bridge or protocol is added. Normal App/client registration,
trusted authenticated AOT bootstrap and public Pairing/comparison UI still remain
non-security product work at that checkpoint; this is not full AR-R6B completion
or activation. The [MCP §17.7 interaction candidate](../product/agent-refactor/mcp-vnext-contract.md#177-first-party-public-handoff-and-pending-connection-controls-candidate)
adds actual App public copy/export and pending Enable/cancel controls plus a
separate injectable Bridge local comparison Widget over the original P27 owners.
Both human decisions remain explicit; no normal startup is activated. Its
Widget/port regressions and successful isolated Windows desktop smoke retain Fake
security and require independent fixed-target Windows verification and review.
This closes only the bounded UI/isolated-functional slice, not full AR-R6B. The
subsequent [MCP §17.8 host/dual-process slice](../product/agent-refactor/mcp-vnext-contract.md#178-independent-bridge-ui-host-and-dual-process-public-pairing-interaction)
supplies the explicit Bridge local UI host (`BridgeUiHost`, one controller,
process/file-lock single instance, one latched drain) plus a real two-window
Windows interaction: App request/export, Bridge import/first confirmation/Proof,
App approval/completion, Bridge import/second confirmation/Pin, and a peer-abort
case that still cannot save a Pin. It retains Fake Native/P22/P23/TLS and executes
no real protected credential, TLS or AOT business bootstrap. Formal AOT business
bootstrap and App/client registration remained non-security product work at that
checkpoint. [MCP §17.9](../product/agent-refactor/mcp-vnext-contract.md#179-trusted-bootstrap-and-lifetime-registration-non-activating)
now supplies executable trusted Bootstrap and non-activating App registration,
plus compiled seven-tool/Review/original-key/Restore evidence with an isolated
EOF-first Codex client patch. The original installed-client failure is retained;
installed 0.144.1 is not replaced or accepted for business shutdown. Discovery is
serialized before business ownership, and contention still rejects. This closes
the bounded non-activation composition slice. MCP §17.10 now supplies explicit
client selection/refusal and serialized-discovery gating; its product-supported
client set remains empty and the patch is validation-only. Supported client delivery,
explicit admitted production-root consumption and security admission remain open.
Actual Windows execution of protected acquisition, production OS process bootstrap/transfer,
admitted App/Bridge channels and Draft #327's short-deadline cancellation
compatibility remain open and require further integration/acceptance. These fixtures and the App/Bridge source
slices do not establish reference-plugin distribution or autonomous
model-selected/Desktop-interactive usage. MCP §17.11 separately adds actual
thread/turn orchestration over the original MCP manager, compiled Bootstrap and
App registration with offline scripted Responses output. Its Windows READ/STAGE,
first-party approval/Review, original-key recovery and turn-lifetime evidence
does not promote the validation-only client or supply production admission.
Independent Windows verification remains necessary for the exact candidate.
These functional/integration gaps are distinct from frozen production
credential/storage/isolation/transport acceptance, AR-R6A/AR-R6B admission and
HOST_STABILITY_HALT. The full exit checklist is not closed by this bounded slice;
no security experiment or production activation is authorized.

The [Agent refactor contract index](../product/agent-refactor/README.md) owns the
focused frozen target contracts. This roadmap owns their stage order; existing
runtime contracts stay active until each scoped implementation is accepted.
The documentation-only checkpoint activates no Runtime, Module, external
authorization, generated Proposal, schema or MCP vNext implementation.

AR-R0's contract checkpoint is delivered. AR-R1's bounded Provider round
normalization, detailed failure bridge, DeepSeek classification and exactly-one
OBS terminal evidence are delivered and accepted: **COMPLETE / CLOSED**.

AR-R2's typed Application capability kernel and AR-R3's bounded Runtime owners/
transient transcript are delivered and accepted: **COMPLETE / CLOSED**.
The earlier AR-R2 final-review-record mismatch documented at AR-R3 activation
is historical; current AGENTS.md treats preceding merged PRs #241/#242 as
accepted without manufacturing a retrospective approval marker.

AR-R4 implements explicit source modules, deterministic layered graph ordering,
finite typed registrars, frozen atomic publication and retained feature storage
compatibility. It is **COMPLETE / CLOSED**, accepted and merged in
[PR #243](https://github.com/duanzhijian200443/shiroha_quiz/pull/243) after
final-head standing CI and independent repair-review closure. Default Agent/prompt/MCP/UI behavior is
retained. AR-R5A durable Proposal/review/atomic writer is **COMPLETE / CLOSED**,
accepted in merged [PR #244](https://github.com/duanzhijian200443/shiroha_quiz/pull/244),
at additive schema v32 with B0 package v2. AR-R5B generated Review UI is
**COMPLETE / CLOSED**, accepted in merged PR #245: one existing app_settings data-owner UUID,
restore-invalidated first-party sessions, module-controlled Inbox/completed
history, structural typed preview/edit, Review Flush/CAS, explicit subset
approval/all-rejected rejection and matching Receipt recovery. The generated-
question contract owns this bounded behavior. Final-target
standing CI and independent semantic review remain gates for new candidates.
AR-R6A has accepted pure-memory TCP core (PR #246) and the frozen TCP security
decision/HOST_STABILITY_HALT (PR #247). P1 non-secret Profile/Grant storage is
accepted in merged PR #248 at v33 under `external-agent-boundary.md` §6, with portable
B0 scrub and raw rollback compatibility. This does not authenticate clients or
enable external business access. P2 strict external historical Origin/v34
compatibility is accepted through merged PR #249 under `generated-question-proposals.md`
§10. P3 adds accepted unpublished Application/Data durable STAGE and narrow reconciliation
under §11 (merged PR #250), using existing v34 Proposal/key authority
and a shared SQLite STAGE/revoke transaction boundary. It adds no real credentials,
pairing UI or transport/Host wiring. P4's accepted unpublished implementation (merged PR #251) adds
shared P3 runtime admission, bounded opaque READ Contexts and exact-scope Target
metadata under external-agent-boundary §3, requiring READ + questionContent and
only the four approved metadata fields. File/Evidence snapshots are empty; no
content read or STAGE authority is inferred. Schema v34/B0 v2 remain unchanged.
P5's accepted unpublished Context-scoped Question search/detail (merged PR #253) is under
external-agent-boundary §3, with scope-first Data keyset selection, strict typed
authority, shared safe projection and current-authority final release. Opaque
QuestionRefs/cursors share P4's unchanged capacity and Context lifetime. Files,
general external Principal, MCP vNext and Host/Transport stay outside this scope.
P6 adds accepted unpublished Application/Data behavior (merged PR #255) for explicitly selected File
Snapshots, RAG-1 lexical retrieval and bounded continuous safe Chunk passages.
File egress independently requires current READ + fileContent + exact File
Scope matching the selected Context Project, plus current verified F1 identity.
Original P4/P5 empty file Contexts are never implicitly upgraded. P4's Registry,
TTL/budgets and RAG-1's Chunker/Index/derived-cache effect authority are reused.
P6's required CI, independent verification and semantic review are accepted with
its merged PR. P7 adds accepted unpublished behavior (merged PR #256) for trusted external
Capability execution and transient typed Receipts over P3-P6, with an exact-Session
execution Context and unchanged original READ reference semantics. P8 is accepted
within its unpublished offline scope through merged PR #258: trusted readiness/
Session entries, ten typed P7 routes and close/drain before runtime replacement.
P9 is accepted through merged PR #260 within its unpublished offline scope under external
boundary §7, with strict versioned bounded framing, opaque untrusted UTF-8 text,
no identity factories or dispatch, and no production wiring. P10's offline
IPC command projection is accepted through merged PR #261 under external boundary
§8: independent business schema v1, authenticated P8 binding before parsing,
ten typed P7 input mappings, operation-specific safe output and unchanged
owning effect/reconciliation/drain authority. Contexts are supplied by trusted
offline P8 composition, with no wire authority factory. P11's trusted local
Profile/Grant settings flow is accepted within its local scope through merged
PR #262 under external boundary §9; §10 records the available historical
CI/Verifier/zero-blocker review evidence and merged-stage acceptance.
It reuses P1 exact READ/STAGE, Scope, separate Egress, revision CAS and B0 gates
at schema v34/package v2. Management configures non-secret rules only; external
clients remain unpaired/disabled. No Credential, Session or Host is published.
P12 is accepted through merged PR #263 under external boundary §10: an unpublished
offline coordinator connects existing opaque Profile references to P0's unique
Principal/PairingState and P4 generation-bound admission, then P8/P7 current
Grant/Scope/Revision/Egress. Synthetic credentials are test-only. Disable/expiry,
revoke, shutdown/owning settlement, SQLite restart and B0 invalidate old runtime
authority while P3 Proposal/original-key reconciliation remains unchanged.
Final CI succeeded and Reviewer APPROVAL closed its offline scope. The final
fixed-target verification was performed by the same review session under explicit
user instruction, not a separate independent Verifier session; §10 links that
disclosed historical exception. It supplies no production pairing/Session/Host.
P13's static readiness package is accepted through merged PR #264 under external
boundary §11 and
[Windows security readiness](../product/agent-refactor/windows-host-security-readiness.md):
production gap/dependency matrix, standard Dart/Windows candidate screening,
isolated-environment authorization checklist and real security/fallback criteria.
P14 (accepted through merged PR #265; auxiliary CI-engineering sub-stage, not part of the frozen P13 experiment
package) makes the External offline regression matrix standing coverage in the
PR contract shards: complete External Application and IPC data-plane suites plus
the repeatedly re-verified widget/Origin/RAG/Agent-config regressions. That is
Linux-offline evidence only and clears no WINDOWS_PENDING item.
P15 is an offline Credential-boundary implementation candidate under external
boundary §12: separate protected association read/CAS/revoke contracts, typed
missing/corrupt/unavailable outcomes and private short-lived verified windows
into the original P0/P12. It retains unique opaque Profile binding, separate
local approval/proof and finite enablement, current P4/P7/P8 authorization and
original SubmissionKey recovery. Tests alone implement memory storage/verification;
no certificate suite, production secure format or Windows adapter is approved.
M1–M4 real acceptance remains WINDOWS_PENDING; G0/X0–X12 remain unapproved.
Existing standing P12/B0 test files carry the new offline cases; P14's 273-file
coverage/omission gate and four shards remain unchanged.
P16's static freeze is accepted in merged PR #267 under external boundary §13
and [Windows security readiness](../product/agent-refactor/windows-host-security-readiness.md) §9:
the certificate/identity model, the single DPAPI-backed External object store,
the cryptographic pairing possession proof and the owner-only Windows
Discovery root, plus the minimal implementation packages and their required
experiment authority. P16 is a static decision only; it implements nothing,
adds no dependency or schema and clears no WINDOWS_PENDING item.
No real Credential/Transport experiment or Host implementation is activated.
P17's bounded documentation amendment corrects X.509 signatures to ASN.1 DER
ECDSA-Sig-Value and retains raw r‖s (64 bytes) for Pairing Proof/Endpoint
Descriptor, with P-256/SHA-256 and credentialIdentity unchanged. Its G0 tiers
allow normal G0-L0 code/compile/offline development, applications for separate
G0-L1 test-only Windows primitive batches and G0-L2 bounded 127.0.0.1 TCP/mTLS
batches without business routes, and retain independent-kernel G0-I for complete
A0–A12 / X0–X12 acceptance. Readiness §§6 and 9.F own exact prerequisites,
evidence classes, local subsets and STOP rules. No real batch is approved here;
BLOCKED_ON_G0 concerns ungranted real experiments/acceptance, not L0 source work.
Local success cannot mark complete A PASS, activate Credential/Host or lift the
permanent primary-host AF_UNIX halt. Security and stability close separately.
Design completion is not
production security or system-stability acceptance and does not start AR-R6B.
No business authorization/writer,
schema, B0 format or Host authority is expanded. Full MCP vNext production
exposure and formal Host integration remain inactive;
real TCP/mTLS is unverified, Transport
is BLOCKED and AR-R6A is NOT_ACCEPTED. HOST_STABILITY_HALT remains active.
AR-R6B and later external implementation activation remain separately governed.
AR-R7 has a bounded source implementation: an independent Runtime opt-in, disabled
by default, reuses complete authorized READ results for one fallback answer under
[Agent Runtime v1 §4](../product/agent-refactor/agent-runtime-v1.md#4-fallback-migration-barrier-and-later-policy).
It adds no external runtime, file-grant transfer, schema or settings activation;
delivery acceptance is owned by its PR/CI/independent review evidence.

**P17's handoff specified Package 1 production-code implementation as the next
work package, with no new general offline authentication design stage.**
The first bounded implementation slices cover the minimal Windows Native
Helper, controlled Win32 memory/handle release, Dart FFI Adapter, already-frozen
versioned object codecs, dedicated DPAPI Credential Store Adapter and
runtime.lock/client.lock single-writer protection, with offline tests and source
guards exercising the real implementation. Split by dependency and reviewable
responsibility; do not require all of Package 1 in one PR. Writing, compiling
and pure offline testing under scoped implementation authority do not depend
on L1 approval. Real DPAPI calls, ACL mutation and test key/certificate generation
stop at their L1 grant boundary; local communication stops at L2. There is no
second Profile, Principal, PairingState or CredentialStore business authority.
The P17 documentation task implemented none of those slices and started no P18.

P18 is the first Package 1 production source slice under
[Windows readiness section 10](../product/agent-refactor/windows-host-security-readiness.md#10-p18-native-helper-and-ffi-foundation):
independent Windows x64 C++17 Helper, versioned C ABI and controlled memory,
known-folder resolution, user-scope DPAPI wrappers and reusable explicit Dart
FFI. Local native compile/export checks and fake-only core/Dart tests are
G0-L0 evidence. Real calls remain LOCAL-L1 PENDING; protected root/store,
certificate issuance, Host and Bridge composition are absent. This slice
changes no P0–P15 authorization, S0, schema, B0 or P9/P10 semantics and clears
no Windows acceptance item. The next separately scoped slice prioritizes
protected file objects, NTFS/owner/DACL/volume/reparse validation and
runtime.lock/client.lock exclusion, then the versioned DPAPI Credential Store.
TRANSPORT remains BLOCKED, AR-R6A NOT_ACCEPTED and HOST_STABILITY_HALT ACTIVE;
no P19, Package 2/3 or AR-R6B is activated by this source delivery.

P19 extends the same inactive helper under
[Windows readiness section 11](../product/agent-refactor/windows-host-security-readiness.md#11-p19-protected-objects-and-single-writer-ownership):
protected-directory creation/validation, parent-bound child handles, Owner/
protected DACL/fixed NTFS/reparse/file identity checks and OS-exclusive App/
Bridge locks with explicit Dart lifetime. Its native Windows compile/import/
export and fake-only core checks join standing CI; no real Windows security
function or Host is activated. Credential Store persistence/CAS, crypto,
publication and runtime composition still require separate scoped work.
LOCAL-L1/G0-I acceptance remains pending and the three halt/acceptance states
above remain unchanged. This source scope does not start P20, Package 2/3 or
AR-R6B.

P20 adds the unactivated production App association backend under
[Windows readiness §12](../product/agent-refactor/windows-host-security-readiness.md#12-p20-protected-app-association-store).
It implements the existing P15 port with strict kind 3 binary encoding,
P18 user-scope DPAPI and P19-owned handle-relative file transactions/CAS.
The Native ABI becomes 3 while retaining P18/P19 call compatibility; standing
offline checks cover the codec, association semantics and injected file failures.
No kind 1/2/4 store, certificate, Discovery, TLS or Host activation is supplied.
P20 is merged; PR #277 records isolated real Windows first-create and
existing-target replacement plus exact DPAPI readback, with no temporary residue.
Production-root, full Dart Store and formal LOCAL-L1/G0-I acceptance remain pending.
HOST_STABILITY_HALT = ACTIVE, TRANSPORT = BLOCKED and AR-R6A = NOT_ACCEPTED.

P21, merged in PR #278, is the inactive Credential / Certificate primitive G0-L0 slice under
[Windows readiness §13](../product/agent-refactor/windows-host-security-readiness.md#13-p21-credential-and-certificate-primitive-candidate-g0-l0-only).
It adds bounded CNG P-256 generation/sign/verify source, explicit ECC-to-PKCS#8
conversion, raw r||s / DER and X.509 structure/vector codecs, strict length-prefixed
kind 1/2/4 objects, and an explicit optional Dart crypto adapter in the same helper.
ABI 3 retains all twelve existing exports and adds three optional crypto symbols.
Compilation, static/source checks and offline/fake vectors prove only G0-L0.
No real key/certificate experiment, store publication, TLS, Discovery, Host,
AR-R6B or production Principal/Session composition is activated. The above
halt/acceptance states remain unchanged; full acceptance requires separate grants.

P22, merged in PR #280, supplies only the inactive Discovery/Pairing Bootstrap Codec G0-L0 candidate
under [Windows readiness §14](../product/agent-refactor/windows-host-security-readiness.md#14-p22-discoverypairing-bootstrap-codec-foundation-g0-l0-only):
strict possession transcript, exchange submission/challenge/proof payloads and
signed endpoint descriptor bytes, with explicit framing, public fixed vectors,
injected digest-signature checks and caller-owned trusted anchor/installation/
leaf-digest/high-water inputs. It neither creates P15 evidence nor reads/writes
actual Discovery/exchange objects. Real signing/issuance, protected publication,
approval/nonce/evidence lifecycle, Pairing, Host/Bridge, Transport and Windows
acceptance remain separately unimplemented/pending. No ABI, P0/P12/P15 state,
P9/P10, schema/B0, S0 or activation gate changes. HOST_STABILITY_HALT = ACTIVE;
TRANSPORT = BLOCKED; AR-R6A = NOT_ACCEPTED.

P23, merged in PR #281, adds the inactive Protected Credential Object Store G0-L0 candidate under
[Windows readiness §15](../product/agent-refactor/windows-host-security-readiness.md#15-p23-protected-credential-object-store-candidate-g0-l0-only):
SOURCE IMPLEMENTED / OFFLINE TESTED fixed kinds 1/2/4, shared owner transaction
exclusion with P20, strict P21 object decoding, P18 DPAPI and Win32
handle-relative publication. ABI 3 adds three optional exports; the original
fifteen and kind 3 association semantics remain compatible. REAL WINDOWS PENDING
and FORMAL ACCEPTANCE PENDING include these new objects; P20's isolated-root
functional result is not extended. Initialization, issuance/rotation, Pairing,
Discovery/exchange I/O, Transport and Host activation remain outside this slice.
HOST_STABILITY_HALT = ACTIVE; TRANSPORT = BLOCKED; AR-R6A = NOT_ACCEPTED.

P24, merged in PR #282, adds the inactive Protected Exchange File-I/O G0-L0 candidate under
[Windows readiness §16](../product/agent-refactor/windows-host-security-readiness.md#16-protected-exchange-file-io-source-candidate-p24-g0-l0-only):
SOURCE IMPLEMENTED / OFFLINE TESTED fixed-kind/ID Native Exchange create/read
and creator-only cleanup beneath the App-created exchange directory, with
strict P22 codec boundaries, bounded 1024/4096/256 caps and a
directory-identity-bound short cross-process quota exclusion. ABI 3 adds three
optional exports; the original eighteen retain their signatures and behavior.
REAL WINDOWS PENDING and FORMAL ACCEPTANCE PENDING include named-mutex
cross-process/cross-session behavior, NTFS/DACL/parent/reparse enforcement and
handle-based deletion; P20's isolated-root functional result is not extended.
Consumption authority (P27), Pairing, Discovery publication, Transport and Host
activation remain outside this slice. HOST_STABILITY_HALT = ACTIVE;
TRANSPORT = BLOCKED; AR-R6A = NOT_ACCEPTED.

P25, merged in PR #283, is an inactive Package 1 implementation candidate, not a new frozen stage,
under [Windows readiness §17](../product/agent-refactor/windows-host-security-readiness.md#17-credential-initialization-and-issuance-foundation-p25-g0-l0-only).
It adds explicit App Issuer/Server initialization, persisted cryptographic
validation, explicit partial-Server recovery and restricted Client leaf issuance.
Same-ticket create-if-missing extends P23 without changing write, object layouts,
P20 semantics or the twenty-one ABI-3 exports. Cross-kind commits remain separate;
unknown commits never report success or trigger rekey. Client issuance supplies
no possession/Pairing/Association evidence. Standing offline coverage uses public
P21 vectors and an independent test-only P-256 verifier. Real Windows security,
certificate/TLS acceptance, Discovery publication, enrollment and production
wiring remain pending. HOST_STABILITY_HALT = ACTIVE; TRANSPORT = BLOCKED;
AR-R6A = NOT_ACCEPTED.

P26 is an inactive Package 1 implementation candidate under
[Windows readiness §18](../product/agent-refactor/windows-host-security-readiness.md#18-protected-discovery-publisher--reader-foundation-p26-g0-l0-only),
not a new frozen stage. On merged P25 (PR #283), it adds fixed protected
Discovery Publisher/Reader Native/FFI and Data adapters, P25-backed signing
state validation, same-ticket kind 1 epoch increment and conditional existing
kind 4 high-water advancement. P22 trust inputs remain independently supplied;
no initial Pin, authorization or production runtime is created. SOURCE
IMPLEMENTED / OFFLINE TESTED applies only to the inactive foundation. Discovery
Windows security/durability, Listener/TLS peer binding, enrollment and G0-I
acceptance remain pending. HOST_STABILITY_HALT = ACTIVE; TRANSPORT = BLOCKED;
AR-R6A = NOT_ACCEPTED.

The retained target is Codex/Claude MCP Bridge → Shiroha External Host →
authenticated and authorized question-bank READ/STAGE services.

P27-E0 adds an inactive identity/content-bound Exchange consumption foundation
under [Windows readiness §16](../product/agent-refactor/windows-host-security-readiness.md#p27-e0-identity-bound-consumption-foundation-inactive-g0-l0-only).
Optional ABI-3 controlled reads retain bounded Owner-bound pins and exact original
bytes; P22 strict decoding precedes delivery, Consume rechecks the same object
and bytes on a protected read/delete handle, and Release never deletes. P24 plain
Read and creator Cleanup stay intact. The source/offline foundation supplies no
P27-I0 sequencing, P15 evidence, Pairing, Association, kind 4 initialization or
runtime activation. Real Windows sharing/deletion/durability and independent
formal acceptance remain pending. HOST_STABILITY_HALT = ACTIVE;
TRANSPORT = BLOCKED; AR-R6A = NOT_ACCEPTED.

P27-I0 completes the inactive Package 1 source/offline integration candidate under
[Windows readiness §19](../product/agent-refactor/windows-host-security-readiness.md#19-p27-pairing-and-package-1-offline-integration-g0-l0-only).
The App/Bridge local action ports coordinate P25 issuance, exact P24/E0 bytes,
D0's two independent comparisons, actual P21-backed possession verification,
existing P15 Approval/CAS/private evidence and P0 `pairedDisabled`, then one
Missing-only kind 4 save. P15 default 30-second behavior remains, with a trusted
bounded Request deadline and a separate 30-second Evidence Window. No alternate
PairingState, Store, authorization, ABI or wire format is introduced. This is
PACKAGE 1 SOURCE IMPLEMENTED / OFFLINE TESTED only: REAL WINDOWS PENDING and
FORMAL ACCEPTANCE PENDING, with no App/Bridge process experience or production
activation claim. AR-R6B and Release remain inactive.

Package 2 adds an inactive source/offline TCP/mTLS candidate under
[Windows readiness section 20](../product/agent-refactor/windows-host-security-readiness.md#20-package-2-tls-and-bounded-host-adapter-g0-l0-only).
Explicit Raw IPv4 accept precedes bounded TLS upgrade; isolated TLS 1.3 contexts,
optional certificate-only crypt32 ABI-3 policy, current protected Association
lookup and separate P15 channel verification precede P0 Session/P9/P10/P8/P7.
Shared candidate reservations and existing owning settlement constrain admission
and output; no business permission, wire/schema or production startup changes.
This remains a source/offline candidate, with no real Windows handshake,
measured native-memory capacity or production Host availability claim.
Package 3 source lifecycle coordination is described below; production Host
and AR-R6B remain inactive. HOST_STABILITY_HALT = ACTIVE;
TRANSPORT = BLOCKED; AR-R6A = NOT_ACCEPTED; REAL WINDOWS PENDING and
FORMAL ACCEPTANCE PENDING. G0-L1, G0-L2 and G0-I each retain their separate
prerequisites and exact user grants.

Package 3 adds the inactive Windows lifecycle/recovery/release source candidate
under [Windows readiness §21](../product/agent-refactor/windows-host-security-readiness.md#21-package-3-lifecycle-and-release-source-candidate-g0-l0-only).
The existing TLS Host owns exact-composition/readiness, shutdown and lock-last
custody through original P8/P27/P15/P12/Association settlement; failed cleanup
retains quarantine. P15 remains revoke authority and P3 remains the sole STAGE
commit/reconciliation owner. Static Native/FFI/export/import and package/PE/
disabled-Bridge checks add no runtime activation. PACKAGE 3 SOURCE IMPLEMENTED /
OFFLINE TESTED is the bounded candidate boundary, with standing CI and independent
review still required. Package 1–3 source integration does not close real TLS,
Windows resources/crash/cross-process/AOT or any full A0–A12 acceptance.
Discovery cleanup safely retains residues; no new deletion ABI or recovery
writer exists. G0-L1/L2/I require their separate grants. HOST_STABILITY_HALT =
ACTIVE; TRANSPORT = BLOCKED; AR-R6A = NOT_ACCEPTED; REAL WINDOWS = PENDING;
FORMAL ACCEPTANCE = PENDING. AR-R6B and production activation remain inactive.

The E5 diagnostic composition under
[readiness E5](../product/agent-refactor/windows-host-security-readiness.md#e5-controlled-diagnostic-admission-composition-g0-l0)
and R6A-B1 unified G0-L1 offline infrastructure under
[readiness R6A-B1](../product/agent-refactor/windows-host-security-readiness.md#r6a-b1-unified-g0-l1-diagnostic-infrastructure-g0-l0)
connect E4 admission/IPC with the same Supervisor, an unlinked zero-crypto
`L1-ADMISSION` Worker candidate, `L1-CRYPTO` owners, `L1-OBJECTS` / `L1-STORE`
isolated diagnostics, `L1-RELEASE` sole-owner settlement and strict per-Trial
operation allowlists (`R6A-B1 L1 UNIFIED SOURCE READY / OFFLINE TESTED`),
remaining unlinked/offline source with all three default runtime gates denied.
Source/Fake readiness does not advance real AR-R6A acceptance. All five G0-L1
trials (`L1-ADMISSION`, `L1-CRYPTO`, `L1-OBJECTS`, `L1-STORE`, `L1-RELEASE`)
remain `DRAFT_NOT_AUTHORIZED` and require separate fixed-target trials,
independent evidence and user grants; no general stage is added.
The [B2 fixed-target preparation boundary](../product/agent-refactor/windows-host-security-readiness.md#r6a-b2-fixed-target-preparation-boundary-g0-l0)
extends those same templates with artifact, resource, recovery and evidence
requirements. Real Admission remains blocked by the absent fixed executable
composition and external crash-custody/evidence handoff, as well as unselected
device/budgets and independent target approval. No default denial is lifted;
preparation does not advance real acceptance or grant the next trial.
The [B2-R1 source amendment](../product/agent-refactor/windows-host-security-readiness.md#b2-r1-admission-wiring-amendment-g0-l0)
adds closed diagnostic entry candidates plus measurement, sole-creator custody
and evidence interfaces with Fake end-to-end coverage. Actual independent OS
custody/retention remains blocked; no third process/service or live authority
is introduced, and real acceptance is unchanged.
The [B2-R2 adapter completion](../product/agent-refactor/windows-host-security-readiness.md#b2-r2-batch-custodian-and-windows-admission-adapters-g0-l0)
adds the per-batch Custodian candidate, compile-only Windows identity/pin and
persistent evidence adapters, nine-field three-process resource limits and
hard OS call bounds with Fake crash-window verification (**B2 WINDOWS ADMISSION
SOURCE REVIEWABLE / OFFLINE TESTED**). All runtime gates remain closed and all
five L1 trials remain `DRAFT_NOT_AUTHORIZED` pending user target selection and
per-batch authorization.

The [Trial 1A controlled-entry candidate](../product/agent-refactor/windows-host-acceptance-preparation.md#trial-1a-final-readiness-and-one-consolidated-authorization-application)
now supplies the typed real Windows invocation, existing bounded human UI,
post-launch identity binding, R2 exclusive spent-permit anti-replay and complete
observation/operation/settlement budgets over the same S1/Entry/Pin source.
Its source/offline ceiling is **TRIAL1A REAL ENTRY SOURCE IMPLEMENTED / OFFLINE
VERIFIED** after passing checks; the fully linked diagnostic entry DLL is never
loaded/invoked by L0. It adds an atomic process bootstrap, distinct mapped-image
file pin check and retained final-result custody; original legacy/public denials and
all real/formal acceptance gates remain unchanged. The current
development computer is selected only as the proposed 1A device; exact private
target selections, independent evidence and a one-time user grant remain pending.
No new general infrastructure stage or Trial 1B/other L1 scope is added.

Use namespaced AR-R identifiers to distinguish this route from historical
R1-R8 typed-core stages:

```text
AR-R0 contract -> AR-R1 Provider -> AR-R2 capability -> AR-R3 Runtime/transcript
-> AR-R4 modules -> AR-R5A durable Proposal
                   -> AR-R5B minimal Review UI ----+
                   -> AR-R6A external Host/IPC ----+-> AR-R6B Tools-only MCP MVP
-> AR-R7 bounded READ fallback -> AR-R8 Assistant decomposition
-> AR-R9A optional Resources/Prompts; AR-R9B independent Codex reference package
```

AR-R7 requires AR-R3. Its separately authorized, default-disabled source opt-in
can be delivered independently of external MVP; it grants no external activation.
AR-R8's separately authorized Assistant controller/artifact source decomposition
likewise has a bounded [source contract](../product/agent-refactor/assistant-artifacts.md).
It preserves existing UI/actions and single state ownership; source delivery
does not close AR-R6B production admission, installed-client/runtime acceptance,
or any Windows Host/security experiment prerequisite.
AR-R9B requires AR-R6B, not AR-R9A. Execution is serial by default. The baseline estimate
is 13 PRs, not a hard cap; independently reviewable boundaries may require more.
Provider normalization must preserve current fallback policy. New durable
Proposal and external authorization storage have separate additive schema/B0
checkpoints. Minimal generated Review precedes MCP MVP; Assistant-wide cleanup
does not. Context TTL, validation of the selected Windows P0 IPC candidate under
the [external boundary](../product/agent-refactor/external-agent-boundary.md), and
reference-package platform/version choices close their bounded
implementation-spike checkpoints before publication.

## Current follow-up backlog

This table is the repository-level status authority for cross-stage work that is
not yet CLOSED. Design notes outside the repository may provide UI/detail
context, but they do not change implementation status by themselves.

| ID | Status | Current evidence / next scope |
|---|---|---|
| **ANDROID-HTTP-MCP-V1** | H3 SOURCE IMPLEMENTED | [Focused contract](../product/agent-refactor/android-http-mcp-v1.md). The default Android App exposes eleven Profile 3 tools through private-LAN TLS 1.3 during user-enabled access. H3 adds per-client generation consent, existing local Review and optional direct saving, with proposal status queried by original key. Background and lock-screen continuation remain limited to question READ. H3 physical-device acceptance is tracked separately. |
| **ANDROID-DEVICE-ACCESS-V0** | FROZEN HISTORICAL BASELINE (NOT RETIRED) | [Focused contract](../product/agent-refactor/android-device-access-v0.md): legacy local `SHAD` / Link route is frozen as a historical baseline and superseded as mainline by `ANDROID-HTTP-MCP-V1`; existing code, offline suites, and selected-device seven-tool loop evidence remain preserved until H2/H3 acceptance closes and formal retirement is authorized. |
| **IMPORT-UX-1** | COMPLETE | Document import selects the real QuestionBank before parsing, silently remembers the target, freezes `bankName`/`folderName` per task and PDF batch, and confirms frozen targets in Review without renaming. Optional default-off perfect-score auto commit accepts only clean typedV2 RD0 snapshots through the existing typed lease/CAS writer, with manual Review fallback. `bankName` remains globally unique; no bankId, duplicate-name support, legacy backfill, AI classification, or schema change. |
| **ARCH-EXAM-GENERATION-LIFETIME** | BACKLOG / HARDENING | Random mock-exam selection still happens before the final `ExamMutationCommand.createExamPaper` mutation lease. The durable create is gated; full selection-to-create lifetime ownership remains a low-risk hardening item. |
| **UI-RWD-1** | PARTIAL | Shared `contentMaxWidth` constraints and Assistant/File Library breakpoints are retained. The bounded U1 responsive increment preserves active workspace/composer and Library search/view state across breakpoints, and bounds compact folder navigation with scrolling (U1 IA §4.5). App-wide policy and real-window/device acceptance remain open; this is not whole-UI closure. |
| **P6-ACT-1** | COMPLETE | P6-ACT-1 introduced bank-scoped ordinary-user activation from the BankDetail surface through explicit LibraryFile selection into the existing P6 matching/review/typed-answer authority. ANSWER-COMP supersedes the whole-bank menu with selected-set full `ExplicitQuestionScope` activation; the ProjectScope entry surface remains unactivated. |
| **P6-ACT-2** | COMPLETE | P6-ACT-2 added bank-scoped explicit direct external-file acquisition through existing File Library ingestion, deterministic F1 parsing, explicit scanned-PDF OCR confirmation when required, and the existing P6 matching/review/typed-answer authority. ANSWER-COMP now reuses this source flow for selected-set full `ExplicitQuestionScope` activation; ProjectScope entry, image OCR activation and automatic OCR remain out of scope. |
| **P6-SV** | COMPLETE | Explicit original-source verification is delivered end to end. SV-C1 added the read-only inspection authority that verifies managed bytes against LibraryFile size/SHA-256 and binds one stable current ParsedArtifact generation (PR #197). SV-A made every P6 `fill` and `replace` start `required` and demand an explicit `verifySource(candidateId, inspection)` before an opaque, session-issued, once-claimable confirmation may reach the existing typed answer authority (PR #198). SV-C2 added the read-only in-app original source viewer (PR #199) and SV-B wired inspection -> explicit verification -> confirmation into the Review surface through the composition root (PR #200). Viewing never verifies; a missing inspection service keeps Review readable while every write stays closed; each review transition revokes older snapshots. No schema change and no second answer writer. This row records merged implementation evidence only: an independent closure review over PRs #197-#200 is still outstanding, so the group is not recorded as CLOSED / FROZEN. |
| **P6-SV-D** | DEFERRED | In-app source verification renders `application/pdf`, `text/plain`, `text/markdown` and `image/*` only. DOCX and unknown MIME types never fall back to extracted text, so their candidates stay `required` and cannot be committed through P6. Extending coverage, or recording a product decision to keep those sources review-only, needs its own scope and authorization. |
| **ZIP-BUNDLE-1** | LEGACY ROUTE IMPLEMENTED / MODERNIZATION DEFERRED | Text Direct Read already accepts `.zip` through `ZipDocumentAdapter` (Markdown/TXT/images and relative image resolution). F1 `ParsedArtifact` generation still rejects ZIP as `unsupportedRoute`; follow-up work is lifecycle/asset/admission modernization, not a greenfield ZIP implementation. |
| **BANK-PKG-1** | Local source implemented; system-picker/App acceptance pending | Data management admits local [.shiroha-content question snapshots](../product/agent-refactor/unified-access-and-content-exchange-v1.md#s16) into typed ImportTask Review with v39 local recovery receipts and atomic QuestionSet commit. |
| **ANSWER-COMP-P0** | COMPLETE / FROZEN | Docs-only design authority is frozen in `docs/architecture/answer-completion-question-sets.md`. It defines durable ImportedQuestionSet identity, strict document_v4 seed metadata, QuestionRepository-owned atomic membership commit, consistent Answer Completion queries, full-set P6 ExplicitQuestionScope activation, single-question P7 reuse, and the “补充答案 → 待补答案” secondary UI. Production implementation continued through the ANSWER-ENTRY-GUARD, D0, and D1 stages below. |
| **ANSWER-ENTRY-GUARD** | COMPLETE | Typed questions can no longer enter the legacy `answerSingleQuestion` AI path: the old-editor entry is gated by an Application typed-aware route decision on the real persisted `storageId`, with the defensive editor check retained; the valid legacy AI answer/explanation path remains usable. Merged as PR #182. |
| **ANSWER-COMP-D0** | COMPLETE | Domain/Application contracts plus the strict document seed codec are frozen: `ImportedQuestionSet` / `ImportedQuestionSetItem` value contracts, the reserved `_questionSetCaptureV1` exact-key envelope with a non-normalizing decoder, and safe fixed failures. No schema, runtime seed persistence, dispatch, or UI. Merged as PR #184. |
| **ANSWER-COMP-D1** | COMPLETE | Additive v28 schema implements the frozen durable relation: `imported_question_sets` / `imported_question_set_items`, composite primary key, both unique shapes, position CHECK, cascade foreign keys, bank lookup index, and the required cross-bank, bank-move detach, empty-set cleanup, and bank-immutability triggers, with a strict schema validator and an additive v27 → v28 migration that never backfills. D1 itself added no QuestionSet writer, query, dispatch, or UI. Later stages are recorded below. |
| **ANSWER-COMP-B0** | COMPLETE | Whole backup/restore preserves set identity, ordered membership and soft provenance, validates the v28 schema/relationship constraints, and rejects invalid relations. Standing contract coverage includes `test/backup/answer_completion_backup_test.dart`. |
| **ANSWER-COMP-I0a / I0b / I0c** | COMPLETE | New document intake captures strict `document_v4` metadata through diagnostics, Review and retry; historical v3 remains ungrouped. QuestionRepository owns typed/legacy atomic Question + set/member + task completion writes. Top-level documents dispatch independently; multi-file intake requires an existing bank, single-file proposed banks remain compatible, ZIP stays one task, and image/clipboard entries create no seed. Q0/U0/P6/P7 activation is recorded in the rows below. |
| **ANSWER-COMP-Q0 / U0** | COMPLETE | Merged as PR #190. One Application read projection answers the Answer Completion queue and imported-set detail: per-set pending/unsupported/completed category with total/answered/missing counts, ungrouped questions kept separate, and eligibility distinguishing missing/answered/legacy/corrupt members. All of it is read in one short transaction, and Presentation consumes only that projection. No schema change. |
| **ANSWER-COMP-P6 / P7** | COMPLETE | Merged as PR #190. A selected complete set activates the existing P6 authority through a full-set `ExplicitQuestionScope` whose membership is revalidated when the supplemental session binds; a single typed question reuses the existing P7 generation/review/commit boundary through a transient review surface. No second answer write path, no persisted candidate state, no new provider call site. ANSWER-COMP-V0 and ANSWER-COMP-CL are COMPLETE. |
| **ANSWER-COMP-V0** | COMPLETE | Focused deterministic acceptance covers import rollback, seed lifecycle, B0 validation, committed-set lifecycle, coherent query races, full-set P6 and single-question P7/legacy entry boundaries. Authoritative tests and the requirement map live in `test/answer_completion_v0_acceptance.md`; core suites run as standing PR contracts. |
| **ANSWER-COMP-CL** | COMPLETE | Answer Completion v0 — CLOSED / FROZEN. At closure the runtime used v28, and the focused contract and repository architecture agreed on durable grouping, import ownership, query consistency and the original P6/P7 activation. No typed-admission R1, stable bank ID, batch AI or RAG-2 activation. |
| **TYPED-ADMISSION-R1** | PLANNED / HARDENING | `OcrTypedCandidateGate` remains batch-wide all-or-nothing. A future bounded refactor may reduce one question's structural-admission failure blast radius without weakening fail-closed semantics. |
| **HOME-TRAINING-V3** | PARTIAL | Frozen contract `SHIROHA-HOME-TRAINING-IPF-V3` lives at `docs/product/home-training-v3.md`. P0–P4b and B1–B4 are merged; accepted AR-R5A advances the global runtime to v32 without changing the v31 ImportTask event contract. PR #230 (B2), #232 (B3/I1) and #234 (B4/I2) are historical merged deliveries. B5 implements P10a/P10b/I3: facade-backed TaskCenter UI, shared production query/command/retry injection, safe Home badge and exact-target review/file-selection bridges. CP3 composition is implemented; acceptance requires final-head/current-target CI and independent Reviewer evidence. B6 removes PlanConfigScreen and its default route from the bank-scoped compatibility card. CP4, including real-device visual acceptance, remains pending. No persistent task-package completion markers are required. Normal delegated handoffs stay in active context; explicit Automation may keep non-authoritative PR-body resume state. Exact execution history is Git/PR/CI/Reviewer. StudyPlan remains the single global ActiveStudyPlan, independent of TrainingContent. |
| **RAG-2** | OFFLINE CORE | Explicit semantic search over current F1 chunks with an injected encoder. Product retrieval defaults to RAG-1. A real encoder and persistent semantic index are deferred. |
| **RAG-3** | DEFERRED | Hybrid retrieval and reranking. |

Status rules:

- **COMPLETE / CLOSED / FROZEN** means the scoped contract and required
  acceptance are closed; later work must be a new scope.
- **PARTIAL** means production pieces exist but the roadmap acceptance is not
  complete.
- **PLANNED / BACKLOG / DEFERRED** means no automatic activation. A separate
  task/authorization is required.
- Legacy functionality may remain supported even when its modern lifecycle
  integration is deferred; such work must be described as modernization rather
  than “not implemented”.
- When a merged PR materially changes one of these statuses, update this file
  in the same PR or an immediate documentation-only follow-up.

## 1. Product/architecture direction

Shiroha now grows around three stable layers:

```text
Typed Learning Core
  QuestionDraftV2 / RichContent / ReviewSession / PersistedQuestion
        |
        v
Learning Asset Layer
  LibraryFile / ParsedArtifact / Project
        |
        v
Intelligence & Access Layer
  Application Tools / Built-in Agent / MCP / Approval Write
```

The goal is expansion around the typed core, not another repository-wide refactor.

## 2. Canonical stage sequence

| Stage | Goal | Primary deliverable | Schema expectation |
|---|---|---|---|
| **N0** | Architecture contract synchronization | `ARCHITECTURE.md`, ADRs, this roadmap, stale-baseline markers | unchanged (v15) |
| **U0** | Information-architecture design freeze | Navigation/entry-point contract only; no fake Project data model | unchanged |
| **F0** | File Library foundation | `LibraryFile`, managed storage, ingestion lifecycle, metadata | additive migration candidate |
| **J0-P0** | Bank identity decision | Decide `bank_name` compatibility vs additive stable `bankId` registry | decision only unless separately approved |
| **J0** | Project v0 | Optional Project plus file/bank references; no file duplication | additive migration candidate |
| **U1** | Information-architecture migration | Replace the primary Subject-library navigation role with Project-aware UI while retaining compatibility surfaces | normally unchanged beyond F0/J0 |
| **B0** | Whole backup/restore foundation | Versioned ZIP-compatible `.shiroha` package: sanitized DB snapshot + managed LibraryFile bytes; B0 v0 CLOSED / FROZEN | unchanged (B0 introduced no schema migration) |
| **C0** | Conversation foundation | Persistent Conversation/User Message history and Conversation-level File context | additive v19 |
| **T0** | Application Tool Layer | Reusable query/service facade shared by UI, Agent and MCP | unchanged |
| **M0** | MCP v0 | Implement the existing exactly-six-tool `READ_ONLY` contract | unchanged |
| **A0** | Built-in Agent v0 | Supported configured provider + optional provider-native Web + local read tools | unchanged |
| **W0** | Safe Agent write | Draft/Stage -> Review -> explicit user approval -> application command -> typed persistence | preferably unchanged |
| **S0** | Secure credential storage | Move provider credentials out of SQLite into a bounded secure credential seam; keep runtime schema v20 | unchanged (v20) |
| **F1** | Parsed Artifact lifecycle | Reparse/version/cache identity needed by P6/Agent/RAG; split into F1-P0..F1-CL sub-stages | additive v20 implemented in F1-D1 |
| **P6** | Supplemental-answer matching | Produce supplemental `AnswerCandidate` values from files; do not invent a new write path | preferably unchanged |
| **P7** | AI answer candidates | Produce AI `AnswerCandidate` values; confirmation uses the same answer command boundary | unchanged |
| **RAG-1** | Local lexical retrieval | verified F1 chunks, v21 FTS5 cache, Application seam, transient Agent egress grant | additive v21 |
| **RAG-2** | Offline semantic retrieval | Invocation-local exact ranking and verified lexical fallback | unchanged |
| **RAG-3** | Hybrid retrieval | hybrid ranking and reranking | deferred |
| **Future** | Platform/ecosystem expansion | Windows workbench, HarmonyOS, LAN/sync, MCP v1+ | later |

F1 is intentionally not a hard prerequisite for J0. F0 can establish original-file identity/storage first; deeper artifact persistence is introduced when a concrete use case (reparse, P6, Agent file analysis or RAG) requires it.

## 3. N0 completion contract

N0 is documentation/contract work only. It must not change production Dart code, schema, packages or runtime behavior.

N0 is complete when:

- repository-wide layering in `ARCHITECTURE.md` matches the post-R8 code direction;
- `AGENTS.md` no longer tells new work to preserve the obsolete `UI -> Service -> Repository` rule;
- accepted asset and Agent/MCP boundaries are captured in ADRs;
- R0-era baseline documents are clearly marked historical when they contain obsolete current-state facts;
- Bank identity is explicitly recorded as a J0 prerequisite decision, not silently solved during N0.

## 4. Stage invariants

### F0 — File Library

Must establish:

```text
external file
  -> FileIngestionService / equivalent application boundary
  -> app-managed storage
  -> LibraryFile metadata + fileId
```

Rules:

- original bytes are long-lived user assets;
- SQLite does not store the original file as a blob;
- durable identity uses `fileId` + managed storage key/relative identity, not absolute paths;
- importing a file into a question bank is one possible action, not the file's lifecycle owner;
- deleting/replacing a ParsedArtifact does not delete confirmed questions;
- no full artifact-history framework is required in F0.

F0.1 adds flat, manual File Library Folder classification through additive v18
metadata/relation tables. A file has at most one Folder; unclassified is the
absence of a relation; Folder and Project relations remain independent.

### J0 — Project

Project is an optional long-lived learning context, not a mandatory folder.

Recommended relation shape:

```text
Project
  <- project_files -> LibraryFile
  <- project_banks -> QuestionBank identity
```

Rules:

- one file may be referenced by multiple Projects without duplicating bytes;
- unassigned assets remain valid (`projectId = null` / Unclassified UX);
- existing subject/folder data is retained until a separately authorized migration;
- do not add `library_files.project_id` as the only ownership relation.

### J0-P0 — Bank identity decision

Before persisting Project-to-bank relations, explicitly choose one bounded strategy:

A. use current `bank_name` as a temporary compatibility relation and record migration debt; or

B. add a stable `bank_registry`/`bankId` identity while keeping current `bank_name` compatibility projection.

Choose B only if it can remain additive and does not reopen QuestionList/Practice/WrongBook typed architecture. Otherwise choose A and defer the identity migration.

### B0 — `.shiroha` Backup / Restore

B0 v0 is CLOSED / FROZEN. `docs/architecture/b0-shiroha-backup-restore.md`
is the canonical authority. B0 packages the sanitized SQLite snapshot plus
managed `LibraryFile` original bytes behind `packageVersion = 1` and
independent SQLite `schemaVersion`; B0-D0 through B0-CL are COMPLETE.

Frozen stage graph:

```text
B0-P0 Contract Freeze -> B0-D0 Package / Manifest Core -> B0-E0 Export
  -> B0-I0 Whole Restore + Rollback -> B0-U0 Minimal UI
  -> B0-V0 Round-trip / corruption acceptance -> B0-CL Closure
```

B0 v0 closed on SQLite schema v23. Restore upgrades staged databases through
the existing `DatabaseHelper` migration chain.

### T0 — Application Tool Layer

Do not start by wrapping repositories in MCP handlers.

Implement reusable application semantics first, e.g. query/command services or a tool facade. Presentation adapters should receive safe DTOs, not repository maps.

### M0 — MCP v0

M0 implements `docs/architecture/mcp-v0-contract.md` as written. v0 stays exactly six read-only tools:

- `list_question_banks`;
- `get_study_overview`;
- `get_due_review_summary`;
- `search_questions`;
- `get_question_detail`;
- `get_weak_questions`.

Do not add File/Project tools to `mcp.study.v0`. They belong in a later contract/version.

### C0 — Conversation foundation

C0 adds a dedicated `ConversationService`, v19 Conversation/Message/File
relations, and real history navigation. New Conversation remains transient
until the first valid User Message; first persistence and all later append or
attachment recency mutations are transactional. Message ordering uses an
explicit per-conversation sequence.

Learning Space deletion preserves history through `SET NULL` without changing
the scope to Global. File context is independent of Project and Folder
membership and never owns file bytes. Bank attachment remains deferred because
the compatibility `bank_name` is not stable durable identity.

C0 does not add Provider, Agent, Web, RAG, MCP tools, or a fake Assistant reply.
It exposes only the additive Assistant-message seam needed by A0.

### A0 — Built-in Agent

A0 is complete. The Agent calls the same application query/tool layer as
UI/MCP, but does not route through MCP transport.

A0 closes the following bounded read-side behavior:

```text
conversation
+ provider-native Web (when enabled and supported)
+ Shiroha read tools
```

The current provider/model allowlist and runtime limits remain implementation
parameters rather than canonical roadmap commitments. The complete current A0
contract and accepted limitations are recorded in
`docs/product/A0 Built-in Agent v0.md`.

A0 does not include destructive writes or a generic Agent framework.

### W0 — Safe write

W0 is COMPLETE. Its first capability is frozen as a Built-in Agent proposal to
fill a missing answer on an existing typed question. The Agent may stage only
`null -> structurally non-empty` answer proposals; existing manual typed-answer
repair retains its replace and clear semantics through the shared typed
persistence authority.

Permission model:

```text
READ        autonomous inside granted scope
DRAFT/STAGE proposal only
COMMIT      explicit user approval
DESTRUCTIVE extra approval or unavailable
```

Agent/MCP never call SQLite directly. Formal question creation/answer mutation must converge on typed application commands and existing typed persistence semantics.

Proposal staging must complete scope/target admission before loading or
returning preview-visible target content. Learning Space staging uses the
current Project and current name-based `project_banks` relation as compatibility
authority. Unauthorized and nonexistent targets share a safe non-enumerating
failure boundary.

COMMIT requires an explicit Presentation approval bound to one exact transient
proposal. One dedicated data-layer transaction must revalidate the source
Conversation/User Message, scope, current Project relation, target bank, full
typed-draft compare-and-set and formal typed write. Application must not compose
independent repository checks and call them atomic. W0 adds no schema migration
and does not expand MCP v0.

Deterministic proposal fingerprints deduplicate semantic replay. Each source
User turn has at most one active/pending write proposal; a different payload
creates a new identity and supersedes the older active proposal.

W0 is COMPLETE. The W0-CL canonical closure checkpoint confirmed focused
verification, semantic review and no unresolved P0/P1/P2 findings, and did not
automatically activate F1, P6 or P7.

See `docs/product/W0 Safe Agent Write.md`.

### S0 — Secure credential storage

S0 moves AI/OCR/Agent provider credentials out of SQLite plaintext into a
bounded secure credential seam. The secure store is the sole credential
authority; SQLite keeps non-secret engine metadata only (legacy plaintext
exists only as migration retry input until migration DONE). S0-P0 (canonical
contract), S0-D0 (core seam), and S0-D1 (real secure adapter,
flutter_secure_storage dependency gate user-authorized), S0-D2 (legacy
migration + production wiring), and S0-CL (closure) are COMPLETE. S0 Secure
Credential Storage is COMPLETE. Runtime schema stays v20; no UI, Agent, MCP,
F1, or P6/P7/RAG changes are included.

See `docs/architecture/s0-secure-credential-storage.md`.

### F1 — Parsed Artifact lifecycle

F1-P0 is COMPLETE and wrote canonical documents only; it implemented no
production code, tests, or schema migration. F1-D0 (ParsedArtifact domain and
codecs), F1-D1 (v20 parsed artifact persistence), and F1-A1 (Application
lifecycle seam and orchestration) are also COMPLETE. F1-I1 (deterministic
production generation adapter for `pdf_text`/`docx_text`/`txt`/`markdown`)
is COMPLETE and reuses the existing parser truth. F1-I2 (explicit
`ocr_pdf`/`ocr_image` ParsedArtifact generation through
`OcrDocumentClient -> OcrSourceDocumentAdapter`) is COMPLETE with offline/mock
testing only; `auto` never triggers OCR, and the question OCR pipeline is not
part of artifact generation. F1-CL is COMPLETE: focused verification PASS,
final full semantic review APPROVE, closure repair merged via PR #65, and no
open P0/P1/P2/P3 findings. F1 Parsed Artifact Lifecycle v0 is COMPLETE.
P6, UI, Agent, and MCP stages were NOT STARTED at F1-CL. There is no UI,
Agent, or MCP activation.

Frozen stage graph:

```text
F1-P0 -> F1-D0 -> F1-D1 -> F1-A1 -> F1-I1 -> F1-I2 -> F1-CL
```

Schema history: F1-D1 implemented the additive v20 artifact tables without
modifying earlier tables. RAG-1 later raises the current runtime schema to v21;
see `rag1-project-retrieval.md`.

Governance:

- all F1 stages are `SERIAL`; a checkpoint must complete and freeze before the
  next stage starts, and later stages never auto-activate;
- F1-CL is the closure point: focused verification followed by the final full
  semantic review;
- mid-stage review escalation is allowed only for a truly unresolved Class C
  decision or still-unfrozen schema/CAS semantics;
- there is no F1-U; UI entry/redesign remains deferred.

See `docs/architecture/f1-parsed-artifact-lifecycle.md`.

### P6/P7 — Answer candidate producers

P6 is currently shelved at the ordinary UI entry; its producer code remains
retained. P7 remains the active Answer Completion producer. Historical stage
completion below does not reopen the P6 product entry.

The long-term shared shape is:

```text
Manual / Supplemental file / AI
              |
              v
       AnswerCandidate
              |
              v
       Preview / Review
              |
        user confirmation
              |
              v
 AnswerRepairCommandService (or equivalent application command)
              |
              v
      typed answer mutation
```

P6/P7 must not each create their own database-write protocol.

The frozen P6 contract is
`docs/architecture/p6-supplemental-answer-matching.md`. P6-P0 through P6-V0
are COMPLETE, and the P6 write path reuses the existing typed answer mutation
authority rather than creating a second answer writer. P7-P0 froze the
focused P7 v0 contract in `docs/architecture/p7-ai-answer-candidates.md` and
is COMPLETE (docs-only); P7-D0a, P7-D0b, P7-D1, P7-I0, P7-C0, P7-U0, and
P7-V0 are COMPLETE, P7-CL is COMPLETE, and P7 v0 is CLOSED / FROZEN.

### SPL-1 — StudyPlan Agent Tool

SPL-1-P0 froze the focused canonical contract in
`docs/product/SPL-1 StudyPlan Agent Tool v0.md`; SPL-1-P0 is docs-only and
COMPLETE. SPL-1-D0 (domain types, transient draft lifecycle, planning and
producer-neutral candidate read seams, deterministic preview, and the
read-only data implementation) is COMPLETE. SPL-1-D1 (schema v22, durable
ActiveStudyPlan persistence, formal adoption command, durable CAS, stop
command, source-turn/scope revalidation, and focused tests) is COMPLETE.
SPL-1-I0 (Built-in Agent `propose_study_plan` tool catalog and dispatcher,
runtime source-turn authority injection, deterministic allowlist tool result,
production fresh ID wiring, and Assistant typed proposal card / explicit
adoption / replacement confirmation / reject Presentation) is COMPLETE.
SPL-1-U0 (Today / 特训 real plan surface, deterministic dynamic selection
service, exact-order typed/legacy materialization seam, non-preview
PracticePage prepared-session path, and exact-planId stop CAS) is COMPLETE.
SPL-1-V0 (focused acceptance over the real production chain — proposal
staging, explicit adoption, transient-vs-durable restart, provenance-vs-
ownership, live dynamic selection, non-preview Practice path, typed/legacy
materialization, replacement/stop CAS, advisory states, and frozen
Agent/MCP/schema catalogs — on synthetic SQLite with zero production code
changes) is COMPLETE. SPL-1-CL (canonical closure / freeze of the SPL-1 v0
contract and capability, docs-only) is COMPLETE. SPL-1 StudyPlan Agent Tool
v0 is CLOSED / FROZEN. Its durable persistence stage used schema v22.
SPL-1 follow-up roadmap items do not auto-start.

The frozen capability chain is:

```text
real learning state
-> Built-in Agent planning
-> propose_study_plan
-> Application validation
-> transient StudyPlanDraft
-> deterministic preview
-> explicit user adoption
-> durable ActiveStudyPlan (exactly one global singleton)
-> Today / 特训 dynamic selection
```

Frozen boundaries:

- StudyPlan is a strategy/selection layer above the existing review/FSRS
  semantics; adoption and selection change zero review state, and mastery is
  not terminal (mastered questions remain selectable when due/weak per live
  FSRS state; `masteryReached` is advisory only).
- The Agent stages only a bounded plan draft; only explicit user adoption
  through an Application command with a durable transaction-level
  compare-and-set may persist the single ActiveStudyPlan. Chat text is never
  adoption.
- `propose_study_plan` is a separate Built-in-Agent catalog; the exactly-six
  A0 read-tool catalog and the exactly-six MCP v0 contract remain unchanged.
- Drafts are transient and bind runtime-injected source
  Conversation/User Message/scope; adoption revalidates source-turn validity
  and scope admission; the adopted plan is not Project-owned.
- v0 is one global ActiveStudyPlan with one-bank scope; `horizonDays` is
  advisory guidance only; no automatic expiry/deactivation.
- The legacy StudyPlanBank / StudyPlanBankCatalog / PlanConfigScreen quota
  terminology is untouched.
- Selection is dynamic policy over live candidates (producer-neutral
  `StudyPlanCandidate`, ordered due/weak/new pools, mandatory dedup,
  deterministic priority order) with no persisted question-id list.

See `docs/product/SPL-1 StudyPlan Agent Tool v0.md`.

## 5. Explicit non-goals for this roadmap

Until separately authorized:

- no R9-style global refactor;
- no physical retirement of legitimate V1 compatibility rows/readers;
- no mandatory Project assignment for files/banks;
- no original file blobs in SQLite;
- no durable absolute paths as file identity;
- no built-in Agent -> MCP self-call;
- no MCP v0 scope expansion;
- no autonomous destructive Agent writes;
- no user-facing standalone "RAG knowledge base" product object;
- no simultaneous F0 + J0 + Agent + UI + schema mega-stage.

## 6. Documentation authority

- `ARCHITECTURE.md` is the current repository-wide boundary.
- ADRs under `docs/architecture/adr-*` record accepted architecture decisions.
- This file is the canonical project stage/status roadmap.
- `mcp-v0-contract.md` remains the authority for MCP v0 semantics.
- `docs/product/W0 Safe Agent Write.md` is the focused W0 write-boundary
  authority.
- R7/R8 focused documents remain the authority for frozen typed persistence/consumer invariants.
- `docs/architecture/f1-parsed-artifact-lifecycle.md` is the focused F1
  authority.
- `docs/architecture/p6-supplemental-answer-matching.md` is the focused P6
  authority.
- `docs/architecture/b0-shiroha-backup-restore.md` is the focused B0
  `.shiroha` backup/restore authority.
- `docs/architecture/p7-ai-answer-candidates.md` is the focused P7
  authority.
- `docs/product/SPL-1 StudyPlan Agent Tool v0.md` is the focused SPL-1
  StudyPlan authority.
- R0-era files marked historical describe the migration origin, not the current runtime state.

## Current Today Presentation amendment

The Today refresh replaced the historical three-mode layout with a scrolling
dashboard and a detail screen for the single active StudyPlan.
[Today refresh](../product/today-home-refresh-freeze.md)

Today offers separate Practice actions for new questions from the current
TrainingContent and due reviews in the selected Category. The Home calendar,
weekly activity chart and study-duration summary are retired. Shiroha V1
retired the user-visible MockExam entry, including the Home route to
`MockCenterScreen`. [Home Training V3 §1.6](../product/home-training-v3.md#16-今日首页-ui-范围修订2026-10-06)

StudyActivity still records time and supports weekly aggregation. The internal
MockExam implementation, exam history, grading data and persistence are retained,
as are singleton StudyPlan selection/adoption/stop, import/task, Assistant/Profile,
normal grading/FSRS and typed authority.
New statistics, multi-plan previews and full plan management remain deferred.
