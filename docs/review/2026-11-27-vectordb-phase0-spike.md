# barrel_vectordb Phase 0 spike: findings and proposed designs

Use this report to decide which published vector database release can back
mail search. It records the Hex package results and the earlier standalone
experiments. [Implementation plan](2026-11-26-mcp-search-with-barrel-vectordb-plan.md)

## Published release on 2026-11-30

Hex published `barrel_vectordb` 2.7.0 with the metadata filter fix.
The probe pins this release and checks the five returned IDs against the
forty eligible fixture IDs. Each cell gives distinct eligible hits divided
by returned hits. The same lockfile and probe produced these results on OTP
28 and 29. [Hex release](https://hex.pm/packages/barrel_vectordb/2.7.0)

| BM25 backend | Vector | BM25 | Hybrid | Searchable fixture IDs before / after clean reopen |
|---|---|---|---|---|
| Memory | 5/5 | 5/5 | 5/5 | 50/50 |
| Disk | 5/5 | 5/5 | 5/5 | 50/50 |

Every hybrid hit included text and metadata. The Hex archive checksum
matched the lockfile: `0cadc1648c02e9462c0c7ff541c48e179984d03279b77f7fa64fdc2b9b3081ea`.

From `docs/review/phase0-hex` in a Git checkout, run:

```sh
rebar3 compile
escript probe.escript
```

The released implementation first checks approximate neighbors and can
fall back to a full scan for a narrow filter. Mailbox-scale latency,
cancellation and interrupted-write recovery were measured in the follow-up.
[Mail fixture, latency and crash results](2026-11-30-mail-search-measurements.md)
[Package documentation](https://hexdocs.pm/barrel_vectordb/2.7.0/readme.html#search-options)

## Published release checked on 2026-11-29

The latest stable release was [barrel_vectordb 2.6.0 on Hex](https://hex.pm/packages/barrel_vectordb/2.6.0).
The probe compiled the Hex package on OTP 29 with rocksdb 3.2.1. It inserted
50 documents in a batch and excluded the ten IDs covering both unfiltered
top fives. Forty documents remained eligible for a request for five. Each
cell below gives eligible hits divided by returned hits in the recorded run.

| BM25 backend | Vector | BM25 | Hybrid | BM25 hits before / after clean reopen |
|---|---|---|---|---|
| Memory | 0/0 | 0/5 | 2/5 | 50/50 |
| Disk | 0/0 | 0/5 | 2/5 | 50/50 |

Both stores accepted binary names and returned text and metadata on all five
hybrid hits. A clean reopen checks visibility after stop and start. Crash
recovery and cancellation require separate tests.

The Hex 2.6.0 archive SHA-256 was
`a559a834f0015371c6c9f0bc086db74f6186de7753574ff0fe2b53360f56f5cf`.

## Local fix in the active Barrel repository

Earlier on 2026-11-30, before 2.7.0 shipped, Hex listed Barrel 1.16.0 with a dependency on
`barrel_vectordb ~> 2.6`. The latest published vector package was still
2.6.0. The OTP 29 probe returned the same results as the table above for
both BM25 backends. Upstream main at `c36d693` had no changes under
`apps/barrel_vectordb/` since the local fix branched.
[Barrel 1.16.0 release metadata](https://hex.pm/api/packages/barrel/releases/1.16.0)

Commit `166ef8c` on local branch `fix/vectordb-scoped-retrieval` applies the existing metadata predicate
before the result limit in vector and BM25 search and in both hybrid branches.
The same 50-document probe returned five eligible results for every query
with memory and disk BM25. The regression suite also covers disk compaction,
read-only reopen, the persisted distance metric and both hybrid fusion modes.
All three new regression cases failed against the unmodified Hex package.
The patched app passed all 349 EUnit tests on both OTP 28 and OTP 29.

Filtered vector retrieval scans the durable vector inventory and retains
up to `k` candidates. Its latency at mailbox scale still needs measurement.
The published 2.7.0 results above supersede the local branch for dependency selection.

## Historical standalone checkout

The sections below record the original spike at `52823a9` and the local
standalone fixes at `2e2f9ac`. Use the published results above for the
mailio dependency decision.

### 1. The vector filter runs after the approximate top-k

`do_search/3` in `barrel_vectordb_server.erl` asks the index for K results
and applies the caller's `filter` fun afterwards, in
`combine_search_results/8`. A filtered query can return fewer results than
exist in scope.

Probe: 40 documents with `scope => a` (orthogonal to the query vector) and
10 documents with `scope => b` (identical to the query vector). A `k => 5`
query with `filter scope =:= a` returned **0 results**, although 40 in-scope
documents existed and 5 of them were the nearest in-scope matches.

Proposed design: mailio does not rely on the fun filter. Either

- barrel_vectordb gains a native metadata predicate that participates in
  candidate selection (search the HNSW with oversampling until K in-scope
  candidates are found or the candidate budget is spent), or
- mailio uses one store per account and keeps only mailbox-level filters in
  the store, so post-filtering can only shrink a same-mailbox result, and
  the caller treats a short page as partial coverage.

The second option needs no upstream change but cannot give complete scoped
recall for mailbox-level filters. The plan's acceptance check (place more
than top-k out-of-scope documents ahead of an in-scope match) only passes
with the first option. Recommended: the first option, with the same
predicate applied to BM25 and hybrid search.

**Status: fixed.** Vector, BM25, and hybrid search accept the same metadata
filter (`map()`, fun, `{'and', ...}`, `{contains, K, V}`, `{range, K, Lo,
Hi}`) and apply it during candidate selection: a filtered vector search
walks the metadata column family in key order and reads a vector only after
its metadata matches, keeping the best K eligible. The scoped-store test
places 20 out-of-scope documents ahead and still gets exactly the in-scope
keys for all three searches. The tradeoff the implementer names is real:
a filtered vector search no longer uses the ANN graph, it scans metadata.
That is the cost of complete scoped recall and needs measurement before the
limit defaults are set.

### 2. BM25 and hybrid search have no metadata filter

`do_search_bm25/3` takes only the query and K. `do_search_hybrid/3` merges
unfiltered BM25 results with post-filtered vector results, so hybrid mixes
scopes by construction.

Additional finding from the same probe: hybrid results carry only
`#{key, score}`. `rrf_merge/5` builds them "without metadata for now"
(`barrel_vectordb_server.erl`, `rrf_merge/5`), so a hybrid caller cannot
even apply the filter itself without a second lookup per key.

Proposed design: one filter shape accepted by vector, BM25, and hybrid
search, applied during candidate selection on both sides. Hybrid must return
the same result shape as the other searches, including metadata and text, or
mailio must fetch metadata itself after fusion. Fetching after fusion is
acceptable for mailio because the fused candidate set is bounded, but the
store must then say in its contract that fusion happens on ids only.

**Status: fixed.** Hybrid accepts the same filter and its results carry
`metadata` and `text` like the other searches (asserted for both `rrf` and
`linear` in the scoped-store test).

### 3. A fifth blocker: the batched write path never updates the BM25 index

Found during the spike. `process_writes_atomic/2`, the path every
`add`, `add_vector`, `add_batch` and `add_vector_batch` goes through, writes
RocksDB and the vector index and returns without calling `bm25_add/3`. The
BM25 update only happens in `do_add/5`, which the update and upsert paths
use.

Probe: 10 documents added through `add_vector/5`, BM25 search for a term in
every document returned **0 results** before any restart. The documents are
in RocksDB and in the vector index.

This makes the memory and disk BM25 backends unusable for mailio as is,
because the mail indexer would write through the batch path. Fix in
barrel_vectordb: `process_writes_atomic/2` updates the BM25 index with the
same text it commits to RocksDB, and a failed BM25 update fails the batch
(the plan requires that a successful return means the document and the
searchable indexes agree).

**Status: fixed, with a stricter failure model than proposed.** Single and
batch writes update BM25. A batch whose derived update fails does not fail
the whole batch: RocksDB has already committed, so the store replies
`{error, index_recovery_required}` and stops, and reopening replays the
stored text into both indexes. The interrupted-index-write test forces a
BM25 failure after the RocksDB commit and verifies the document is found by
vector and keyword search after the reopen. This matches the plan's
recovery rule (crashes and refused writes replay without lost updates)
better than an all-or-nothing batch would, because the inventory column
families stay authoritative.

### 4. Memory BM25 does not survive a restart, and nothing says so at runtime

`barrel_vectordb_bm25` documents that the in-memory index is not persisted;
`init_bm25/3` starts an empty index on every open.

Probe: 10 documents with text, graceful stop, reopen of the same path.
Count stayed 10 and vector search returned the same top hit, but BM25
search returned 0 results.

Proposed design: mailio uses the disk BM25 backend once blocker 3 is fixed,
or, if the memory backend is chosen for small accounts, the mail indexer
rebuilds the lexical index from its own durable checkpoint after every
start and reports index_building coverage until it has caught up. The store
should expose in `stats/1` which indexes are persistent and what a restart
costs, so the caller can tell "empty" from "rebuilding".

**Status: fixed by rebuilding from committed text.** Both BM25 backends
rebuild by replaying the text column family on open (`restore_bm25/5`), so
a restart never leaves keyword search empty, and `stats/1` reports
`bm25_recovery => replay_stored_text`. The cost is a full text replay at
startup, one of the two measurement items still open.

### 5. Store identity: an atom name is required only at start

`start_link/1` registers the store `{local, Name}` with `gen_batch_server`,
and `store_config()` types `name` as an required atom. Every other API
function passes the store reference straight to `gen_batch_server:call/3`,
which accepts a pid.

Probe: calls by pid work (`count/1` on the pid). Also confirmed the default
name: a config without `name` falls back to the same default atom, so two
anonymous stores collide on registration.

Proposed design, and the mailio side of it stays as the plan describes:
`mailio_mcp_search_store` owns a binary account id to pid map and never
derives an atom. What barrel_vectordb needs is small: let `start_link/1`
accept `name => undefined` (or a `{via, ...}` term) and skip registration,
returning the pid. Acceptance check: add and remove accounts repeatedly and
show the atom count does not grow.

**Status: fixed.** `name => undefined` starts an unregistered store on an
explicit path. The anonymous-atom-count test opens and closes 12 stores and
asserts the atom count does not move; a second test asserts two anonymous
stores hold separate inventories. Note the default name still exists: a
config without `name` and without a path falls back to the default atom, so
the mailio store wrapper must always pass either a path or `name =>
undefined`.

### 6. Bounded search: a one hour call allowance

`?LONG_TIMEOUT` is 3 600 000 ms and covers every search, embed, and write
call. A wedged embedder or index holds the caller for up to an hour.

Proposed design: mailio already runs every store call in its own worker
under the request deadline (`call_worker/2` in `mailio_mcp_search`), so the
MCP side is bounded regardless. The upstream fix stays desirable: replace
the fixed allowance with a per-call timeout parameter, and make the embedder
path cancellable so a timed-out embedding stops consuming CPU. Until then,
mailio's worker kill is the boundary, and the store may keep working after
the caller went away; the plan's indexer must therefore reconcile after
cancellations.

**Status: fixed.** Search and embed calls accept `timeout` (finite, invalid
values rejected). A timed read shares one budget across queuing, embedding,
and retrieval (`barrel_vectordb_deadline`), a foreign filter fun runs in a
linked worker that dies with the store or on budget expiry, and a blocked
callback and its linked helper are verified dead after both a timeout and a
caller kill in the bounded-read test. Writes still use the one-hour
allowance; mailio's worker kill remains the boundary there.

### 7. Smaller findings

- `count/1` returned the vector index size (`Mod:size(Index)`), not the
  durable document count. **Fixed: `count/1` now walks the RocksDB
  inventory column family**, and `stats/1` reports the same number.
- Metadata was deserialized with plain `binary_to_term/1`. **Fixed: decoded
  with the safe option; a stored term that creates atoms is rejected as
  `invalid_metadata` and a search that reads it fails closed** (the
  unsafe-stored-metadata test asserts the error, that no atom was created,
  and that the document count is unaffected).
- The store announced `filter` as a fun in `search_opts()`. **Fixed: the
  documented filter type is the structured predicate (map, and, contains,
  range); the fun form still works for local callers but mailio will pass
  structured filters only.**
- Version declarations disagreed: `src/barrel_vectordb.app.src` said
  `2.0.0`, the README said `1.4.0` in three places. **Partly fixed: the
  relx release version now says 2.0.0; the README and app source still need
  reconciling before a release is cut and pinned.**
- On main as reviewed, `rebar3 compile` failed with `warnings_as_errors`
  because several modules used the deprecated `catch` operator. Fixed on the
  branch `fix/deprecated-catch` of the barrel_vectordb checkout (7 files,
  mechanical `try ... catch` rewrites); with it, the repo compiles from a
  clean checkout and the full EUnit suite passes, which is what the pin's
  CI reproducibility needs. **Now included in
  `fix/scoped-search-durability` as its parent commit `e958adc`.**

## Dependency pin

Use the exact Hex package in [the probe configuration](phase0-hex/rebar.config).
Use 2.7.0 for the planned MCP integration. The standalone Git revisions above identify past experiments.

## Mail-shaped corpus

`apps/mailio_mcp/test/fixtures/mail_search_corpus.terms` holds a small
corpus with relevance judgments covering the ten cases the plan names:
exact invoice number, sender and date filter, synonym query, misspelling,
quoted reply duplication, newsletters with repeated terms, multilingual
text, HTML-only mail, duplicate copies, and messages that differ only by
mailbox or flags. The format is one Erlang term per line: a message map and,
per case, the list of message ids a correct search returns. The Phase 0
measurement script runs these judgments against the Hex package. MCP
backend contract tests belong to the subsequent implementation phase.

## What Phase 0 still needs

- Resolve the disk BM25 inventory mismatch on an interrupted batch before
  choosing it for a persistent mail index. Memory BM25 recovered the tested
  batch. Cover interrupted update, delete and checkpoint as well.
- Use externally computed, deadline-bound embeddings, then verify the
  integrated search path with a real provider and realistic workloads.
- Extend the 1,000- and 10,000-document measurements to representative mail
  and embedding dimensions before choosing deployment defaults.
- The embedding privacy decision: which local model and dimension are
  supported first, and whether any remote provider is allowed. This is a
  maintainer decision (plan, "Decisions needed before implementation",
  items 1 to 12).

## The probes

Two escripts against the existing test build of the barrel_vectordb
checkout, run outside both repositories:

- Probe 1 builds a store with 40 `scope => a` and 10 `scope => b` documents,
  then runs unfiltered, filtered, BM25, and hybrid queries, and checks atom
  growth for 20 named stores.
- Probe 2 adds 10 documents with text, stops the store gracefully, reopens
  the same path, and compares count, vector search, and BM25 search across
  the restart.

Results are quoted above. The probes are throwaway; the acceptance checks
they sketch belong in the barrel_vectordb test suite with the fixes.
