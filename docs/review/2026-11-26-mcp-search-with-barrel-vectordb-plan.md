# MCP mail search with barrel_vectordb

This plan describes how you can turn `mail_search` into an indexed lexical and
semantic mail search while keeping its results bounded, permission checked, and
safe to use from an agent. Use it before adding `barrel_vectordb` to
`mailio_mcp`, changing the search schema, or starting a background mail index.

The dependency is named `barrel_vectordb`. The proposed name
`barrel_vectorddb` does not match the local repository or Erlang application.

## Decision summary

Keep `mail_search` as the single discovery tool. Add an indexed backend behind
a search behaviour and retain the current live IMAP and POP3 search as a
fallback. Use BM25 and vector retrieval together, with reciprocal rank fusion,
for free-text queries. Keep structured filters exact and apply them before
ranking. Continue to return metadata and signed handles only. A caller must use
`mail_read` to retrieve message content.

Add `barrel_vectordb` only to `apps/mailio_mcp/rebar.config`.
`mailio_mcp` must remain independent of `mailio_store` and `barrel_docdb`, and
the `mailio` protocol library must remain free of database dependencies.

Do not enable indexed search by default in the first release. Start with an
explicit account or service setting, build the index in the background, and
fall back to live search while it is absent, stale, rebuilding, or unavailable.

## Why keep mail_search

`mail_search` gives an agent a bounded discovery step between listing accounts
and reading a message. That separation has useful safety and cost properties:

- Search returns at most 20 metadata hits and 8 KiB, never a mailbox dump.
- Each hit is an opaque, signed handle that `mail_read` validates again.
- Search can cover several authorized accounts without exposing credentials or
  protocol identifiers in the tool contract.
- Reading a message stays an explicit operation and does not mark it as read.
- The tool can report incomplete coverage and index freshness rather than
  presenting a partial server result as complete.
- One stable tool is easier for an MCP client to use than separate keyword,
  semantic, and provider-specific tools.

The indexed backend should improve how `mail_search` finds and ranks messages.
It should not create a second search tool or make message bodies part of normal
search output.

## Current baseline

The current implementation already provides useful foundations:

- account authorization before each search;
- a common adapter boundary for IMAP and POP3;
- structured sender, recipient, subject, text, read-state, attachment, and time
  filters;
- stable chronological sorting and signed cursors;
- optional copy grouping;
- bounded result count and byte size;
- a coverage object for capped, failed, or incomplete sources;
- signed message handles that are rechecked by `mail_read`.

The live implementation also has limits that indexed search should address:

- IMAP examines a capped set of server candidates before local exact filters.
- Results are ordered by time, not relevance.
- Excerpts are message prefixes rather than query-centered snippets.
- A broad body search can require many protocol operations.
- POP3 can only search what its local header index knows.
- A query cache can make recent changes temporarily invisible.
- Searching several unavailable accounts can extend the total wait because
  worker results are collected with separate waits.

Before indexed search ships, fix the live-search correctness items listed in
Phase 1. The live path remains the recovery path, so it must be trustworthy on
its own.

## Findings about barrel_vectordb

The Phase 0 probe pins the Hex release of `barrel_vectordb` 2.7.0.
With 40 eligible documents and a limit of five, vector, BM25 and hybrid
search each returned five distinct eligible IDs. Both BM25 backends found
all 50 fixture IDs before and after a clean reopen. Each hybrid hit included
text and metadata. The previous release, 2.6.0, failed the scope check.

The follow-up measured relevance, latency, cancellation and interrupted
batch recovery on both OTP versions. Trial memory BM25 in shadow mode.
Disk BM25 reopened with missing keyword hits for readable documents after
an interrupted batch. Compute embeddings in a separately supervised worker
and pass a completed query vector to the store.
[Measurements and reproduction](2026-11-30-mail-search-measurements.md)
[Phase 0 results and reproduction](2026-11-27-vectordb-phase0-spike.md)

## Target behaviour

A finished indexed search should behave as follows:

1. Validate the tool arguments and authorize the requested accounts.
2. Normalize the request into one query plan shared by live and indexed paths.
3. Apply account, mailbox, generation, dates, flags, attachment state, and
   address filters before text ranking.
4. Run BM25 for literal terms and vector search for semantic similarity.
5. Fuse the two ranked lists with reciprocal rank fusion.
6. Collapse several matching chunks into one message result.
7. Recheck exact filters and account authorization against stored metadata.
8. Fetch current flags from the provider when freshness policy requires it.
9. Create a query-centered excerpt from the best matching chunk.
10. Group copies only after each occurrence has passed authorization.
11. Sort by relevance, relevance plus recency, or date as requested.
12. Return no more than 20 hits and 8 KiB, with freshness and coverage.

If the index cannot satisfy an exact request, the query planner must use live
search or label the coverage partial. It must not silently turn an exact query
into approximate filtering.

