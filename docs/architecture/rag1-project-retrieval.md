# RAG-1 Local Lexical Retrieval Contract

Status: **Canonical RAG-1 v0 contract. RAG-1 is COMPLETE.**

The [Agent refactor index](../product/agent-refactor/README.md) defines a frozen
external-generation target, not an activated retrieval surface. This contract
continues to own verified source/cache behavior and Built-in Provider-bound
per-turn egress. External recipient grants have a separate target owner and
are not implied by existing RAG approvals.

## 1. Scope and authority

RAG-1 provides local, offline, deterministic lexical retrieval behind existing
File, Project, Conversation, and Built-in Agent concepts. It is not a separate
knowledge-base product domain. The only content authority is the current,
verified F1 `SourceDocument` obtained through the Application lifecycle seam:

```text
LibraryFile -> current ParsedArtifact -> verified SourceDocument
            -> deterministic chunks -> SQLite derived cache / FTS5
            -> Application RetrievalService -> Built-in Agent tool
```

RAG never reads managed original paths, sidecar paths, provider payloads,
Question Store rows, P6/P7 candidates, or legacy `questions_fts` as retrieval
authority. `RawFallbackNode` payloads, binary images, Base64, image paths,
credentials, provider configuration, and raw diagnostics are never indexed,
returned, or logged.

## 2. Deterministic projection and identity

`rag1.chunk.v1` projects `SourcePart` order, content kind, page/block locator,
nearest heading, part/window ordinal, and safe `SourceRef` provenance.
Paragraphs, headings, formulas, answer-like content, bounded table row groups,
and explicit image alternative text are supported. Unsupported parts and raw
fallback nodes are excluded with a typed per-file issue.

Oversized content uses at most 1200 Unicode scalars with 200-scalar overlap,
preferring newline, whitespace, then a deterministic hard cut. Windows never
cross a `SourcePart` boundary. Chunk identity binds version, file/artifact
generation, source, locator/ordinals, and normalized content digest. Reparse
therefore changes identity even when text is unchanged; rebuilding the same
generation is stable.

## 3. Schema v21 and cache lifecycle

Runtime schema v21 additively introduces:

- `retrieval_index_builds` for the exact file/artifact/revision/payload digest,
  chunker version, lexical projection version, count, and digest;
- `retrieval_index_heads` for the currently visible build per file;
- `retrieval_chunks` for safe content and provenance;
- `retrieval_chunks_fts`, an FTS5 external-content index.

The three `retrieval_chunks` triggers are the sole FTS synchronization
authority. Application/repository code never writes the FTS table directly.
Build creation, chunk insertion, head replacement, and old-build cleanup are
transactional. A failed build never falls back to an older generation.
Deletion cascades derived rows only and never changes authoritative content.

Cache reuse requires the current F1 tuple, the exact visible build and an
ordered match of every persisted chunk field against the current projection,
including lexical heading/body and provenance. Each content row must have its
own FTS5 columnsize entry, including rows with zero tokens. An unconstrained
external-content query reads from `retrieval_chunks` and cannot establish
index membership.

Exact validation uses the build's ordinal index to read up to 256 expected
rows per page in the same transaction. The final page requests one extra row
to detect surplus content, including for an empty build or a full final page.
Only the preceding heading's lexical projection is reused within this check.
Every chunk's body is projected individually. The complete-top-k fallback
rechecks live access, cancellation and deadline after each page read. After
comparing a page, it checks again before starting the next read. Ranking runs
in the same read transaction.

A missing chunk or a changed projection triggers a rebuild in the existing
transaction. Before cascading deletes for that file, every surviving content
row in its builds must have an indexed row. Replaying the delete trigger for
an already absent FTS entry can damage shared ranking statistics. Cleanup
must retire the indexed rowids of all deleted content rows. New chunk rowids
must be free in both the content table and the FTS columnsize index, so an
orphaned index entry cannot attach its old terms to a new chunk. The rebuilt
chunk and indexed-row counts must agree with the projection before the head
is published. Failure rolls back the transaction, reports `indexBuildFailed`
for the file and excludes it from search.

Queries capture the ordered distinct scope and current artifact tuples,
ensure exact builds, validate current tuples again, then execute inside a
SQLite read transaction that joins both the visible retrieval head and current
`parsed_artifacts` row. A generation change before the read snapshot is
`sourceChanged`; an already-valid read snapshot may complete.

## 4. Scope, lexical query, ranking, and DTOs

Supported scopes are explicit `files(fileIds)`, `project(projectId)`, and
`conversationAttachments(conversationId)`. Whole-library retrieval is
deferred. Project and Conversation membership are captured once and never
implicitly expand to banks, historical attachments, nearby/same-name files, or
the complete File Library.

