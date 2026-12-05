# Compare keyword search with BM25

Use this trial to see which messages live search and BM25 both find in a small mailbox sample. You can try it on an account whose owner permits background message reads. The caller still receives the live search response, including its usual ordering, copy grouping and cursor.

## Enable the trial

Choose an IMAP account if you need to preserve unread flags. A POP3 server can mark every sampled message as read when it serves the body, even if the message does not match your query. This happened on GreenMail 2.1.3. [Trial results](../../../docs/review/2026-12-02-bm25-shadow-trial.md)

Add this setting to the mailio_mcp section of your configuration and restart the MCP service. Replace the account ID with one you have configured.

```erlang
{search, #{
    mode => shadow,
    accounts => [<<"work">>],
    sample_size => 16,
    deadline_ms => 5000
}}
```

Set the sample size between 1 and 32 messages and the deadline between 1 and 30,000 milliseconds. The example uses the defaults. An account's lower candidate limit still applies. Remove the setting and restart to disable the trial.

Run a text search on one account and one mailbox. For POP3 use the sent date as the time basis. Use a fresh first page with no date, header, attachment or flag filters. The service skips count requests, partial live responses, cached reads and text over 512 bytes. You can pass `refresh=true` to repeat a comparison. The service accepts one comparison at a time and drops offers while busy.

## Read the comparison

In the service's Erlang shell, evaluate:

```erlang
mailio_mcp_shadow:status().
```

You see the worker state, totals for completed, failed and timed-out comparisons, and the most recent successful comparison. Totals start again when the service or the comparison supervisor child restarts.

| Field in `last` | How to read it |
|---|---|
| `sampled`, `sample_capped` | Number of distinct occurrences indexed and whether the provider limited the sample. |
| `live_top`, `bm25_top` | Number of live occurrences in date order and BM25 matches in score order, each up to the requested page size or 20, whichever is smaller. The comparison uses occurrences before copy grouping and output trimming. |
| `live_in_sample` | How many of those live occurrences were available for BM25 to find. |
| `overlap` | Number of occurrences in both result sets. If many live hits fall outside the sample, a low overlap tells you little about ranking. |
| `elapsed_ms` | Time to list the sample, read messages, build the index and run the query. |

The worker lists the mailbox independently of the search text. It rechecks read access for each message and indexes up to 4,096 bytes of decoded body text, 512 bytes of subject, and bounded address and attachment names. It excludes quoted replies from the body. The provider may transfer more bytes to decode a message, especially on POP3, which retrieves the whole message under its existing size limit. Allow for one extra listing and up to one extra read per sampled message.

The BM25 index lives in worker memory for one comparison. There are no embeddings, external model calls or new files containing search text. Existing provider metadata caching still applies. Status contains aggregate numbers and flags. Compare the counts across searches when deciding whether to trial a persistent index. This sample measures overlap with live search. Measuring recall requires relevance judgments.