## Proposed component boundaries

Keep the tool entry point small and move the new work into focused modules.

| Proposed module | Responsibility |
|---|---|
| `mailio_mcp_search_query` | Parse tool input into a normalized query plan and validate cursor compatibility. |
| `mailio_mcp_search_backend` | Behaviour for indexed and live search implementations. |
| `mailio_mcp_search_live` | Wrap the existing adapter search and expose coverage in the backend format. |
| `mailio_mcp_search_index` | Translate a normalized plan into scoped barrel queries and merge ranked chunks. |
| `mailio_mcp_search_rank` | RRF, recency blending, deterministic tie-breaking, and copy grouping. |
| `mailio_mcp_search_document` | Build bounded index documents and stable document identifiers. |
| `mailio_mcp_search_indexer` | Backfill, incremental changes, checkpointing, deletion, and reconciliation for one account. |
| `mailio_mcp_search_index_sup` | Supervise the store manager, account indexers, and bounded embedding workers. |
| `mailio_mcp_search_store` | Own `barrel_vectordb` processes and map binary account ids to pids without creating atoms. |
| `mailio_mcp_search_status` | Report readiness, lag, last error, schema version, and rebuild progress. |

`mailio_mcp_search:run/2` should remain the orchestrator for authorization,
multi-account merge, output budgeting, handles, and the public response.

The existing adapter search is capped and cannot enumerate a large mailbox for
backfill. Add two optional, internal callbacks in Phase 2 rather than reaching
into IMAP or POP3 modules from the indexer:

```erlang
-callback index_page(map(), binary(), first | binary(), map()) ->
    {ok, term(), [map()], done | binary()} | {error, term()}.

-callback index_fetch(map(), map(), map()) ->
    {ok, map(), map()} | {error, term()}.
```

`index_page` must be bounded, generation-aware, and explicit about completion.
`index_fetch` must use read-only protocol operations and must not mark a message
as read. The indexer should continue to use the existing change callback for
incremental updates. Keep these callbacks out of the public MCP tool surface.
Prefer this small adapter extension over protocol checks in index code.

## Backend contract

Define the contract before using the database API. A possible behaviour is:

```erlang
-callback search(AccountId, QueryPlan, Options) ->
    {ok, [Hit], Coverage} | {error, Reason}.

-callback status(AccountId) ->
    ready | {building, Progress} | {degraded, Reason} | unavailable.

-callback refresh(AccountId, Deadline) ->
    ok | {accepted, Progress} | {error, Reason}.
```

The contract should require:

- binary account identifiers;
- an absolute deadline rather than independent per-operation timeouts;
- bounded candidate and result counts;
- a stable coverage status;
- deterministic result keys for cursor paging;
- no message content in errors, logs, or metrics;
- idempotent retry for all indexing writes.

The query planner selects the backend per account:

| Index state | Requested search | Path |
|---|---|---|
| Ready and current | Structured only | Indexed metadata query if exact, otherwise live. |
| Ready and current | Text query | Indexed BM25 or hybrid. |
| Building | Any | Live search, optionally merge indexed hits and mark coverage partial. |
| Degraded or unavailable | Any | Live search with a degradation note. |
| Explicit refresh | Any | Ask the indexer to catch up within the request deadline, then choose a path. |
| Semantic mode required | Text query | Return an actionable error if embeddings are unavailable. |

The default `auto` mode should favor exactness. It should not choose the index
only because the store process is running.

## Required barrel_vectordb work

Complete a small compatibility project in the `barrel_vectordb` repository
before wiring it into the MCP service.

### Store identity

Use the binary registry name supported by Hex 2.7.0 so that
`mailio_mcp_search_store` can hold a binary account-id to pid map. Do not create
an atom from an account id, mailbox name, principal id, or message value.

Acceptance check: repeatedly add and remove configured accounts in a test and
show that the atom count does not grow with account identifiers.

### Pre-filtered retrieval

Translate the normalized mail query into the metadata predicate supported
by Hex 2.7.0. Use the same scope in vector, BM25 and hybrid search. The
mailio integration must cover:

- account partition;
- mailbox;
- mailbox generation;
- received or sent time range;
- unread state;
- attachment state.
- normalized sender and recipient terms;
- normalized subject terms.

If a general predicate is too expensive, use one physical store per account
and bitmap or posting filters for mailbox and structured fields. The same
filter semantics must apply to both sides of hybrid search.

Acceptance check: place more than top-k out-of-scope documents ahead of an
in-scope match and verify that the in-scope document is still returned.

Add an exact count operation for structured and BM25 queries, or keep
`count_only` on the live backend. A top-k result length is not a total count.

### Bounded search

Replace the internal one-hour call allowance at the integration boundary with
an operation deadline or a cancellable worker. A timed-out query or embedding
must not continue consuming CPU after the MCP request has ended.