Lexical v1 indexes separate weighted heading and body projections. Tokens are
deterministic word terms plus CJK bigrams. Application code creates a quoted
MATCH expression using word OR groups and CJK-bigram AND groups; raw user FTS
grammar is never accepted. Ranking is BM25 best first with stable file,
ordinal, and chunk identity tie breaks. `lexicalScore = -rawBm25`,
`score = lexicalScore`, and `embeddingScore = null`.

The Built-in Agent's granted `retrieve_file_content` capability explicitly
enables one local lexical retry. Strict MATCH runs first. A retry requires
zero raw ranked rows before output clipping, a verified current source and
exact visible build for every selected file, and no per-file failure.
Ordinary unsupported-part exclusion may coexist with a verified build.
For at least three distinct CJK bigrams, put them in first-occurrence order
into two alternating groups. Quote and OR each group, then AND the groups.
A candidate must match a term in each group. Retain the existing projection,
BM25 ordering, 200-scalar/32-token admission and all scope and result bounds.
Existing strict candidates, including unrelated ones, end the search.

The strict read transaction binds the original file set, F1 tuples, exact
visible build IDs and SQLite connection revision on a raw miss. After it ends,
Application revalidates the original live turn grant. A second short exclusive
transaction rechecks every original tuple and visible head and the same
connection's local/external change counters. A changed F1 tuple preserves
`sourceChanged`. A withdrawn or replaced build yields `indexBuildFailed`.
Other intervening writes, including unrelated ones, conservatively retain
the empty strict result. Check cancellation and deadline after the last
await before submitting the second MATCH. A rejected live grant withholds
content. The existing final egress checks and any confirmed cache effect
still apply. No further retry or corpus expansion follows.

The default service call, external P6 and the complete-top-k RAG-2 fallback
use the original strict expression only. File Library filename lookup is
independent of this content capability.

Application DTOs expose only safe file/artifact/source/chunk identities,
content/kind, scores, locators, nearest heading, and safe provenance/display
labels. They never expose absolute paths, storage keys, SQLite rowids, sidecar
paths, raw fallback data, provider DTOs, or internal diagnostics. Query, token,
file, limit, hit-byte, and result-byte bounds are implementation parameters.

### Proposal only — supplementary candidates after a weak strict hit (inactive)

The [offline study](../../test/services/retrieval/assistant_lexical_candidate_study.dart)
concerns only a Built-in Agent turn already granted `retrieve_file_content`.
Activation would require a candidate that meets both retrieval-quality and
no-answer criteria and a separate implementation satisfying the tests below.
The active rules above still govern all callers.

**Candidate selection.** Use the admitted query and raw strict rows before
any byte clipping. The study takes the longest contiguous Chinese run (first
on ties) and requires at least three distinct projected bigrams. A nonempty
strict ranking is weak only if no strict body or nearest heading contains
any of those terms. A raw miss takes the existing zero-hit route exclusively.
For a weak hit, quote and OR the distinct bigrams once using the same index.
Strict and zero-hit rankings each use the requested limit (1–20). The weak
supplement reads at most 20 raw candidates from the same selected files. The
transient union holds at most 40 rows. Each path uses at most two ranking
MATCH statements under the original 200-scalar, 32-token and 64-file limits.

The study compares strict-first append with placing corroborated supplemental
rows first. In the latter, two different source parts in the same verified
generation must match different, non-overlapping query bigrams in their own
text. Promote only rows with direct text evidence in that source. Each arm
retains SQLite order by BM25, file ID, chunk ordinal and chunk ID. Keep the
first occurrence of each (file ID, artifact ID, revision, chunk ID) in the
ordered union. Preserve its provenance and its originating `lexicalScore`
(negative raw BM25 for that expression). For a fused list, the study defines
`score` as the reciprocal of its one-based merged position and leaves
`embeddingScore` null. A single-arm result keeps its original scores. This
avoids comparing BM25 values across expressions. Apply the requested final
limit and then the 6,000-byte UTF-8 hit and 24,000-byte aggregate prefix
bounds in merged order. An empty clipped prefix cannot trigger another read.

**Proposed production admission.** The first SQLite transaction would retain
the nonempty strict rows privately and freeze the complete original selected
file set, each verified (file ID, artifact ID, revision, payload digest),
exact visible build ID and the open connection with its `total_changes()` and
`data_version`. Include files with no hit. Any per-file failure disallows the
weak route, with the original strict-only partial-result rules. An ordinary
unsupported-part exclusion alongside a verified build is still admissible.

After that transaction ends, Application would recheck the live Built-in
principal, turn, Conversation/scope, latest User, approved files, current
attachments/Project membership and original provider recipient. The next
short exclusive transaction must use the same open connection and recheck
every original tuple and build. Any F1 drift discards both rankings with
`sourceChanged` for the affected file. A withdrawn/replaced build does the
same with `indexBuildFailed`. Even with identical tuples and heads, a changed
counter can reflect revocation queued after the live check. **Skip the
supplement and discard the entire strict body in that case**, including on
a known unrelated write. A changed/unavailable connection or missing witness
also withholds both bodies. Changes to in-memory turn or recipient authority
must invalidate admission even when SQLite counters match. Check that live
authority, cancellation and deadline after the last await immediately before
the single supplemental MATCH, then again after it returns. Rejection,
interruption or a failed supplement cannot republish saved strict content.

