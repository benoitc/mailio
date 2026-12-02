# Submit the Barrel scoped retrieval fix

**Completed on 2026-11-30.** Hex 2.7.0 passes the mailbox-scoped search probe.
The PR task below is archived. [Published results](2026-11-27-vectordb-phase0-spike.md)

## Original task

Prepare and open a pull request in `barrel-db/barrel` for the existing fix
that ranks search results within a metadata filter. Use the existing local
commit. Leave merge and publication to the maintainer.

## Working paths

- Barrel checkout: `/Users/benoitc/Projects/barrel`
- Worktree containing the fix: `/private/tmp/barrel-hex-scoped-retrieval`
- Branch: `fix/vectordb-scoped-retrieval`
- Fix commit: `166ef8c`
- Vector database app inside the worktree: `/private/tmp/barrel-hex-scoped-retrieval/apps/barrel_vectordb`
- Mailio probe: `/Users/benoitc/Projects/mailio/docs/review/phase0-hex/probe.escript`
- Probe configuration and Hex lockfile: `/Users/benoitc/Projects/mailio/docs/review/phase0-hex/`
- Spike and prior results: `/Users/benoitc/Projects/mailio/docs/review/2026-11-27-vectordb-phase0-spike.md`

## Execute

1. Inspect the fix worktree, fetch upstream main, and check whether the
   change is already present or an equivalent PR is open. If the temporary
   worktree is gone, locate the branch with `git worktree list` in the Barrel
   checkout and recreate a worktree from it if necessary. Preserve other
   local changes. Use the active Barrel repository for this work.
2. Check the latest stable **barrel_vectordb** release on Hex. Barrel itself
   has a separate version number. At the last check the vector package was
   2.6.0. Run the mailio probe against the exact published package first.
   Build and run it from an isolated copy of the probe directory with
   `rebar3 compile` followed by `escript probe.escript`. Keep the package
   version, OTP version, output and exit status. If a newer release already
   passes, check its source and report whether it supersedes this PR.
3. Review the diff against current upstream main. Verify that vector and
   BM25 search apply the metadata predicate before the result limit and that
   both hybrid branches use it before fusion. Check scoped queries with
   memory and disk BM25, disk compaction, read-only reopen, and both fusion
   modes. The scoped vector path scans the stored vectors and retains up to
   `k` winners; disclose that latency tradeoff in the PR.
4. Run `rebar3 eunit` in the vector database app on OTP 28 and 29. Run the
   same probe against the patched build. The probe loads libraries relative
   to its working directory, so confirm that `code:which(barrel_vectordb_server)`
   resolves to the intended build for each run. With 40 eligible documents,
   each search mode must return five distinct eligible IDs on each BM25
   backend. All five hybrid hits must include text and metadata. All 50
   documents must remain searchable after a clean reopen.
5. Push the verified branch and open or update one PR against
   `barrel-db/barrel:main`. Describe the wrong results, the fix, and the
   cost of scoped vector search. Report the PR URL, head SHA, probe results
   for the release and patch, and CI status on that SHA. Keep mailio's
   production dependency and package publication for separate work.