Acceptance check: block an embedder and a store operation, cancel each, and
verify that its worker and linked helpers stop within the configured grace
period.

### Index maintenance

Provide or confirm these semantics:

- batch upsert reports which document failed;
- a successful return means the RocksDB document and searchable indexes agree;
- delete is idempotent;
- checkpoint has a documented durability boundary;
- startup repairs or detects an interrupted BM25, vector, and document update;
- delete-by-generation or an efficient id-prefix scan is available;
- index format and embedding dimension are visible in statistics.

Acceptance check: kill the store between each durable step of add, update,
delete, compaction, and checkpoint, then restart and compare searches with the
document inventory.

### Dependency pin

Use `{barrel_vectordb, "2.7.0"}` when adding the supervised MCP store
wrapper. The isolated probe already pins this release and records its
checksum and native dependencies in the Rebar lockfile, including rocksdb
3.2.1 and iommap 1.1.3. Keep the live backend active during validation.

## Index data model

Index one document per message chunk and keep occurrence identity in metadata.
This preserves mailbox and flag differences between copies while allowing
several body chunks to contribute to one result.

### Stable identifiers

Build the document id from versioned, length-delimited binary fields, then hash
it with SHA-256:

```text
schema version
account id
adapter kind
mailbox
mailbox generation
provider message id
chunk number
```

For IMAP, the occurrence identity includes mailbox, UIDVALIDITY, and UID. For
POP3, it includes account and UIDL. A future JMAP adapter should use the JMAP
email id. Never concatenate fields with an ambiguous separator.

Keep a separate message key without the chunk number. Search uses it to merge
chunks. Keep an optional content hash for display-only copy grouping. A content
hash must never merge permissions or delete one occurrence because another
copy remains.

### Indexed text

Construct text in a predictable order:

1. decoded subject;
2. normalized display names and addresses from From, To, Cc, and Bcc when
   available to the adapter;
3. attachment filenames and safe media type labels;
4. decoded plain text body;
5. HTML converted to text by the existing `mailio` MIME functions.

Do not index raw MIME, base64 attachment bytes, authentication headers, DKIM
signatures, or transport trace headers by default. Attachment text extraction
is a separate later phase because it adds parsers and resource risks.

### Chunking

Use deterministic, bounded chunking:

- one header chunk containing subject, addresses, and attachment names;
- body chunks split on paragraph boundaries where possible;
- a configured maximum UTF-8 byte count per chunk;
- a small fixed overlap;
- a maximum number of chunks per message;
- a maximum total decoded text size per message;
- no empty or duplicate chunks.

Store chunk offsets so `mail_search` can make a query-centered excerpt without
returning the whole indexed text. Chunking must always make progress on invalid
UTF-8 and must use the existing replacement policy from the MIME layer.

### Metadata

Store only values needed to filter, rank, validate, or rebuild a handle:

| Field | Purpose |
|---|---|
| `schema_version` | Detect incompatible document layouts. |
| `embedding_version` | Keep vectors from different models separate. |
| `account_id` | Physical partition check and defense-in-depth validation. |
| `adapter` | Rebuild a provider occurrence. |
| `mailbox` | Exact mailbox filter. |
| `generation` | Reject stale IMAP occurrences. |
| `provider_id` | UID, UIDL, or future JMAP id. |
| `message_key` | Merge chunks into one hit. |
| `chunk_no` and `chunk_count` | Validate and merge chunks. |
| `received_at`, `sent_at`, `first_seen_at` | Time filtering and sorting. |
| `from`, `to`, `cc` normalized keys | Exact address filtering. |
| `subject_normalized` | Structured subject filtering. |
| `flags`, `unread` | Read-state filtering and current display. |
| `has_attachment`, attachment names and types | Attachment filters. |
| `size` | Result metadata and size filters. |
| `message_id`, `thread_key`, `content_hash` | Thread and copy grouping. |
| `source_checkpoint` | Index lag and reconciliation diagnostics. |

Do not place credentials, authorization grants, raw headers, body text, or
attachment content in metadata. The database text field already contains the
bounded searchable text and must be treated as sensitive mail data.

## Query contract

Preserve the current fields and add capabilities without making the caller
know which backend is active.

### Proposed additions

| Argument | Values | Meaning |
|---|---|---|
| `query` | string | Natural-language or keyword query across subject, addresses, body, and attachment names. |
| `search_mode` | `auto`, `keyword`, `semantic`, `hybrid` | Ranking method. `auto` chooses keyword for exact-looking queries and hybrid otherwise. |
| `sort` | `relevance`, `relevance_then_date`, `newest`, `oldest` | Explicit ordering. Existing calls keep their current date order until a versioned default changes. |
| `mailboxes` | string array | Search several mailboxes. Keep singular `mailbox` for compatibility and reject using both. |
| `exclude` | string | Terms that must not occur. Implement lexically before semantic ranking. |
| `attachment_name` | string | Exact normalized substring filter. |
| `attachment_type` | string | Safe media-type filter. |