The capability's release, projection and actual Runtime provider-dispatch
checks would still govern both bodies. Recheck the original live authorization
at egress, including content already retained by a private continuation. On
denial, cancellation or expiry, send neither body. Withhold a continuation
request that may already contain the denied file content. Preserve every
confirmed index-cache effect and any unknown effect through all outcomes.

**Required integration evidence for a future implementation (NOT RUN).**

| Boundary | Required observation on a nonempty weak strict result |
| --- | --- |
| Application grant | Revoke or change the turn, latest User, attachment, Project membership or provider before/during live revalidation. No second MATCH and neither body reaches the recipient. |
| SQLite admission | Queue a detach/grant change after successful revalidation. Cover connection replacement, same- and other-connection writes, and an unrelated write with identical F1/builds. Skip the second MATCH and withhold the original body. |
| Original selection | Change a matching or nonmatching selected F1 tuple, or withdraw/replace its head. Discard the entire result with the corresponding per-file issue. Cover initial partial build failure and verified unsupported-part exclusion independently. |
| Interruption / effects | Cancel or expire while queued, during the last revision await, and during/after MATCH. Count actual ranking statements and check release and already-committed/unknown cache receipts. |
| Outbound | Revoke after SQL and before encoding or transport dispatch. Exercise the production request assembly and serialization path with a recording fake provider/transport. Inspect the requests actually admitted, including repeated same-provider calls with retained history, cancellation and timeout. Neither route may send revoked text. |
| Compatibility | Exercise a strong strict hit, a raw miss, clipping to empty, invalid/oversize input, scope and byte limits. Verify the default service, external P6 and RAG-2 complete-top-k fallback use their original strict contracts. |

## 5. Agent egress permission

Local retrieval does not authorize provider egress. Attachments, Project
membership, prior access, a model request, or a previous-turn approval do not
grant content access.

The visible per-turn approval creates an in-memory `RetrievalEgressGrant`
bound to turn request, Conversation, source User Message, provider profile, and
approved file-id snapshot. The separate Built-in Agent-only
`retrieve_file_content` tool is exposed only for that active grant. The
dispatcher validates the grant even when invoked directly and revalidates
effective current scope immediately before serialization to the provider.
New messages, manual retry, provider change, completion, failure, cancellation,
and process restart invalidate or do not reuse the grant. No grant is
persisted.

The A0 exactly-six study catalog and MCP `mcp.study.v0` exactly-six read-only
surface remain unchanged; MCP retrieval is deferred to MCP v1.

## 6. Explicit deferrals

### AR-R6A P6 external consumer amendment (unpublished candidate)

The independent external recipient authority is owned by
`../product/agent-refactor/external-agent-boundary.md` §3. P6 consumes the same
RetrievalService, deterministic Chunker and SQLite Index, constructing only
`RetrievalFilesScope` from explicitly approved current File/generation snapshots.
Its read-current-only F1 adapter does not use Built-in lazy artifact provisioning.
The optional `validateAccess` consumer checkpoint revalidates across source/index
awaits. The Built-in retry uses its per-turn Provider grant at the separate
transaction boundary described above.
External release additionally verifies current F1 payload/projection and exact
File/Project Grant. Local Index identities and cache content alone never authorize
external output. P6 projects a narrower whitelist with opaque Passage references
and bounded continuous Chunk reads, rather than exposing internal RAG identities.
No second Parser/Chunker/Index, schema, cache table or business writer is added.
Index transaction evidence continues to distinguish unchanged, committed derived
cache and unconfirmed effect; cancellation or lost response never proves none.
MCP v0 remains six tools and P6 publishes no external projection.

RAG-1 excludes embeddings, vector databases, hybrid/reranked search, query
rewrite, GraphRAG, Agent memory, Web crawling/RAG, whole-library retrieval,
Question Store or answer-candidate indexing, MCP retrieval, RAG-specific UI,
automatic Question/Answer mutation, persistent privacy policy, and S0/B0
redesign. At RAG-1 closure, P7 had not started and RAG-2 and RAG-3 were deferred.

### RAG-2 offline core

Local lexical retrieval remains the default for the Built-in Agent and external
P6 File READ. A user can use their selected answer model with RAG-1 without
configuring an embedding model. The separate RAG-2 Application seam ranks the same verified chunks in memory.
Its offline acceptance uses an injected encoder and separate source, query and
hit-release permissions. Runtime activation and RAG-3 hybrid ranking stay
deferred. [RAG-2 semantic retrieval](rag2-semantic-retrieval.md)
