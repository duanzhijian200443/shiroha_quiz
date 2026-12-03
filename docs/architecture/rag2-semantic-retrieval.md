# RAG-2 optional semantic retrieval

**Design contract.** File retrieval defaults to local RAG-1 lexical search. A
user can search locally and send approved hits to the answer model already
selected for the turn, including a compatible DeepSeek profile. This path
requires one answer-model choice and zero embedding calls. RAG-2 defines an
opt-in alternative for ranking the same safe chunks. Its first implementation
target is an injected deterministic fake with an in-memory index. Product
activation, a real encoder, an embedding endpoint and durable storage remain
deferred. Hybrid ranking and reranking belong to RAG-3. [RAG-1](rag1-project-retrieval.md)
and [roadmap](shiroha-project-roadmap.md)

## 1. Inputs and owners

Application owns the retrieval decision, access checks and final release.
Data/Infrastructure implements the selected encoder and any derived index.
UI, Agent and MCP can request only operations their Application surface admits.
The following signatures describe the offline seam. They add no production
binding, public tool or wire field.

```text
search(frozenScope, query, limit, strategy, control) -> ranked hits or typed failure
embedDocuments(selectedSpace, batchOfIndexedTexts, control) -> indexed vectors
embedQuery(selectedSpace, indexedQuery, control) -> one indexed vector
```

- `strategy` defaults to `lexicalV1`. A semantic request carries the selected
  embedding space and a fallback choice, which defaults to none. Only an
  explicit choice allows the lexical fallback in §4. The caller's answer
  profile is independent of this decision.