Keep `text` as the exact provider-compatible contains filter during migration.
Do not silently change it into a semantic query. Document `query` as the ranked
search input and deprecate `text` only after clients have had a full release to
move.

Do not expose backend names, HNSW tuning, embedding model names, or BM25 weights
in the MCP tool schema. Those are service policy and deployment settings.

### Normalized query plan

Parse all tool input once into a typed map with:

- authorized accounts;
- mailbox set;
- normalized structured filters;
- lexical terms and excluded terms;
- semantic text when requested;
- time basis and half-open time interval;
- ranking mode and deterministic tie-break order;
- output fields, grouping, limit, and byte budget;
- one absolute deadline;
- index freshness requirement.

Include the canonical plan, index schema version, embedding version, ranking
version, and account set in the cursor hash. A cursor from another mode or
index generation must fail with `cursor_query_mismatch`, not continue against a
different ranking.

### Ranking

Use reciprocal rank fusion as the first hybrid algorithm because BM25 and
cosine scores are not directly comparable. Start with equal weights and a
fixed, versioned RRF constant. Measure alternatives on a mail-shaped relevance
set before changing defaults.

After chunk fusion:

- retain the highest scoring chunk as the excerpt source;
- allow at most a small, configured bonus for another matching chunk;
- apply an optional bounded recency bonus only for
  `relevance_then_date`;
- use received time, account id, mailbox, generation, provider id, and message
  key as deterministic tie-break fields;
- cap retrieval oversampling independently of the 20-hit output limit.

Do not let a long message win merely because it produced more chunks.

### Exact filters and freshness

Treat address, mailbox, flags, attachment state, and date constraints as exact.
Apply them in the backend before ranking and validate them again on each merged
message. If flags can be newer than the index freshness policy, refresh those
occurrences from the provider before returning them or mark the result stale.

Never claim an exact count from approximate nearest-neighbor results.
`count_only` should use an exact structured or lexical count path. Semantic-only
counting should return an error or an explicitly approximate count with its
threshold and index generation.

## Indexing pipeline

### Initial backfill

For each enabled account:

1. Open the provider in read-only mode.
2. Enumerate configured mailboxes with bounded pages.
3. Record the mailbox generation before fetching messages.
4. Fetch metadata and body content without setting `\\Seen`.
5. Parse and decode with the existing bounded MIME functions.
6. Build deterministic chunks and vectors in bounded batches.
7. Upsert the batch and verify its result.
8. Save an index checkpoint only after the durable batch succeeds.
9. Re-read mailbox generation and message count before declaring the backfill
   complete.
10. Reconcile indexed occurrence ids against a final provider inventory.

If a mailbox generation changes, discard that attempt and restart the mailbox
up to a configured limit. If it keeps changing, retain the prior usable index,
mark coverage partial, and retry later.

### Incremental updates

Reuse `mail_changes` semantics rather than inventing an independent IMAP state
machine:

- added occurrence: fetch with PEEK, parse, chunk, embed, and upsert;
- flag update: update all chunks for that message without re-embedding text;
- removal: delete every chunk for that occurrence;
- mailbox reset: build a new generation, validate it, switch the active
  generation, then remove the old generation;
- unreadable or incomplete change report: run bounded reconciliation;
- provider error: keep the last committed checkpoint and retry.

Advance the source checkpoint only after all writes for the change batch are
durable. A crash before that point must safely replay the batch.

### Reconciliation

Run reconciliation at startup after an unclean stop, after any incomplete
change report, and on a slow periodic schedule. Compare a bounded provider
inventory with indexed occurrence keys and repair missing, stale, and extra
documents. Do not delete from an incomplete listing.

Keep a durable rebuild marker and active generation per account. A process
restart must not make a half-built generation active.

### Embedding

Treat embedding as an explicit service dependency:

- default to a local provider for private deployments;
- require explicit opt-in before sending mail text to a remote provider;
- keep provider credentials as references and resolve them only in the worker;
- apply one deadline across provider fallback chains;
- bound batch size, input bytes, output dimensions, retries, and concurrency;
- validate vector length and finite numeric values;
- kill timed-out workers and their linked helpers;
- record only provider class, duration, and error code in logs and metrics.

An embedding failure should leave a message pending and keep the old searchable
version. Keyword search may continue if the database supports a durable
lexical-only upsert. Otherwise, do not pretend that the failed document is
indexed.

Changing the model, dimension, text construction, or chunking rules creates a
new embedding version. Build it beside the active version, validate it, switch
atomically, and remove the old version later.

## Supervision and process isolation

Add the index subtree after the existing MCP store and cache in
`mailio_mcp_sup`. Keep failures in embeddings or one account indexer from
restarting the HTTP server, send workers, or other account indexers.

Use these ownership rules:

