# Try a persistent IMAP keyword index

Use this prototype to search a small IMAP mailbox by subject, addresses, attachment names and the first 4,096 bytes of decoded body text. Matches use BM25 ranking. You opt in to keeping searchable terms on disk. Live search is the default.

## Choose a mailbox

Add the following entry to the `mailio_mcp` section of your configuration and restart the service. Choose one configured IMAP account. Protect the service data directory and its backups as you would the mailbox. The index contains readable terms and their frequencies, including words from private messages. It also stores sent, received and first-seen times and attachment counts. Use encrypted storage if your deployment requires it.

```erlang
{search, #{
    mode => imap_keyword,
    account => <<"work">>,
    mailbox => <<"INBOX">>,
    max_messages => 128,
    batch_size => 4,
    deadline_ms => 5000
}}
```

The example shows the default limits. You can set the mailbox limit from 1 to 1,024 messages, the checkpoint interval from 1 to 32 messages and the background deadline from 1 to 30,000 milliseconds. Each batch uses one read-only IMAP connection and reads one message at a time. Try batches of 32 for a larger mailbox to reduce logins. Use smaller batches if the worker times out before it saves progress. The file size limit still applies even when the message count fits. Only one background worker can read bodies. One request at a time can search the saved index. Other requests can use live search.

## Search and check coverage

Run `mail_search` with a text query and the configured account and mailbox. A fresh installation serves the live response and starts a read-only backfill. Each completed batch saves its progress. A later eligible search can resume after a timeout or restart. A count-only call can use a ready index and never starts a backfill. The worker saves batches in a separate pending file. It publishes the new index only after a second complete UID listing matches the first listing and the mailbox generation. A failed fetch leaves the last published index intact. Allow disk space for the published, pending and temporary files, up to 32 MiB each. If it is missing or fails the checksum on restart, the next eligible search starts rebuilding.

Check `freshness.source` in the response. A value of `keyword_index` means the service ranked matches from the persisted index and fetched current metadata from IMAP. It verifies the complete UID inventory and mailbox generation before returning the results. After a delivery, expunge or generation change, live search covers the gap while the index catches up. A mailbox over the configured limit stays on live search. If the ordering or indexed inventory changes while paging, restart the query from the first page.

You can combine up to 512 bytes of search text with sender, recipient, subject, unread, date and attachment filters. For example, use the following arguments to find unread messages from a vendor that mention either invoice or payment terms.

```json
{"account_ids": ["work"], "mailbox": "INBOX", "text": "invoice payment", "from": "vendor.test", "unread": true}
```

IMAP checks addresses, subjects and read flags against the current mailbox. The index checks attachment presence and the exact time window, including the start and excluding the end. Choose either `on` with a time zone or a range with `since` and/or `before`. Use `time_basis` to choose when the message was received, sent or first seen by the service. A backfill records the first observation if the service has never seen that message. The service applies the candidate limit to the ranked messages that pass every filter. If a change to read flags changes the matches between pages, start again with the first page. An older index rebuilds once to collect the new fields. Searches across accounts and POP3 searches still use live search.

To see why a result matched, include `"excerpt"` in `fields`. The excerpt shows up to 160 characters around a matching keyword in the subject, an address or an attachment name. If those fields have no match, the service reads the indexed portion of the body again without marking the message as read. If it cannot verify a match before the search deadline, you still get the hit. Treat excerpts marked `excerpt_untrusted` as mail content.

In an Erlang shell, `mailio_mcp_shadow:status()` shows completion, failure and timeout counts. The most recent completed backfill reports how many messages it indexed and how many it fetched that time. A body that cannot be read can prevent full coverage.

## Keep the index current

When you call `mail_changes`, a baseline, a reported change or a mailbox generation reset schedules a background check for the configured mailbox. The check compares a complete UID listing with saved progress. It reads bodies only for missing UIDs, drops expunged entries and starts over if UIDVALIDITY changed. Flag filters use live IMAP flags. Several notifications during one check request a single follow-up. If a check fails, the next eligible search or change notification can retry it.

For unattended retries, add both settings below to the search map and restart. Choose a principal with read access to the configured account.

```erlang
principal => <<"reader">>,
reconcile_seconds => 300
```

The interval is 1 to 86,400 seconds. The first check starts after that interval and each completed attempt restarts the timer. Remove the interval to stop scheduled checks. Each attempt uses the same worker deadline and mailbox limit as a search-triggered build. Check `mailio_mcp_shadow:status()` for the latest successful worker's indexed, fetched and removed counts.

## Operate the index from an Erlang shell

Run these calls on the MCP node. Replace `<<"reader">>` with a principal that has read access to the configured mailbox account.

| Call | Effect |
|---|---|
| `mailio_mcp_shadow:status().` | Show the worker state, queued work, last successful check and aggregate counts. |
| `mailio_mcp_shadow:pause().` | Stop the active worker, discard queued work and cancel the periodic check. Searches can still use a verified index or live mail. |
| `mailio_mcp_shadow:resume(<<"reader">>).` | Leave the paused state and start a refresh immediately. |
| `mailio_mcp_shadow:refresh(<<"reader">>).` | Check the current inventory and resume any staged work. |
| `mailio_mcp_shadow:rebuild(<<"reader">>).` | Start a fresh staged index and reread every message, including messages already indexed. |

An `ok` reply from resume, refresh or rebuild means the worker started. Check `state` and `last_outcome` for completion. If a worker is busy, wait for it to finish or pause it. Pause lasts until resume or an owner restart. To leave indexing off across restarts, remove the search setting.

If a rebuild fails after staging begins, use refresh to retry from the saved batch. Calling rebuild again starts from the beginning. The previous published index remains available whenever its live inventory check succeeds.

`last_success_at` is the Unix time in seconds of the most recent successful inventory check. `age_seconds` measures time since that success. `lag_seconds` measures time since the first outstanding attempt began, including retries. It returns to zero after a successful check with no queued follow-up. Changes the service has yet to observe can be older. On owner restart these measurements start at `unknown` until the worker has timing data.

## Stop the prototype

Remove the setting and restart to return to live search. To erase the searchable terms, stop the service and remove the `imap-keyword` subdirectory of its data directory and any retained backups. That subdirectory contains the index snapshot and, after an interrupted write, may also contain a temporary snapshot.
