# BM25 shadow trial on IMAP and POP3

Use these results to judge whether to prototype a persistent keyword index. This run used the merged mail search service at `9fc6423`, Hex `barrel_vectordb` 2.7.0 and one disposable GreenMail 2.1.3 mailbox on loopback. Both protocols searched the same nine synthetic INBOX messages. Live search supplied every public response.

## Rollout decision

Continue the trial on IMAP test accounts. Keep POP3 accounts out of the shadow allowlist when unread state must be preserved. GreenMail 2.1.3 marked every sampled message as read during POP3 body retrieval. Leaving shadow mode off preserved unread state for the same live POP3 query.

The mailbox had nine messages. Only UID 9 was initially read. Each control began with that same state, and an independent read-only IMAP connection inspected the flags afterward.

| Action on the disposable account | UIDs marked read afterward |
|---|---|
| POP3 `TOP 1 0` followed by `QUIT` | 9 |
| POP3 `RETR 1` followed by `QUIT` | 1, 9 |
| Fresh live POP3 search for `scarves`, empty local metadata cache | 9 |
| Same fresh search and cache state with the full shadow sample | 1 through 9 |

The shadow search retrieved bodies for all nine candidates, including the eight that did not match. The POP3 client sent no flag command. The raw retrieval control reproduced the server's flag change with one message. This establishes the behavior on this server. Validate unread state on each provider before considering POP3 background reads.

## Results by protocol and sample size

The ten queries have 15 relevant query-message pairs in total. The same newsletter can be relevant to several queries. Each cell below sums across the ten queries. Search returned up to 20 results, more than the mailbox size.

| Protocol | Messages sampled | Relevant pairs in sample | Live found / relevant | BM25 found / relevant | Shared hits | Extra irrelevant BM25 hits | Median worker time |
|---|---:|---:|---:|---:|---:|---:|---:|
| IMAP | 9 | 15 | 7/15 | 11/15 | 7 | 0 | 1.76 s |
| POP3 | 9 | 15 | 1/15 | 11/15 | 1 | 0 | 2.13 s |
| IMAP | 3 | 2 | 7/15 | 2/15 | 1 | 0 | 0.70 s |
| POP3 | 3 | 2 | 1/15 | 2/15 | 0 | 0 | 0.82 s |

## Which searches changed

These counts show relevant occurrences retrieved in each run, identified against the fixture judgments. The complete sample used the default cap of 16. The last two columns show how much BM25 could recover with a cap of three.

| Text | Relevant | Live IMAP | Live POP3 | BM25 full, IMAP / POP3 | BM25 capped, IMAP / POP3 |
|---|---:|---:|---:|---:|---:|
| `2026-114` | 1 | 1 | 1 | 1 / 1 | 0 / 0 |
| `coffee grinder` | 1 | 1 | 0 | 1 / 1 | 0 / 0 |
| `vacation days` | 1 | 1 | 0 | 1 / 1 | 0 / 0 |
| `café` | 1 | 0 | 0 | 1 / 1 | 1 / 1 |
| `scarves` | 1 | 1 | 0 | 1 / 1 | 1 / 1 |
| `erlang` | 3 | 3 | 0 | 3 / 3 | 0 / 0 |
| `wekly digest` | 3 | 0 | 0 | 3 / 3 | 0 / 0 |
| `wekly` | 3 | 0 | 0 | 0 / 0 | 0 / 0 |
| `leave` | 1 | 0 | 0 | 0 / 0 | 0 / 0 |
| `xylophonetrial` | 0 | 0 | 0 | 0 / 0 | 0 / 0 |

## How to interpret the trial

- POP3 live search checks headers. The shadow worker read the body and found the coffee order, the vacation approval and the HTML-only mention of scarves. GreenMail's live IMAP search also found those three body matches.
- BM25 found all three newsletters for `wekly digest`. All three subjects contain `digest`. The standalone typo `wekly` and the synonym `leave` returned zero relevant results, even with full sample coverage.
- A three-message sample excludes relevant mail before ranking. Compare the number of relevant pairs present in the sample with the number BM25 retrieved. A persistent index would address sample coverage. Typo and synonym retrieval need separate work.
- Times include local mailbox listing, reading, text extraction, indexing and ranking. Each query ran once per configuration. These timings do not establish production latency or memory requirements.

## How the measurements were made

1. Load the nine INBOX messages from the [checked-in corpus](../../apps/mailio_mcp/test/fixtures/mail_search_corpus.terms) in file order. Give each occurrence a distinct fixture Message-ID. Preserve its sender, recipient, subject, date, and flags. Render the HTML fixture as HTML-only. Read the same mailbox through IMAP and POP3.
2. Run the ten text queries above through `mailio_mcp_search:run/2` with refresh enabled, sent date as the time basis, copy grouping off, and a 20-result limit. Use a five-second worker deadline. Run once with a sample size of 16, then repeat with three. There were 40 public searches.
3. Resolve each public hit to its fixture occurrence. The worker reports counts only. To measure BM25 recall, run a second comparison against the same mailbox and query, supplying the judged occurrences as the reference set to `mailio_mcp_shadow:offer/7`. Its overlap is the number of relevant BM25 hits. Verify that sample size, cap status, and BM25 result count match the public search's comparison on each repeat. All 40 paired checks completed.
4. Use the invoice, coffee order, holiday approval, French message, HTML message and three newsletters as the positive targets indicated by their fixture text. The standalone typo targets the same three newsletters, and `leave` targets the holiday approval. The invented term has no relevant occurrence. The trial covers keyword retrieval in one mailbox. Cross-mailbox filters, public ranking order, larger mailboxes and semantic retrieval need separate evaluation.