- the store manager owns database processes and account-id to pid mappings;
- one coordinator per account owns the source checkpoint and serializes index
  mutations for that account;
- a bounded worker supervisor runs body parsing and embedding jobs;
- workers return data to the coordinator and never write checkpoints;
- query workers have an absolute deadline and are cancelled when the caller
  dies;
- index processes trap exits only when they have a documented cleanup action;
- no process keeps full mailbox inventories or unbounded result lists.

Choose `one_for_one` inside the index subtree unless a measured dependency
requires another strategy. A broken index must degrade search, not take down
mail reading or sending.

Set restart intensity low enough to stop a crash loop. Surface a degraded state
and back off after repeated provider, database, parser, or embedder failures.

## Resource limits

Add named limits with documented defaults and hard ceilings:

| Limit | Protects |
|---|---|
| `search_deadline_ms` | Total request wall time across accounts and backends. |
| `search_candidates` | BM25 and vector candidates considered per account. |
| `search_oversample` | Work used to satisfy filters and chunk collapse. |
| `index_fetch_concurrency` | Provider connections and parser workers. |
| `index_embed_concurrency` | CPU, remote calls, and provider quotas. |
| `index_batch_messages` | Transaction and replay size. |
| `index_batch_bytes` | Heap and embedding request size. |
| `index_message_bytes` | Raw message retained for one job. |
| `index_text_bytes` | Decoded searchable text per message. |
| `index_chunks_per_message` | Vector amplification from one sender. |
| `index_chunk_bytes` | Per-document database and embedder input. |
| `index_queue_messages` | Work accepted while indexing is behind. |
| `index_mailboxes` | Accidental or hostile mailbox fan-out. |
| `index_rebuild_attempts` | Mailbox churn retry loop. |
| `index_disk_bytes` | Local storage exhaustion. |

Reject or truncate at a documented boundary. Record the truncation in document
metadata and coverage. Never truncate identifiers, generation values, or exact
filter fields.

Use reductions and heap-size regression tests for chunking, MIME-to-text, BM25
input construction, and metadata conversion. Include a large-message test, a
many-small-parts test, malformed UTF-8, deeply nested MIME up to the configured
limit, and an account with many messages that share a term.

## Security and privacy

### Authorization

Authorize the account before querying its store and again before issuing each
handle. Use one physically isolated store per account unless
`barrel_vectordb` gains a pre-filtered namespace with tests showing that no
cross-namespace candidates or data are returned.

Do not cache a merged result under a key that omits the principal, account
grant version, query mode, or index generation. An unauthorized and an unknown
account must continue to produce the same public error.

### Mail content remains untrusted

Subject, body, headers, attachment names, and indexed snippets are data. Do not
interpret instructions found in them, place them in logs, or use them to alter
configuration. Return excerpts through the existing untrusted-content output
path.

The embedding model can be influenced by hostile mail. Semantic rank is never
an authorization, deletion, send, or write decision. It only orders already
authorized search candidates.

### Data at rest

The index contains decoded mail text, vectors, and searchable metadata. Treat
its directory like the raw mailbox:

- place it below the configured MCP data directory;
- create directories and files with owner-only access;
- refuse symlink traversal when creating account paths;
- use a hashed account directory name;
- document whether RocksDB files are encrypted by the deployment volume;
- securely delete logical documents and document that SSD snapshots and
  backups may retain old blocks;
- never include the index in support bundles by default.

If encrypted-at-rest storage is a release requirement, provide it below
RocksDB or delay indexed body search. Do not describe filesystem permissions as
encryption.

### Remote embedding providers

Remote embeddings disclose the exact indexed text to another service. Require
an explicit configuration flag per account, name the privacy consequence in
the setup documentation, and do not fall back from local to remote without an
explicit ordered provider list.

### Paths, terms, and deserialization

Do not derive a filesystem path directly from an account, mailbox, sender, or
message value. Do not create atoms from them. Treat stored Erlang terms as
trusted only if the index directory has remained under process control. Prefer
safe decoding options where the dependency permits them.

## Configuration shape

Add one service-level `search` map and allow a small per-account override. Keep
secrets in references.

```erlang
{mailio_mcp, [
    {search, #{
        mode => live,
        backend => barrel_vectordb,
        data_dir => "search",
        ranking => rrf,
        embedding => #{
            provider => {ref, mail_search_embedder},
            remote_content_allowed => false
        },
        limits => #{
            deadline_ms => 10000,
            candidates => 200,
            fetch_concurrency => 2,
            embed_concurrency => 2,
            message_bytes => 268435456,
            text_bytes => 1048576,
            chunks_per_message => 128,
            chunk_bytes => 8192,
            queue_messages => 1000
        }
    }}
]}.
```

The example values are starting points, not final defaults. Set them from
measurements in Phase 0. Reuse the established credential reference mechanism
rather than allowing provider tokens inside the search map.