- Freeze the authorized File IDs for an explicit file selection, Project or
  Conversation attachments, deduplicate them and sort by stable file ID.
  Bind each to its verified current F1 tuple `(fileId, artifactId, revision,
  payloadDigest)`. Require `SourceDocument.sourceId == artifactId`. Semantic
  retrieval reads current artifacts through F1. Missing, unsupported or
  corrupt payloads fail the call. A search never starts OCR or reparses a
  missing source. RAG-1 retains its existing Built-in provisioning behavior.
  [F1 lifecycle](f1-parsed-artifact-lifecycle.md#8-application-seam)
- Project each verified document with the existing `RetrievalChunkerPort`
  (`rag1.chunk.v1`). The document input is exactly each admitted chunk's
  `content`. Keep its generation, chunk ID, content hash, ordinal, locator
  and safe provenance locally for validation and hit assembly. Preserve
  `unsupportedExcluded`. Skip excluded structure, paths, image bytes and
  raw fallback data. Do not load originals or mine questions or conversation
  history. The query input is the bounded caller query with outer whitespace
  trimmed. Apply the scalar limit before trimming and reject an empty result.
  [RAG-1 projection](rag1-project-retrieval.md#2-deterministic-projection-and-identity)
- Select one **embedding space** for the whole call. Its identity includes
  the backend/recipient identity, exact model identity, pinned model or
  weights revision, dimension, numeric format and versions of the paired
  document and query transforms (including any tokenizer, prefixes, pooling
  and normalization). An on-device encoder must verify its installed model
  and transform revisions. A future remote encoder must bind an available
  Registry model (`provider_id`, `model_ref`, exact canonical model ID) with
  resolved `embedding = supported` and a compatible adapter capable of
  verifying the selected revision and space. A model alias, display name,
  endpoint shape, successful chat or matching dimension cannot identify a
  vector space. The registry has an embedding *claim* and bindings for
  text, image understanding and document recognition. The first fake uses a
  test-only space and needs no second user model selection. [Model Registry](ai-config-provider-model-registry.md#3-capability-authority)

## 2. Egress and interruption

| Operation | Receiver and payload | Authority immediately before dispatch |
| --- | --- | --- |
| Encode document chunks remotely | Selected embedding provider receives only admitted chunk texts and request-local positions | Explicit source-embedding consent for this receiver/model, operation and frozen file generations |
| Encode the query remotely | Selected embedding provider receives only the query | Explicit query-embedding consent for this receiver/model and request |
| Release hit bodies | The turn's answer provider **or** the authenticated external client receives its surface's bounded hit projection | Built-in requires its live per-turn `RetrievalEgressGrant` for the bound profile and files. External requires current P6 READ, fileContent, recipient, scope and Context at final release |

The three permissions are independent even if two receivers share a provider.
The App binds any future remote embedding consent to a request, purpose,
recipient configuration/revision and validity window. Preflight every remote
embedding operation the request needs before sending any input. A cold remote
build needs both embedding consents. An exact warm build sends no document text
and still needs query consent for a remote query. A purely on-device encoder
or offline fake keeps both inputs local and verifies the selected space.
Embedding consent alone never releases hits. Logs and evidence carry safe
categories and counts only. Exclude source/query/hit text, vectors, provider
bodies, endpoints, keys and absolute paths.

External P6 `retrieveFileContent` keeps its existing lexical request,
read-current-only F1 adapter, opaque passage projection and final release
checks. A P6 file READ makes zero embedding-provider calls, including on
cache miss. A client cannot select semantic search or mint consent through
tool arguments, a file selection, an existing Grant or a cache hit.
[External P6](../product/agent-refactor/external-agent-boundary.md#p6-explicit-file-snapshot-lexical-retrieval-and-passages-accepted-scope)
and [Built-in turn grant](rag1-project-retrieval.md#5-agent-egress-permission)

The invocation owner rechecks live consent, scope, frozen F1 tuples,
recipient/model selection, cancellation and deadline after asynchronous
source, index and encoder work and before each new batch, query, fallback,
cache publication or result release. A changed effective scope terminates
the call without admitting newly added files. Reverify current F1 payload
integrity before publication/release, matching each hit to the verified
chunk projection. Serialize the final eligibility check with the owner's
dispatch or publication decision.
Revocation, expiry, scope drift, source removal/reparse, model/recipient
change or cancellation closes admission. Drop late responses and withhold
results and late cache publication. Keep outstanding work owned until it
settles. A request already sent, or a cache commit already made, retains
its actual effect. A lost acknowledgement leaves its effect unknown.

## 3. Batch validation and exact ranking

For each file, enumerate all admitted chunk IDs and content hashes in ordinal
order. Reject duplicate IDs. Issue bounded document batches followed by one
query call. Each request binds an invocation, batch, input role
(`document` or `query`) and selected space. Positions are local to that
batch. A response must match that request and role and establish the same
space, including revision, transforms and dimension. Validate that positions
are integers forming exactly `0..count-1`, once each. Reordering is valid
when explicit positions recover the mapping. The query has exactly position
zero. Reject missing, duplicate, extra, stale or out-of-range entries and
incomplete builds. Form the hit from the original verified chunk.

Accept exactly the declared number of finite real coordinates per vector.
Reject zero norm, non-finite input or score, and space/shape mismatches with
a typed failure. For the offline profile, use binary64. Scale each vector by
its largest absolute coordinate before L2 normalization, then take the dot
product in ascending coordinate order and clamp rounding residue to
`[-1, 1]`. Score **every** admitted chunk across the frozen files, including
chunks with no lexical match. Sort by cosine descending, then file ID
(binary UTF-8 order), chunk ordinal and chunk ID ascending. Equal scores
use those keys before applying `limit`. Negative and zero cosine are valid.
An empty scope fails. Verified documents containing zero eligible chunks
yield zero hits and zero encoder calls, with exclusion information preserved.

The offline profile admits at most 64 files, 200 query scalars, 256 chunks
across the scope, 1 MiB of total document-input UTF-8, 4,096 coordinates
per vector and 16 documents per batch, with one encoder call outstanding per
invocation. Limit is 1–20, default 8. Count input while collecting the
projection and check shapes/counts before allocating vector buffers.
Preflight known input limits before the first encode. Bound adapter replies
to the expected batch size and dimension while decoding. A complete hit
body may use at most 6,000 UTF-8 bytes and the returned hit bodies at most
24,000 bytes in total. Lower limits and a caller deadline can be injected
for tests. Exceeding a work or byte limit returns `resourceLimit`,
without a partial result, a truncated input or a
silent switch to approximate search.

Return the effective strategy with the bounded result. For semantic hits,
`score` and `embeddingScore` denote cosine and a lexical score is absent.
Use a strategy-specific Application result. RAG-1's existing lexical hit
continues to carry `score = lexicalScore = -rawBm25` and a null
`embeddingScore`. Keep vectors, model internals and cache keys out of hit
DTOs and recipient projections.

## 4. Fallback

Semantic-only requests surface the typed failure. When the user explicitly
allows lexical fallback for this request, only the following failures qualify.

| Failure | Evidence required to try RAG-1 once |
| --- | --- |
| `embeddingUnavailable` | At initial admission there is no configured, ready compatible encoder for the selected operation |
| `embeddingTemporarilyUnavailable` | The admitted encoder definitively reports temporary unavailability and the call has settled |

Recheck scope, F1 tuples, current access, cancellation and deadline first.
Run lexical retrieval once on exactly the frozen file IDs and query, using
its own query grammar and limits with a read-current-only, generation-bound
source. A missing source during fallback cannot trigger lazy provisioning.
Require the original generations and all selected files at release. Discard
partial or drifted lexical results. Report `lexicalV1` and the safe fallback
reason. Retain any earlier egress effects.

Terminal failures take precedence even if an encoder is unavailable. The
offline seam distinguishes `accessDenied` (including missing or revoked
consent), `scopeChanged`, `sourceChanged` or a specific F1 integrity failure,
`selectionChanged`, `cancelled`, `deadlineExceeded`, `invalidEmbedding`
(including a malformed batch), `resourceLimit` and `outcomeUnknown`.
All terminate the request and prohibit fallback.

## 5. Durable cache requirements for a later offline implementation

The first fake keeps document vectors in invocation memory. Persistence
requires a separate Data implementation and B0 acceptance. No schema or
package-format change is part of this contract delivery.

1. Key each file build by its full F1 tuple, chunker version, ordered
   `(chunkId, contentHash)` manifest, selected embedding space including exact
   model revision, and format/algorithm version. Retain row count and a
   digest covering the ordered identities and encoded vector bytes. Queries,
   query vectors, egress grants and provider responses are never durable.
2. Build in an isolated, invisible stage. Validate manifest, complete
   position coverage, dimensions, finite values, count and digest. Publish
   one complete head per file/space at a single atomic commit under the B0
   mutation owner. Compare-and-swap (CAS) the observed head revision and
   expected current F1 tuple while the selection and invocation may still
   publish. A multi-file search requires an exact complete build for every
   frozen file. A failed later build cannot present earlier files as a
   complete result. On a warm read, verify the current tuple, space, manifest,
   count, vector shapes/values and digest before use.
3. On competing writers or a lost commit acknowledgement, reread the
   authoritative head. Reuse a verified, complete exact winner. A different
   winner, source or selection ends the attempt. Allow at most one publish
   retry from the same validated stage after a confirmed non-commit with
   the original preconditions still current. Never replay a provider send
   to reconcile an ambiguous commit.
4. After interruption, readers can see only a committed complete head.
   Quarantine or reclaim unreachable stages under their owning build IDs.
   File deletion and F1 removal/reparse immediately make old keys ineligible.
   Cleanup is idempotent and exact-generation/build scoped so late cleanup
   cannot delete a newer winner. Rebuild only from current verified F1 and
   current authority, including after corruption. Confirmed learning data
   and RAG-1 FTS ownership remain independent.
5. B0 portable export scrubs derived heads, builds, rows, vectors and
   staging metadata to zero in the copy and excludes any derived files.
   Staged restore rejects residual semantic state. Restore starts without a
   semantic index or egress consent. Export scrubbing never touches the
   live index, and raw rollback retains the original state under B0.
   [B0 exclusions](b0-shiroha-backup-restore.md#4-explicit-exclude--scrub)

## 6. Offline acceptance

Use synthetic verified F1 documents, the production chunker and a
recording fake behind the two encoder operations. No service, model
download, credential or device is needed. Use two files A and B with one
paragraph per entry below, in the shown order. The query `茗` maps to
`[1, 0]`. The fake's space is `fixture/tea@r1`, dimension two, binary64,
with fixed `doc.v1` and `query.v1` transforms.

| File | Ordinal | Content | Document vector | Expected cosine |
| --- | ---: | --- | --- | ---: |
| A | 0 | 红茶 | [1, 0] | 1 |
| A | 1 | 绿茶 | [2, 0] | 1 |
| B | 0 | 白茶 | [3, 0] | 1 |
| B | 1 | 乌龙 | [3, 4] | 0.6 |
| B | 2 | 清水 | [0, 1] | 0 |
| B | 3 | 岩石 | [-1, 0] | -1 |

Count document batches (D), query calls (Q), and body releases to each
specific recipient (H). Use batch size two. A local fake may model distinct
remote embedding and answer recipients to check transfers without network
I/O. Pause it at call entry and completion to inject lifecycle changes.

| Case | Observable assertion for an implementation |
| --- | --- |
| Default RAG-1 with a selected DeepSeek answer profile | Search `红茶` locally, D=Q=0. The synthetic answer receiver gets the approved hit once with the matching turn grant, zero times without it. No second model prompt. |
| Semantic ranking | Search `茗` with files B,A,B. D=3, Q=1, H=0 for local display. At limit six, get A0,A1,B0,B1,B2,B3 with the table's scores. At limit two, get A0,A1. Reverse indexed replies within each batch and expect identical results. |
| Inputs and empty projection | Add an out-of-scope file and excluded raw content to the fixtures. Neither reaches D or hits. With only excluded content, D=Q=H=0 and exclusions are reported. An empty scope fails. |
| Egress | On a cold remote-fake route omit source consent, then query consent, then swap the authorized receiver. Each denies with D=Q=H=0. Both consents allow D/Q while H requires its own recipient grant. Exercise ordinary external P6 lexical file READ with a fileContent Grant and assert D=Q=0 and its original hit whitelist. |
| Space and batch validation | Change model revision, transforms, input role, dimension or batch identity, including on a local encoder. Try duplicate, missing, extra and out-of-range positions, an empty vector, NaN, infinity and zero norm on documents and query. Fail the whole search, expose no hits and publish no invalid build. |
| Resource limits | Exercise input and output limits at the limit and one over, lowering the per-hit cap to reach it with real chunks. Cover multibyte bodies and aggregate chunks across files. A file with 17 chunks produces batches of 16 and 1 at the profile default. Reject known over-budget inputs before D/Q and oversized replies before retaining them. No partial top-k. |
| Access and source races | Pause between document batches, during Q and before result/cache release. Revoke the active consent, detach a selected file, corrupt or replace its F1 generation, change receiver/model, cancel or expire. Current gate rejects, no later dispatch, fallback, H or late publish. Releasing the paused fake only settles started work. |
| Fallback | Inject each permitted error with fallback off and on. Expect the typed error or one labeled lexical attempt. During that attempt change a file generation or revoke delivery and assert no hits released. For any terminal error in §4, assert zero lexical attempts. |
| Later persistent index | Compete two builders, interrupt before/after commit, lose an acknowledgement, retry, delete/reparse during build and run delayed cleanup. Readers see only verified complete exact winners, with the retry bound in §5. On a warm remote-fake hit D=0 and Q still needs consent. Switch model revision at the same dimension and force a miss. |
| Later portable backup | Populate a visible build and an invisible stage. Export, inspect and restore the portable copy. Assert zero derived rows/files, unchanged live cache, no automatic encoder calls, and refusal of a tampered staged copy containing vectors. |

These fixtures establish mechanics only. A later real-model decision needs
an explicitly selected local model or remote provider/model, compatible
revision/space evidence and authorization for its inputs. Compare against
RAG-1 on the same authorized corpus, labeled queries, chunks, scope and top-k.
Measure retrieval relevance (such as recall@k and reciprocal rank), latency,
memory and index size under stated device and language conditions. Real
quality, cost and deployment suitability remain open until that comparison.
