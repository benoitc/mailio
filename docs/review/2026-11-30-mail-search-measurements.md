# Mail search measurements with barrel_vectordb 2.7.0

Use these results to choose how to trial indexed search in mailio. Memory BM25 is a candidate for shadow keyword search. Disk BM25 needs recovery across an interrupted batch before mailio can trust its inventory. A synchronous embedder can also hold the store after a search deadline expires. Keep live search as the user-facing backend while testing these cases. [Published package](https://hex.pm/packages/barrel_vectordb/2.7.0)

## Relevance

The probe indexed 12 synthetic messages and ran ten judged queries on each BM25 backend. Eight used BM25 over subject, sender, recipient and visible body text. The sender/date query applied both constraints directly to metadata. The mailbox/flag query combined BM25 with an exact predicate. The probe supplied the structured constraints. These runs exercise search in the database with prepared input. [Corpus and judgments](../../apps/mailio_mcp/test/fixtures/mail_search_corpus.terms)

| Query | Relevant IDs recovered at 5 and 20 |
|---|---:|
| Invoice number | 3/3 |
| Sender and date | 2/2 |
| Holiday and vacation | 1/1 |
| Misspelling plus “digest” | 3/3 |
| Quoted invoice reply | 3/3 |
| Repeated newsletter terms | 3/3 |
| French text | 1/1 |
| HTML body | 1/1 |
| Invoice copies as separate occurrences | 3/3 |
| Mailbox and unread flag | 1/1 |

Both backends returned all 21 judged occurrences across the ten queries. The repeat invoice judgments share documents. Copies were counted before grouping. HTML text came from mailio’s HTML text extractor. The word “scarves”, which appears only in the HTML, found the intended message.

The stronger single-term controls exposed a limit of the keyword baseline. “wekly” alone found none of the three weekly newsletters, and “leave” alone did not find the holiday request. The passing multiword queries had literal matches. Semantic relevance still needs an embedding model and independent judgments. Synthetic vectors in the timing runs only exercise the retrieval path.

Three fixture corrections affect interpretation. The reply sent *to* billing was removed from the exact-sender judgment. The positive unread query now names Newsletters, where the unread budget message lives. Separate controls expect zero for unread INBOX and for billing on the wrong day. The French body and query now use explicit UTF-8 bytes.

## Query latency and index cost

Each row is one fresh VM on the same arm64 macOS machine. The probe repeated the 12 short fixture messages with distinct IDs, 16-dimensional synthetic vectors and 100 hash buckets. Each query requested five hits in one bucket (about 1% of the store). At 1,000 documents only three lexical hits matched. Vector and hybrid returned five. Each mode ran once to warm up, then 100 times sequentially. Values are p50 / p95 / p99 in milliseconds. There was no concurrent ingestion or embedding network call.

| OTP | Documents | BM25 backend | Keyword (ms) | Vector (ms) | Hybrid (ms) |
|---|---:|---|---:|---:|---:|
| 28 | 1,000 | memory | 0.42 / 0.50 / 0.60 | 4.33 / 5.30 / 5.74 | 5.03 / 6.37 / 6.62 |
| 28 | 1,000 | disk | 2.26 / 3.22 / 3.32 | 3.93 / 5.10 / 5.45 | 7.16 / 8.60 / 9.75 |
| 28 | 10,000 | memory | 2.04 / 2.44 / 2.58 | 10.28 / 11.75 / 13.83 | 24.26 / 27.73 / 30.54 |
| 28 | 10,000 | disk | 9.16 / 14.04 / 21.08 | 11.33 / 17.08 / 23.84 | 28.80 / 44.24 / 65.50 |
| 29 | 1,000 | memory | 0.71 / 1.71 / 3.32 | 14.61 / 23.95 / 37.90 | 16.36 / 24.69 / 27.07 |
| 29 | 1,000 | disk | 11.16 / 15.60 / 19.64 | 4.35 / 5.30 / 9.27 | 7.38 / 9.08 / 10.43 |
| 29 | 10,000 | memory | 1.74 / 1.97 / 2.04 | 10.62 / 12.37 / 20.60 | 23.25 / 32.45 / 34.47 |
| 29 | 10,000 | disk | 8.62 / 25.58 / 29.00 | 11.36 / 14.86 / 17.81 | 25.73 / 34.01 / 36.93 |

Build covers batches of 100, including generation of the test vectors. Reopen includes the work needed for the store to accept reads. File size sums logical lengths after close and reopen. Peak RSS is the high-water mark of the entire escript process, including native allocations and startup, as returned by macOS wait4. It does not measure retained memory.

| OTP | Documents | BM25 backend | Build (s) | Checkpoint (ms) | Reopen (ms) | Files (MiB) | Peak RSS (MiB) |
|---|---:|---|---:|---:|---:|---:|---:|
| 28 | 1,000 | memory | 0.44 | 1.9 | 128.9 | 0.66 | 116.0 |
| 28 | 1,000 | disk | 0.58 | 1.4 | 299.0 | 1.05 | 107.2 |
| 28 | 10,000 | memory | 11.52 | 50.4 | 334.9 | 5.18 | 228.5 |
| 28 | 10,000 | disk | 19.57 | 141.9 | 1436.6 | 5.93 | 207.0 |
| 29 | 1,000 | memory | 0.47 | 1.8 | 186.3 | 0.66 | 133.0 |
| 29 | 1,000 | disk | 1.34 | 2.2 | 310.7 | 1.05 | 109.0 |
| 29 | 10,000 | memory | 12.23 | 47.6 | 382.3 | 5.18 | 242.9 |
| 29 | 10,000 | disk | 15.40 | 52.2 | 552.3 | 5.94 | 210.8 |

The searchable text totaled 112,567 bytes at 1,000 documents and 1,125,817 bytes at 10,000. These warm-query percentiles can guide a shadow trial. Measure full-length mail, production embedding dimensions, cold searches and concurrent accounts before setting a service deadline or provisioning memory.

## Cancellation

The probe requested a vector search with an empty scope, observed the full-scan worker start, killed the request process and released the fixture predicate. It waited for the worker to exit, verified zero running and queued scans, and issued another store request. The worker released its slot on both OTP versions once the predicate returned. This checks cancellation between scan batches. A predicate that stays blocked inside a batch needs its own bound.

A second test entered a controlled embedder through the public text-search API. The embedder ran in the store process. After the request process died, another caller waited at least 250 ms for an ordinary count. It completed after the probe released the embedder. The positive control supplied a precomputed vector to hybrid search and returned five hits without calling the stalled embedder. Mailio should compute query vectors in a separately supervised, deadline-bound worker and pass a completed vector to the store. A request timeout alone cannot release a blocked in-store callback.

## Interrupted writes

The probe started a disposable Erlang VM, stored and checkpointed one message, then submitted a batch of 512 more. A local call trace observed UID 256 entering BM25 indexing after the RocksDB document batch committed. The probe suspended the store, checked its stack and stopped that VM before the batch returned. A fresh store opened the same directory and compared each stored ID and text to the keyword hits.

| BM25 backend | Documents readable by ID after restart | Keyword result |
|---|---:|---|
| Memory | 513/513 | All 513 IDs recovered |
| Disk | 513/513 | 257/513 searchable in the recorded runs on OTP 28 and 29 |

The previously acknowledged message remained searchable in both cases. This demonstrates disagreement between readable documents and the disk keyword index during an **unacknowledged** write. A clean reopen had passed for both backends. Before enabling disk BM25, require recovery that checks the keyword index against the durable inventory, or rebuild it from authoritative data and verify the resulting IDs. Other operations, host power loss and filesystem failures require separate checks.

## Reproduce

From the repository root, activate one OTP version and create a fresh build directory. Repeat for the other OTP version. The script loads the published dependency from the current directory and compiles the three existing mailio text and date helpers from the checkout using the active OTP.

```sh
source_dir="$PWD/docs/review/phase0-hex"
probe="$source_dir/measure.escript"
build_dir=$(mktemp -d)
git -C "$build_dir" init -q
cp "$source_dir/rebar.config" "$source_dir/rebar.lock" "$build_dir/"
cd "$build_dir"
rebar3 compile
escript "$probe" relevance
escript "$probe" scale memory 1000
escript "$probe" scale disk 1000
escript "$probe" scale memory 10000
escript "$probe" scale disk 10000
escript "$probe" cancel
escript "$probe" recovery memory
escript "$probe" recovery disk
```

On 2.7.0, the cancellation and disk recovery commands exit nonzero when they observe the outstanding failures. The recovery command creates a new temporary directory and interrupts only its child VM. The other measurements run independently. [Measurement script](phase0-hex/measure.escript)