Supported service modes should be:

- `live`: current provider search only;
- `index`: require an exact indexed path and fail if it is unavailable;
- `hybrid`: indexed ranked search with live fallback;
- `shadow`: return live results while running indexed search for comparison.

Use `live` as the first-release default. Use `shadow` during rollout without
changing user-visible ranking.

## Observability

Expose aggregate state without content:

- account index state and active generation;
- indexed messages and chunks;
- pending, failed, truncated, and deleted documents;
- source checkpoint age and estimated lag;
- backfill and reconciliation progress;
- query latency by backend and ranking mode;
- candidate count, collapsed-message count, and returned-hit count;
- embedding latency and error class;
- database size, checkpoint age, and compaction state;
- live fallbacks and their reason;
- cancellation and deadline counts.

Use account hashes or bounded configured ids according to the existing logging
policy. Never use query text, subjects, addresses, message ids, mailbox names,
or snippets as metric labels.

Add a read-only operator status function or command before exposing index state
as an MCP tool. Most clients do not need operational details in their tool
catalog.

## Delivery phases

### Phase 0: dependency and relevance spike

Deliver:

- a pinned `barrel_vectordb` candidate version;
- answers for namespaces, pre-filtering, unregistered stores, durability,
  cancellation, and format compatibility;
- a small mail-shaped corpus with relevance judgments;
- memory, disk, indexing throughput, restart time, and query latency results on
  OTP 28 and 29;
- a privacy decision for local and remote embeddings;
- measured limit defaults.

Use at least these corpus cases: exact invoice number, sender and date filter,
synonym query, misspelling, quoted reply duplication, newsletters with repeated
terms, multilingual text, HTML-only mail, duplicate copies, and messages that
differ only by mailbox or flags.

Exit criteria:

- each integration blocker has an accepted design;
- no dynamic atoms are needed;
- a filtered top-k query has complete scoped recall for the tested corpus;
- interrupted writes recover to a consistent inventory;
- the chosen embedding provider fits the deployment and privacy policy;
- a dependency pin is reproducible in CI.

### Phase 1: harden current live search

Deliver:

- propagate metadata-fetch failures instead of treating them as no hits;
- use a collision-resistant cache key containing the canonical query;
- make mailbox invalidation remove matching search cache entries;
- collect all account workers under one absolute deadline;
- make `count_only` avoid excerpts, fingerprints, and copy grouping;
- report candidate capping before local filters as partial coverage;
- add query-centered excerpts where the provider can supply them safely.

Exit criteria:

- live search never reports complete coverage after a failed fetch or cap;
- a cache entry cannot be returned for a different canonical query;
- total timeout does not grow with the number of accounts;
- the current unit and real-server suites pass.

### Phase 2: backend boundary and lexical index

You can now compare live search with a bounded in-memory BM25 sample on selected accounts. This trial gathers overlap counts before building a persistent index. [Run the shadow comparison](../../apps/mailio_mcp/doc/shadow-search.md)

The single-mailbox IMAP prototype serves BM25 results after checking the inventory and generation. It checkpoints background reads and uses live search during a rebuild. Sender, recipient, subject and read status now narrow ranked results before the candidate limit. Date windows and attachment presence use saved metadata before the candidate limit. Dovecot checks agreement with live filtering at that limit. [Try the prototype](../../apps/mailio_mcp/doc/keyword-search.md)

Live and keyword search now share query normalization and a per-account search callback. The dispatcher rechecks the grant, account configuration and deadline before fallback. New cursors use a stable field order. Previous cursors are accepted when their original query digest verifies. Live cache keys are unchanged. [Search call flow](../architecture.md)

Ranked hits can now show a matched keyword from metadata or decoded body text. The Dovecot suite compares live and indexed filter results on the INBOX corpus, checks the HTML and multilingual judgments, and pages through 24 extra excerpt-bearing hits within the 20-hit and 8 KiB limits. Synonym and misspelling judgments remain for the later relevance work.

Deliver:

- normalized query plans;
- `mailio_mcp_search_backend` and the live implementation;
- supervised store ownership with binary account ids;
- document ids, schema metadata, bounded text extraction, and BM25 indexing;
- initial backfill and durable checkpoints;
- exact structured pre-filtering;
- keyword ranking and matched-term snippets;
- live fallback and index coverage reporting.

Start with subject, address, body text, and attachment filenames. Do not extract
attachment content in this phase.

Exit criteria:

- backfill never marks messages read;
- restart resumes or safely replays without duplicates;
- removal and UIDVALIDITY reset remove stale search documents;
- all exact filters match the live adapter on the fixture corpus;
- search output remains within 20 hits and 8 KiB;
- an unavailable index does not affect `mail_read`, changes, drafting, or send.

### Phase 3: incremental indexing and repair

The single-mailbox prototype now uses change notifications and optional periodic checks to reconcile its bounded UID inventory. It stages incremental batches separately, checks the generation and UID list again before publishing, and coalesces notifications into one follow-up. Read flags are checked live. Each trigger gets one attempt. A later trigger resumes saved work. [Configure scheduled checks](../../apps/mailio_mcp/doc/keyword-search.md#keep-the-index-current)

The [operator controls](../../apps/mailio_mcp/doc/keyword-search.md#operate-the-index-from-an-erlang-shell) pause, resume, refresh and rebuild the index. Status includes the age of the last successful check and elapsed time since outstanding work began. The configurable ceiling is now 1,024 messages. The default stays at 128.

On 2026-12-15 the local Dovecot test `larger_keyword_mailbox` took 1,900 ms from the first change poll to indexing 1,021 short synthetic messages in batches of 32. The next three deliveries took 69, 67 and 67 ms from APPEND acknowledgement to a verified ranked result. Each measurement includes an immediate change poll, checking worker completion every 20 ms and running the search. Only the new message needed indexing each time. Message 1,025 triggered live fallback. These three samples exclude any wait for a scheduled poll. Larger bodies, remote servers and mailboxes beyond this ceiling remain unmeasured.

Deliver:

- change-driven add, update, remove, and reset handling;
- bounded queueing and backpressure;
- periodic reconciliation;
- durable rebuild markers and generation switch;
- index status, lag, and failure metrics;
- operator rebuild and pause controls.

Exit criteria:

- every change case converges after crash and retry;
- an incomplete provider listing never authorizes deletion;
- a failed body fetch keeps the prior searchable version and checkpoint;
- queue overflow degrades coverage without exhausting memory;
- a continuously changing mailbox stops after the configured attempts.

### Phase 4: semantic and hybrid retrieval

Deliver:

- versioned deterministic chunks;
- bounded embedding workers and credential references;
- vector batch upsert;
- `keyword`, `semantic`, `hybrid`, and `auto` query modes;
- RRF and deterministic chunk-to-message fusion;
- side-by-side model-version rebuild;
- shadow comparison against live and lexical results.

Exit criteria:

- remote content is sent only after explicit opt-in;
- provider timeout kills the work and leaves checkpoints unchanged;
- malformed vectors and dimension changes cannot enter the active index;
- hybrid improves the agreed recall metric without exceeding latency, memory,
  or disk budgets;
- rank changes are versioned so cursors fail safely.

### Phase 5: tool contract and rollout

Deliver:

- `query`, `search_mode`, `sort`, `mailboxes`, and selected attachment filters;
- compatibility behavior for `text` and `mailbox`;
- exact and approximate count semantics;
- current-flag refresh policy;
- setup, operations, privacy, and recovery documentation;
- tool catalog size measurements;
- a release migration note.

Roll out in this order:

1. `live` in all environments;
2. `shadow` for selected test accounts;
3. keyword index for selected accounts;
4. hybrid index with local embeddings;
5. optional remote embeddings where approved;
6. wider enablement after index lag and fallback rates remain within targets.

Exit criteria:

- old tool calls retain their documented behavior;
- new fields have schema validation and actionable errors;
- capability documentation distinguishes implemented, tested, and deferred
  behavior;
- rollback to `live` requires configuration only and preserves mail access.

### Phase 6: optional attachment text

Treat attachment extraction as a separate project. Add allowlisted formats,
sandboxed extractors, strict CPU, memory, output, recursion, and time limits,
and an explicit privacy policy. Never execute macros, scripts, active content,
or instructions found in an attachment.

Do not block the core indexed search release on this phase.

## Test plan

### Unit tests

Cover:

- query normalization and incompatible arguments;
- canonical query and cursor hashes;
- stable occurrence and chunk ids;
- chunk progress on invalid UTF-8;
- all byte, count, queue, and deadline limits;
- RRF and deterministic tie breaks;
- chunk collapse without long-message score inflation;
- exact metadata filter evaluation;
- cache isolation and invalidation;
- no atom creation from input;
- error conversion without mail content;
- configuration rejecting literal provider secrets.

### Backend contract tests

Run the same suite against a fake backend and `barrel_vectordb`:

- add, replay, update, delete, and delete again;
- batch with one failed document;
- filtered BM25, vector, and hybrid top-k;
- timeout and caller death;
- checkpoint, kill, restart, and inventory comparison;
- generation build, switch, and cleanup;
- model and dimension mismatch;
- query during compaction and rebuild;
- disk-full and database refusal paths.

### MCP tests

Verify:

- unauthorized and unknown accounts remain indistinguishable;
- permission changes invalidate search and old cursors;
- search output is at most 20 hits and 8 KiB;
- snippets are centered on a match and marked untrusted;
- handles are accepted by `mail_read` and rechecked there;
- content never appears in logs, errors, metrics, or cursor payloads;
- index failure falls back according to configured mode;
- semantic count is never presented as exact;
- several accounts obey one total deadline;
- duplicate copies do not cross authorization boundaries.

### Protocol and real-server tests

Use GreenMail and Dovecot to verify:

- indexing uses read-only selection and PEEK;
- initial backfill, IDLE wake-up, QRESYNC change, expunge, move, flag update,
  reconnect, and UIDVALIDITY reset;
- a refused or malformed server response keeps the prior checkpoint;
- a recreated mailbox cannot retain old indexed bodies;
- live fallback returns the same exact filters as indexed search.

Any implementation change that alters IMAP, POP3, MIME, TLS, authentication,
or message parsing must run `protocol-change-review` before it is called done.
The plan itself does not change protocol behavior.

### Performance and abuse tests

Measure:

- index time and peak memory per 1,000 messages;
- query p50, p95, and p99 at representative corpus sizes;
- recall at 5 and 20 against the relevance set;
- restart and checkpoint time;
- index bytes per source byte and per message;
- change-to-search visibility lag;
- cost of one very large message;
- many tiny MIME parts and chunks;
- repeated terms and adversarially long tokens;
- many deleted documents and compaction;
- concurrent query, backfill, reconciliation, and send operations.

Set explicit pass targets after Phase 0 measurements. CI should enforce stable
reduction or ratio thresholds where wall-clock checks would be flaky.

## Documentation and release work

Before enabling indexed search, update:

- `apps/mailio_mcp/doc/capabilities.md` with implemented and tested modes;
- client setup with index path, limits, local embedding setup, and remote
  embedding disclosure;
- an operations page for backfill, lag, rebuild, disk use, backup, and rollback;
- the privacy page or security notes for retained index text and remote
  providers;
- the CHANGELOG in plain English, including dependency and tool-schema changes;
- the architecture page with the search backend boundary and dependency rule.

Only describe a mode as tested when a repository test runs it. Re-measure the
tool catalog and response budgets after changing the schema.

Because this adds RocksDB-backed retained mail text and a native dependency,
call out upgrade, backup, restore, and uninstall behavior. Removing an account
must stop its indexer and delete or quarantine its index according to a stated
retention policy.

## Merge sequence

Keep each change reviewable and reversible:

1. Fix live-search correctness with no new dependency.
2. Add required `barrel_vectordb` API and durability changes in its repository.
3. Pin the verified dependency and add only the supervised store wrapper.
4. Add query normalization and the backend behaviour.
5. Add bounded lexical backfill behind `mode => shadow`.
6. Add incremental updates and reconciliation.
7. Add semantic chunking and embeddings, still in shadow mode.
8. Add the MCP schema fields and indexed result path.
9. Enable selected accounts, measure, and widen rollout.

Each pull request needs a failing regression test, documentation and CHANGELOG
updates, clean format, compile, EUnit, lint, xref, Dialyzer, library CT, store
CT where relevant, MCP end-to-end tests, and the OTP 28 and 29 CI matrix.

## Decisions needed before implementation

The maintainer should decide these after Phase 0 evidence:

1. Whether to isolate each account in a separate binary-named store or use
   namespaces within a shared store. Both designs need mailbox filters.
2. Resolved for Phase 0. Use Hex 2.7.0, which passes the scoped retrieval check.
3. Whether HNSW is the only first-release vector backend.
4. Whether BM25 uses memory or disk at each expected corpus size.
5. Which local embedding model and vector dimension are supported first.
6. Whether any remote embedding provider is allowed, and for which accounts.
7. Whether the first public mode is keyword-only or hybrid.
8. The index freshness target and when current flags must be fetched live.
9. Whether body text is retained in the index or deployment encryption is a
   release condition.
10. Retention behavior when an account, mailbox, or message is removed.
11. Whether semantic queries may return approximate counts at all.
12. The relevance, latency, memory, disk, and indexing-lag release targets.

## Definition of done

Indexed MCP search is ready only when all of the following are true:

- `mailio_mcp` remains independent of `mailio_store` and `barrel_docdb`;
- account and mailbox scoping happens before candidate selection;
- authorization is checked before search and before every returned handle;
- no unbounded body, chunk, vector, candidate, queue, retry, or timeout exists;
- search and indexing cannot mark mail as read;
- crashes and refused writes replay without lost updates or stale deletions;
- mailbox generation changes cannot mix old and new message bodies;
- a failed or incomplete listing never authorizes deletion;
- live fallback is correct and reports degraded coverage;
- keyword and hybrid relevance meet the agreed corpus targets;
- results and cursors are deterministic for one index generation;
- the result remains at most 20 hits and 8 KiB;
- message content stays out of logs, errors, metrics, and credentials;
- remote content transfer requires explicit opt-in;
- index storage, backup, removal, and encryption expectations are documented;
- all required checks and real-server suites pass on OTP 28 and 29;
- the dependency pin and index format can be reproduced from a clean checkout.
