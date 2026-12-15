%%% Copyright (c) 2026 Benoit Chesneau
%%% Apache License 2.0
%%%
%%% Search regressions against mailio_fake_imap: a refused metadata FETCH is
%%% an error and not an empty mailbox, the cache key isolates queries, a
%%% count_only search does no fingerprint work, and one deadline covers every
%%% account of a request. The POP3 index scan is tested against the store.
-module(mailio_mcp_search_tests).
-include_lib("eunit/include/eunit.hrl").
-include_lib("kernel/include/file.hrl").

imap_account(Id, Port) ->
    #{
        id => Id,
        incoming => #{protocol => imap, host => "127.0.0.1", port => Port, tls => none},
        auth => #{user => <<"u">>, secret => {value, <<"p">>}, mechanism => login}
    }.

with(Fun) ->
    ok = mailio_mcp_stats:init(),
    application:set_env(
        mailio_mcp,
        data_dir,
        "/tmp/mcp_search_" ++ integer_to_list(erlang:unique_integer([positive]))
    ),
    {ok, Store} = mailio_mcp_store:start_link(),
    {ok, Cache} = mailio_mcp_cache:start_link(),
    Srv = mailio_fake_imap:start(),
    Acc = imap_account(<<"fake">>, mailio_fake_imap:port(Srv)),
    ok = application:set_env(mailio_mcp, accounts, [Acc]),
    ok = application:set_env(mailio_mcp, principals, [
        #{id => <<"p1">>, grants => #{<<"fake">> => #{role => read, identities => []}}}
    ]),
    try
        Fun(Srv, Acc)
    after
        mailio_fake_imap:stop(Srv),
        unlink(Cache),
        exit(Cache, shutdown),
        unlink(Store),
        exit(Store, shutdown),
        timer:sleep(50),
        ok = application:unset_env(mailio_mcp, accounts),
        ok = application:unset_env(mailio_mcp, principals),
        ok = application:unset_env(mailio_mcp, limits),
        ok = application:unset_env(mailio_mcp, data_dir)
    end.

run(Args) -> mailio_mcp_search:run(<<"p1">>, Args#{<<"account_ids">> => [<<"fake">>]}).

has_text_fetch(Cmds) ->
    lists:any(fun(C) -> re:run(C, <<"BODY.PEEK\\[TEXT\\]">>) =/= nomatch end, Cmds).

conflicting_date_filters_are_rejected_before_search_test() ->
    with(fun(Srv, _Acc) ->
        Day = #{<<"on">> => <<"2026-03-10">>, <<"time_zone">> => <<"UTC">>},
        Before = mailio_fake_imap:commands(Srv),
        lists:foreach(
            fun(Key) ->
                ?assertMatch({error, {bad_argument, _}}, run(Day#{Key => <<"2026-03-10">>}))
            end,
            [<<"since">>, <<"before">>]
        ),
        ?assertEqual(Before, mailio_fake_imap:commands(Srv)),
        ?assertMatch({ok, _}, run(Day)),
        ?assertMatch({ok, _}, run(#{<<"since">> => <<"2026-03-10T00:00:00Z">>}))
    end).

%% A fixed digest detects dependence on VM atom load order. Also exercise a
%% cursor signed with the pre-upgrade hash and the live sort key.
previous_live_cursor_still_pages_test() ->
    with(fun(_Srv, _Acc) ->
        Args = #{<<"text">> => <<"invoice">>, <<"limit">> => 1},
        {ok, #{<<"next_cursor">> := Token, <<"hits">> := [First]}} = run(Args),
        {ok, #{
            <<"q">> := <<"8406250bb0eb4b628a6aa436c7229c718f8c721f29887a7cb05f3e5d0d04fe06">>,
            <<"k">> := Key = [_, <<"fake">>, <<"INBOX">>, _]
        }} =
            mailio_mcp_handle:decode(cursor, <<"p1">>, Token),
        OldFilters = #{
            mailboxes => [<<"INBOX">>],
            from => undefined,
            to => undefined,
            subject => undefined,
            text => <<"invoice">>,
            unread => undefined,
            has_attachment => undefined,
            basis => received_at,
            since => undefined,
            before => undefined,
            group_copies => true,
            max_candidates => 200
        },
        OldHash = binary:encode_hex(
            crypto:hash(sha256, term_to_binary({[<<"fake">>], OldFilters})), lowercase
        ),
        OldToken = mailio_mcp_handle:encode(cursor, <<"p1">>, #{<<"q">> => OldHash, <<"k">> => Key}),
        Page = Args#{<<"limit">> => 2, <<"fields">> => [<<"subject">>]},
        {ok, #{<<"hits">> := [Second]}} = run(Page#{<<"cursor">> => OldToken}),
        {ok, #{<<"hits">> := [Second]}} = run(Page#{<<"cursor">> => Token}),
        ?assertNotEqual(maps:get(<<"handle">>, First), maps:get(<<"handle">>, Second)),
        ?assertEqual(
            {error, cursor_query_mismatch},
            run(Args#{<<"cursor">> => OldToken, <<"unread">> => true})
        )
    end).

expired_backend_request_does_no_work_test() ->
    with(fun(Srv, _Acc) ->
        {ok, Account} = mailio_mcp_config:account(<<"fake">>),
        {ok, Plan} = mailio_mcp_search_query:parse(#{}),
        Filters = mailio_mcp_search_query:for_account(Plan, Account),
        Opts = #{
            principal => <<"p1">>,
            deadline => erlang:monotonic_time(millisecond) - 1,
            count_only => false,
            refresh => true
        },
        Before = mailio_fake_imap:commands(Srv),
        lists:foreach(
            fun(Single) ->
                ?assertEqual(
                    {error, {unavailable, <<"timeout">>}},
                    mailio_mcp_search_backend:run(Account, Filters, Opts, Single)
                )
            end,
            [true, false]
        ),
        ?assertEqual(Before, mailio_fake_imap:commands(Srv))
    end).

%% A refused metadata FETCH is an error for the account, not a complete,
%% empty result.
meta_fetch_refusal_is_an_error_test() ->
    with(fun(Srv, Acc) ->
        ok = mailio_fake_imap:set_failure(Srv, meta, true),
        ?assertMatch(
            {error, {server_no, _}}, mailio_mcp_imap:search(Acc, #{mailboxes => [<<"INBOX">>]})
        )
    end).

%% Two different queries whose phash2 bucket collided under the old cache
%% key: the second query must reach the server again instead of being served
%% the first query's cached result. The texts below are a verified collision
%% pair for the per-account query map this suite builds.
cache_key_isolates_queries_test() ->
    with(fun(Srv, _Acc) ->
        {ok, _} = run(#{<<"text">> => <<"gb84940c4u">>}),
        N1 = length(mailio_fake_imap:commands(Srv)),
        {ok, _} = run(#{<<"text">> => <<"1qjz4qd03w">>}),
        N2 = length(mailio_fake_imap:commands(Srv)),
        ?assert(N2 > N1)
    end).

%% count_only does no fingerprint work: no body fetch, and the occurrence
%% count is reported as approximate because copies may have to be merged.
count_only_skips_fingerprints_test() ->
    with(fun(Srv, _Acc) ->
        ok = mailio_fake_imap:set_option(Srv, meta_headers, true),
        ok = mailio_fake_imap:deliver(Srv, <<"Dup one">>),
        ok = mailio_fake_imap:deliver(Srv, <<"Dup two">>),
        {ok, Env} = run(#{<<"count_only">> => true}),
        ?assertEqual(4, maps:get(<<"count">>, Env)),
        ?assert(maps:get(<<"count_approximate">>, Env)),
        ?assertNot(has_text_fetch(mailio_fake_imap:commands(Srv)))
    end).

%% Without count_only the copy grouping still runs: the two delivered
%% messages share a Message-ID, so the provider is asked for fingerprints.
grouping_still_runs_without_count_only_test() ->
    with(fun(Srv, _Acc) ->
        ok = mailio_fake_imap:set_option(Srv, meta_headers, true),
        ok = mailio_fake_imap:deliver(Srv, <<"Dup one">>),
        ok = mailio_fake_imap:deliver(Srv, <<"Dup two">>),
        {ok, _} = run(#{<<"fields">> => [<<"subject">>, <<"copies">>]}),
        ?assert(has_text_fetch(mailio_fake_imap:commands(Srv)))
    end).

%% The deadline created once in run/2 covers every stage: account workers,
%% fingerprint workers and excerpt fetching. One account never answers, so
%% the account stage consumes the whole budget; the other account returns
%% two hits sharing a Message-ID, whose fingerprint fetches would then hang
%% on a server that never answers a body-section fetch. A deadline that
%% restarts for the fingerprint stage would let them wait the full budget
%% again, and even with the total wait bounded, workers spawned after the
%% budget is gone are only spawned to be killed. So the test runs the
%% search in a caller with call tracing on one_fingerprint/1 and asserts
%% that no fingerprint worker started.
deadline_covers_stalled_stages_test_() ->
    {timeout, 30, fun deadline_covers_stalled_stages/0}.

deadline_covers_stalled_stages() ->
    {ok, L} = gen_tcp:listen(0, [binary, {active, false}, {reuseaddr, true}]),
    {ok, Port} = inet:port(L),
    Stall = spawn(fun() -> stall(L) end),
    ok = mailio_mcp_stats:init(),
    application:set_env(
        mailio_mcp,
        data_dir,
        "/tmp/mcp_search_" ++ integer_to_list(erlang:unique_integer([positive]))
    ),
    {ok, Store} = mailio_mcp_store:start_link(),
    {ok, Cache} = mailio_mcp_cache:start_link(),
    Srv = mailio_fake_imap:start(),
    Accs = [
        imap_account(<<"silent">>, Port),
        imap_account(<<"dup">>, mailio_fake_imap:port(Srv))
    ],
    ok = application:set_env(mailio_mcp, accounts, Accs),
    ok = application:set_env(mailio_mcp, principals, [
        #{
            id => <<"p4">>,
            grants => #{
                <<"silent">> => #{role => read, identities => []},
                <<"dup">> => #{role => read, identities => []}
            }
        }
    ]),
    ok = application:set_env(mailio_mcp, limits, #{search_deadline_ms => 3000}),
    ok = mailio_fake_imap:set_option(Srv, meta_headers, true),
    ok = mailio_fake_imap:set_option(Srv, stall_section, true),
    ok = mailio_fake_imap:deliver(Srv, <<"Dup one">>),
    ok = mailio_fake_imap:deliver(Srv, <<"Dup two">>),
    T0 = erlang:monotonic_time(millisecond),
    try
        %% A dedicated caller with call tracing on one_fingerprint/1,
        %% inherited by the processes it spawns, counts exactly the
        %% fingerprint workers of this request. Tracing is switched off
        %% before the result is reported, so a failure later in the test
        %% cannot leave the trace pattern behind.
        Parent = self(),
        spawn_link(fun() ->
            MFA = {mailio_mcp_search, one_fingerprint, 1},
            erlang:trace_pattern(MFA, true, [local]),
            erlang:trace(self(), true, [call, set_on_spawn]),
            {ok, Env} =
                try
                    mailio_mcp_search:run(<<"p4">>, #{
                        <<"account_ids">> => [<<"silent">>, <<"dup">>], <<"excerpt">> => true
                    })
                after
                    erlang:trace(self(), false, [call, set_on_spawn]),
                    erlang:trace_pattern(MFA, false, [local])
                end,
            %% run/2 returned, so every worker it spawned was collected;
            %% give a last trace event a moment, then report
            Spawns = drain_fingerprint_calls(500),
            Parent ! {done, Env, Spawns}
        end),
        {Env, Spawns} =
            receive
                {done, E, S} -> {E, S}
            after 25000 ->
                exit(trace_caller_timeout)
            end,
        Elapsed = erlang:monotonic_time(millisecond) - T0,
        %% the account stage used the whole budget on the silent account
        ?assert(Elapsed > 2500),
        %% a deadline that restarts for the fingerprint stage would double
        %% the total wait
        ?assert(Elapsed < 5000),
        %% decisive: no fingerprint worker may start once the budget is
        %% gone. A spawned worker would only be killed again, and an empty
        %% server command log would not catch one that never sent a command.
        ?assertEqual(0, Spawns),
        #{<<"coverage">> := [Cov]} = Env,
        ?assertEqual(<<"offline">>, maps:get(<<"status">>, Cov)),
        ?assertEqual(<<"silent">>, maps:get(<<"account">>, Cov)),
        %% the fast account's duplicate candidates stay separate hits: the
        %% search still returns what it found, merging needs a fingerprint.
        %% The candidates are the two delivered messages, UIDs 102 and 103
        %% in the fixture; the fake server answers UID SEARCH with every
        %% message, so identify them from their handles.
        #{<<"hits">> := Hits} = Env,
        Uids = [
            begin
                {ok, #{<<"u">> := U}} = mailio_mcp_handle:decode(
                    msg, <<"p4">>, maps:get(<<"handle">>, H)
                ),
                U
            end
         || H <- Hits, maps:get(<<"account">>, H) =:= <<"dup">>
        ],
        ?assertEqual([102, 103], lists:sort(Uids -- [100, 101])),
        ?assertEqual(4, length(Uids)),
        ?assertNot(lists:any(fun(H) -> maps:is_key(<<"copies">>, H) end, Hits))
    after
        exit(Stall, kill),
        mailio_fake_imap:stop(Srv),
        unlink(Cache),
        exit(Cache, shutdown),
        unlink(Store),
        exit(Store, shutdown),
        timer:sleep(50),
        ok = application:unset_env(mailio_mcp, accounts),
        ok = application:unset_env(mailio_mcp, principals),
        ok = application:unset_env(mailio_mcp, limits),
        ok = application:unset_env(mailio_mcp, data_dir)
    end.

%% Collect {trace, _, call, one_fingerprint} events for a bounded time.
%% The event carries the call arguments as the third element, so match on
%% the module and function only.
drain_fingerprint_calls(Ms) -> drain_fingerprint_calls(Ms, 0).

drain_fingerprint_calls(Ms, N) ->
    receive
        {trace, _, call, {mailio_mcp_search, one_fingerprint, _}} ->
            drain_fingerprint_calls(Ms, N + 1);
        _ ->
            drain_fingerprint_calls(Ms, N)
    after Ms ->
        N
    end.

%% The deadline bounds an excerpt fetch that already started: a fast
%% account returns a hit, the server answers search and metadata but never
%% a body-section fetch, and the two baseline messages have distinct
%% Message-IDs, so fingerprinting has nothing to do and cannot consume the
%% budget first. Without the bound the excerpt call would wait for the
%% adapter's own 30 s command timeout.
deadline_bounds_excerpt_fetch_test_() ->
    {timeout, 20, fun deadline_bounds_excerpt_fetch/0}.

deadline_bounds_excerpt_fetch() ->
    with(fun(Srv, _Acc) ->
        ok = mailio_fake_imap:set_option(Srv, meta_headers, true),
        ok = mailio_fake_imap:set_option(Srv, stall_section, true),
        ok = application:set_env(mailio_mcp, limits, #{search_deadline_ms => 1000}),
        T0 = erlang:monotonic_time(millisecond),
        {ok, Env} = run(#{<<"subject">> => <<"Second">>, <<"excerpt">> => true}),
        Elapsed = erlang:monotonic_time(millisecond) - T0,
        ok = application:unset_env(mailio_mcp, limits),
        %% the excerpt request actually reached the server before it was cut
        ?assert(
            lists:any(
                fun(C) -> re:run(C, <<"BODY.PEEK\\[1\\]">>) =/= nomatch end,
                mailio_fake_imap:commands(Srv)
            )
        ),
        %% the search itself returned the hits; only the enrichment was cut
        ?assertEqual(2, maps:get(<<"count">>, Env)),
        ?assertEqual(2, length(maps:get(<<"hits">>, Env))),
        %% well below the adapter's 30 s command timeout: the search
        %% deadline cut the excerpt worker off
        ?assert(Elapsed < 5000)
    end).

%% A caller that stays alive after the deadline keeps its mailbox clean: no
%% reply, monitor message or other message of the request remains, and an
%% unrelated message sent before the request is preserved.
worker_cleanup_keeps_caller_mailbox_clean_test_() ->
    {timeout, 20, fun worker_cleanup_keeps_caller_mailbox_clean/0}.

worker_cleanup_keeps_caller_mailbox_clean() ->
    Parent = self(),
    %% One silent account per stage: the account search is cut first, so
    %% the fingerprints and excerpts of this request never start.
    {ok, L} = gen_tcp:listen(0, [binary, {active, false}, {reuseaddr, true}]),
    {ok, Port} = inet:port(L),
    Stall = spawn(fun() -> stall(L) end),
    ok = mailio_mcp_stats:init(),
    application:set_env(
        mailio_mcp,
        data_dir,
        "/tmp/mcp_search_" ++ integer_to_list(erlang:unique_integer([positive]))
    ),
    {ok, Store} = mailio_mcp_store:start_link(),
    {ok, Cache} = mailio_mcp_cache:start_link(),
    Acc = imap_account(<<"slowx">>, Port),
    ok = application:set_env(mailio_mcp, accounts, [Acc]),
    ok = application:set_env(mailio_mcp, principals, [
        #{id => <<"p5">>, grants => #{<<"slowx">> => #{role => read, identities => []}}}
    ]),
    ok = application:set_env(mailio_mcp, limits, #{search_deadline_ms => 300}),
    spawn_link(fun() ->
        %% an unrelated message that must survive the request
        self() ! unrelated,
        {ok, _} = mailio_mcp_search:run(<<"p5">>, #{
            <<"account_ids">> => [<<"slowx">>], <<"excerpt">> => true
        }),
        %% The request's workers are dead and collected when run/2
        %% returns, so nothing of this request can arrive afterwards.
        Leftovers = drain_all(),
        Parent ! {leftovers, Leftovers}
    end),
    Leftovers =
        receive
            {leftovers, Ls} -> Ls
        after 15000 -> exit(cleanup_caller_timeout)
        end,
    exit(Stall, kill),
    unlink(Cache),
    exit(Cache, shutdown),
    unlink(Store),
    exit(Store, shutdown),
    timer:sleep(50),
    ok = application:unset_env(mailio_mcp, accounts),
    ok = application:unset_env(mailio_mcp, principals),
    ok = application:unset_env(mailio_mcp, limits),
    ok = application:unset_env(mailio_mcp, data_dir),
    ?assertEqual([unrelated], Leftovers).

drain_all() -> drain_all([]).
drain_all(Acc) ->
    receive
        M -> drain_all([M | Acc])
    after 0 -> lists:reverse(Acc)
    end.

%% Accounts whose servers never answer are all cut off by one shared
%% deadline: the total wait stays at the deadline no matter how many accounts
%% are searched. A deadline that restarts per account (or per stage) would
%% take four times as long here.
shared_deadline_test() ->
    {ok, L} = gen_tcp:listen(0, [binary, {active, false}, {reuseaddr, true}]),
    {ok, Port} = inet:port(L),
    Stall = spawn(fun() -> stall(L) end),
    ok = mailio_mcp_stats:init(),
    application:set_env(
        mailio_mcp,
        data_dir,
        "/tmp/mcp_search_" ++ integer_to_list(erlang:unique_integer([positive]))
    ),
    {ok, Store} = mailio_mcp_store:start_link(),
    {ok, Cache} = mailio_mcp_cache:start_link(),
    Accs = [
        imap_account(<<"slow1">>, Port),
        imap_account(<<"slow2">>, Port),
        imap_account(<<"slow3">>, Port),
        imap_account(<<"slow4">>, Port)
    ],
    ok = application:set_env(mailio_mcp, accounts, Accs),
    ok = application:set_env(mailio_mcp, principals, [
        #{
            id => <<"p2">>,
            grants => #{
                <<"slow1">> => #{role => read, identities => []},
                <<"slow2">> => #{role => read, identities => []},
                <<"slow3">> => #{role => read, identities => []},
                <<"slow4">> => #{role => read, identities => []}
            }
        }
    ]),
    ok = application:set_env(mailio_mcp, limits, #{search_deadline_ms => 500}),
    T0 = erlang:monotonic_time(millisecond),
    try
        {ok, Env} = mailio_mcp_search:run(<<"p2">>, #{
            <<"account_ids">> => [<<"slow1">>, <<"slow2">>, <<"slow3">>, <<"slow4">>]
        }),
        Elapsed = erlang:monotonic_time(millisecond) - T0,
        %% one deadline, not one per account: four waits of 500 ms would
        %% take 2000 ms
        ?assert(Elapsed < 1500),
        #{<<"coverage">> := Cov} = Env,
        ?assertEqual(4, length(Cov)),
        ?assert(lists:all(fun(C) -> maps:get(<<"status">>, C) =:= <<"offline">> end, Cov))
    after
        exit(Stall, kill),
        unlink(Cache),
        exit(Cache, shutdown),
        unlink(Store),
        exit(Store, shutdown),
        timer:sleep(50),
        ok = application:unset_env(mailio_mcp, accounts),
        ok = application:unset_env(mailio_mcp, principals),
        ok = application:unset_env(mailio_mcp, limits),
        ok = application:unset_env(mailio_mcp, data_dir)
    end.

%% Accept connections and never answer, so the client waits for a greeting.
%% The processes are linked, so killing the first one closes every socket.
stall(L) ->
    {ok, S} = gen_tcp:accept(L),
    _ = S,
    spawn_link(fun() -> stall(L) end),
    receive
        never -> ok
    end.

%% On the no-UIDL fallback the header-hash identity can only resolve the
%% newest batch. A mailbox bigger than the batch must report the unresolved
%% messages and partial coverage, not a complete result over a fraction of
%% the mailbox.
pop3_short_batch_is_partial_test() ->
    ok = mailio_mcp_stats:init(),
    application:set_env(
        mailio_mcp,
        data_dir,
        "/tmp/mcp_search_" ++ integer_to_list(erlang:unique_integer([positive]))
    ),
    {ok, Store} = mailio_mcp_store:start_link(),
    {ok, Cache} = mailio_mcp_cache:start_link(),
    Msg =
        <<
            "From: a@x.test\r\nTo: me@x.test\r\nSubject: Batch\r\n"
            "Date: Mon, 2 Jun 2025 09:00:00 +0000\r\nMessage-ID: <b@x>\r\n\r\nBody.\r\n"
        >>,
    Srv = mailio_fake_pop3:start(#{
        messages => [{<<"m1">>, Msg}, {<<"m2">>, Msg}], uidl => false, caps => [<<"TOP">>]
    }),
    Acc = #{
        id => <<"p3acc">>,
        incoming => #{
            protocol => pop3, host => "127.0.0.1", port => mailio_fake_pop3:port(Srv), tls => none
        },
        auth => #{user => <<"u">>, secret => {value, <<"p">>}, mechanism => plain}
    },
    ok = application:set_env(mailio_mcp, accounts, [Acc]),
    ok = application:set_env(mailio_mcp, principals, [
        #{id => <<"p3">>, grants => #{<<"p3acc">> => #{role => read, identities => []}}}
    ]),
    ok = application:set_env(mailio_mcp, limits, #{pop3_index_batch => 1}),
    try
        {ok, Env} = mailio_mcp_search:run(<<"p3">>, #{
            <<"account_ids">> => [<<"p3acc">>],
            <<"subject">> => <<"Batch">>,
            <<"time_basis">> => <<"sent_at">>
        }),
        ?assertEqual(1, maps:get(<<"count">>, Env)),
        ?assert(maps:get(<<"count_approximate">>, Env)),
        #{<<"coverage">> := [Cov]} = Env,
        ?assertEqual(<<"partial">>, maps:get(<<"status">>, Cov))
    after
        mailio_fake_pop3:stop(Srv),
        unlink(Cache),
        exit(Cache, shutdown),
        unlink(Store),
        exit(Store, shutdown),
        timer:sleep(50),
        ok = application:unset_env(mailio_mcp, accounts),
        ok = application:unset_env(mailio_mcp, principals),
        ok = application:unset_env(mailio_mcp, limits),
        ok = application:unset_env(mailio_mcp, data_dir)
    end.

%%--------------------------------------------------------------------
%% POP3 index scan

pop3_index_scan_test_() ->
    {setup,
        fun() ->
            application:set_env(
                mailio_mcp,
                data_dir,
                "/tmp/mcp_search_" ++ integer_to_list(erlang:unique_integer([positive]))
            ),
            {ok, P} = mailio_mcp_store:start_link(),
            P
        end,
        fun(P) ->
            unlink(P),
            exit(P, shutdown),
            timer:sleep(50),
            ok = application:unset_env(mailio_mcp, data_dir)
        end,
        fun(_) ->
            [
                fun() ->
                    Acc = #{id => <<"accp">>},
                    Q = #{mailboxes => [<<"INBOX">>]},
                    Meta = #{
                        from => [],
                        to => [],
                        cc => [],
                        subject => <<"Hello">>,
                        sent_at => undefined,
                        content_type => <<"text/plain">>,
                        size => 10
                    },
                    ok = mailio_mcp_store:put(pop3idx, {<<"accp">>, <<"id1">>}, Meta),
                    {ok, [H], Info} = mailio_mcp_pop3:index_hits(
                        Acc, Q, [{1, <<"id1">>, 10}], #{1 => <<"id1">>}, <<"accp">>, false, 0
                    ),
                    ?assertEqual(<<"Hello">>, maps:get(subject, H)),
                    ?assertNot(maps:get(index_incomplete, Info)),
                    %% an entry whose metadata cannot be read is not a
                    %% non-match: the scan reports an incomplete index
                    {ok, [], Info2} = mailio_mcp_pop3:index_hits(
                        Acc, Q, [{2, <<"id2">>, 10}], #{2 => <<"id2">>}, <<"accp">>, false, 0
                    ),
                    ?assert(maps:get(index_incomplete, Info2))
                end
            ]
        end}.

%% The unresolved-entry accounting must stay linear in the size of the
%% listing. The old implementation scanned a list per entry, which is
%% quadratic when many messages share the listing and the batch is small.
%% The check runs the pure accounting alone, in an isolated process, and
%% compares Erlang reductions, which do not depend on machine speed.
unresolved_count_is_linear_test_() ->
    {timeout, 20, fun unresolved_count_is_linear/0}.

unresolved_count_is_linear() ->
    %% The worst case from the review: many unseen entries that carry a
    %% UIDL, with a small index batch. Every entry outside the already
    %% indexed first half (and outside the tiny resolved batch) is
    %% unresolved, so the old per-entry list scan over the unseen set was
    %% quadratic here; the map accounting stays linear.
    {R1, C1} = measure_reductions(fun() -> count_unresolved(4000) end),
    {R2, C2} = measure_reductions(fun() -> count_unresolved(8000) end),
    ?assertEqual(1999, C1),
    ?assertEqual(3999, C2),
    %% linear growth roughly doubles the reductions; the old per-entry
    %% scan roughly quadruples them
    Ratio = R2 / max(1, R1),
    ?assert(Ratio < 2.6),
    ?assert(Ratio > 1.2).

count_unresolved(N) ->
    Entries = [{M, <<"u", (integer_to_binary(M))/binary>>, 10} || M <- lists:seq(1, N)],
    NewNs = maps:from_list([{M, true} || M <- lists:seq(1, N div 2)]),
    ResolvedNs = maps:from_list([{1, true}]),
    mailio_mcp_pop3:unresolved_count(Entries, NewNs, ResolvedNs).

%% Run Fun in a fresh process and report its reduction cost for the call.
measure_reductions(Fun) ->
    Parent = self(),
    P = spawn_link(fun() ->
        {_, Reds0} = erlang:process_info(self(), reductions),
        Count = Fun(),
        {_, Reds1} = erlang:process_info(self(), reductions),
        Parent ! {measured, Reds1 - Reds0, Count}
    end),
    receive
        {measured, Reds, Count} -> {Reds, Count}
    after 15000 ->
        exit(P, kill),
        exit(measure_timeout)
    end.

shadow_only_samples_authorized_fresh_text_searches_test() ->
    with(fun(Srv, _) ->
        Args = #{<<"text">> => <<"invoice">>, <<"group_copies">> => false},
        {ok, Expected} = run(Args),
        ?assertEqual(disabled, mailio_mcp_shadow:status()),
        with_shadow([<<"other">>], 2000, fun() ->
            {ok, Expected} = run(Args#{<<"refresh">> => true})
        end),
        with_shadow([<<"fake">>], 5000, fun() ->
            {ok, _} = run(Args),
            {ok, _} = run(Args#{<<"count_only">> => true, <<"refresh">> => true}),
            {ok, _} = run(Args#{<<"subject">> => <<"bill">>, <<"refresh">> => true}),
            ?assertEqual([], all_searches(Srv)),
            {ok, Expected} = run(Args#{<<"refresh">> => true}),
            #{last := #{sampled := 1, sample_capped := true, live_top := 2, live_in_sample := 1}} =
                await_shadow(completed, 100),
            ?assertEqual(1, length(all_searches(Srv)))
        end)
    end).

shadow_deadline_releases_the_single_slot_test() ->
    with(fun(Srv, _) ->
        ok = mailio_fake_imap:set_option(Srv, meta_headers, true),
        ok = mailio_fake_imap:set_option(Srv, stall_section, true),
        Args = #{<<"text">> => <<"body">>, <<"group_copies">> => false, <<"refresh">> => true},
        with_shadow([<<"fake">>], 800, fun() ->
            {ok, #{<<"count">> := 2}} = run(Args),
            await_section(Srv, 50),
            ?assertMatch(#{state := running}, mailio_mcp_shadow:status()),
            ?assertEqual([], ets:lookup(mailio_mcp_shadow, slot)),
            #{state := idle, completed := 0} = await_shadow(timed_out, 100),
            ok = mailio_fake_imap:set_option(Srv, stall_section, false),
            {ok, _} = run(Args),
            #{timed_out := 1} = await_shadow(completed, 100)
        end)
    end).

shadow_drops_busy_offers_and_rechecks_access_test() ->
    with(fun(Srv, _) ->
        with_shadow([<<"fake">>], 2000, fun() ->
            Pid = whereis(mailio_mcp_shadow),
            ok = sys:suspend(Pid),
            try
                [
                    begin
                        {ok, _} = run(#{<<"text">> => <<"keyword">>, <<"refresh">> => true})
                    end
                 || _ <- lists:seq(1, 5)
                ],
                {message_queue_len, 1} = process_info(Pid, message_queue_len),
                ok = application:set_env(mailio_mcp, principals, [])
            after
                ok = sys:resume(Pid)
            end,
            ?assertMatch(#{completed := 0}, await_shadow(failed, 100)),
            ?assertEqual([], all_searches(Srv))
        end)
    end).

with_shadow(Accounts, Ms, Fun) ->
    ok = application:set_env(
        mailio_mcp,
        search,
        #{mode => shadow, accounts => Accounts, sample_size => 1, deadline_ms => Ms}
    ),
    try
        {ok, Pid} = mailio_mcp_shadow:start_link(),
        try
            Fun()
        after
            gen_server:stop(Pid)
        end
    after
        ok = application:unset_env(mailio_mcp, search)
    end.

all_searches(Srv) ->
    [C || C <- mailio_fake_imap:commands(Srv), binary:match(C, <<"UID SEARCH ALL">>) =/= nomatch].

await_section(_, 0) ->
    error(shadow_body_fetch_missing);
await_section(Srv, N) ->
    case
        lists:any(
            fun(C) -> binary:match(C, <<"BODY.PEEK[1]">>) =/= nomatch end,
            mailio_fake_imap:commands(Srv)
        )
    of
        true ->
            ok;
        false ->
            timer:sleep(10),
            await_section(Srv, N - 1)
    end.

await_shadow(_, 0) ->
    error({shadow_did_not_finish, mailio_mcp_shadow:status()});
await_shadow(Key, N) ->
    case mailio_mcp_shadow:status() of
        #{Key := 1} = Status ->
            Status;
        _ ->
            timer:sleep(20),
            await_shadow(Key, N - 1)
    end.

a_read_rejects_metadata_for_another_uid_test() ->
    with(fun(Srv, Acc) ->
        Box = <<"INBOX">>,
        %% The requested UID is absent. Only an unsolicited FETCH is returned.
        {ok, [#{uv := UV} | _], _} = mailio_mcp_imap:search(Acc, #{mailboxes => [Box]}),
        ok = mailio_fake_imap:inject(Srv, [<<"* 1 FETCH (UID 100 FLAGS ())">>]),
        ?assertEqual(
            {error, message_gone},
            mailio_mcp_imap:read_message(
                Acc,
                #{mailbox => Box, uv => UV, uid => 999},
                #{text => false}
            )
        )
    end).

keyword_inventory_requires_complete_current_uids_test() ->
    with(fun(Srv, Acc) ->
        Box = <<"INBOX">>,
        {ok, UV, [100, 101]} = mailio_mcp_imap:keyword_inventory(Acc, Box, 2),
        ?assertMatch({error, _}, mailio_mcp_imap:keyword_inventory(Acc, Box, 1)),
        %% The fake answers numbered section requests with metadata from the same
        %% UID. A checkpoint must not treat that answer as an empty body.
        ok = mailio_fake_imap:set_option(Srv, meta_headers, true),
        ?assertMatch(
            {error, incomplete_section},
            mailio_mcp_imap:read_message(
                Acc,
                #{mailbox => Box, uv => UV, uid => 100},
                #{strict_index => true}
            )
        ),
        ok = mailio_fake_imap:set_option(Srv, omit_internaldate, true),
        ?assertEqual(
            {error, incomplete_metadata},
            mailio_mcp_imap:read_message(Acc, #{mailbox => Box, uv => UV, uid => 100}, #{
                strict_index => true
            })
        ),
        ?assertMatch({error, _}, mailio_mcp_imap:keyword_hits(Acc, Box, UV + 1, [100, 101], [])),
        lists:foreach(
            fun(Mode) ->
                ok = mailio_fake_imap:set_search(Srv, Mode),
                ?assertEqual(
                    {error, unavailable_filter},
                    mailio_mcp_imap:keyword_hits(
                        Acc, Box, UV, [100, 101], [100], #{subject => <<"first">>}, 1
                    )
                )
            end,
            [none, junk, outside]
        ),
        lists:foreach(
            fun(Mode) ->
                ok = mailio_fake_imap:set_search(Srv, Mode),
                ?assertMatch({error, _}, mailio_mcp_imap:keyword_inventory(Acc, Box, 2))
            end,
            [none, empty, junk, outside]
        )
    end).

partial_keyword_backfill_resumes_and_reused_uids_get_new_terms_test() ->
    with(fun(Srv, _) ->
        ok = mailio_fake_imap:set_option(Srv, meta_headers, true),
        ok = mailio_fake_imap:set_option(Srv, part_one, true),
        ok = mailio_fake_imap:set_failure(Srv, {body, 101}, true),
        Cfg = #{
            mode => imap_keyword, account => <<"fake">>, mailbox => <<"INBOX">>, batch_size => 1
        },
        ok = application:set_env(mailio_mcp, search, Cfg),
        Q = #{<<"text">> => <<"first">>, <<"group_copies">> => false},
        try
            with_keyword_owner(fun() ->
                {ok, _} = run(Q#{<<"count_only">> => true, <<"has_attachment">> => true}),
                {ok, _} = run(Q#{<<"mailbox">> => <<"Archive">>}),
                #{completed := 0, failed := 0, state := idle} = mailio_mcp_shadow:status(),
                {ok, _} = run(Q),
                #{failed := 1} = await_shadow(failed, 120),
                ?assertEqual(1, body_reads(Srv, 100))
            end),
            ok = mailio_fake_imap:set_failure(Srv, {body, 101}, false),
            with_keyword_owner(fun() ->
                {ok, _} = run(Q),
                #{last := #{fetched := 1, indexed := 2}} = await_shadow(completed, 120),
                ?assertEqual(1, body_reads(Srv, 100)),
                {ok, #{<<"count">> := 1, <<"freshness">> := #{<<"source">> := <<"keyword_index">>}}} = run(
                    Q
                )
            end),
            ok = mailio_fake_imap:new_validity(Srv, [<<"Replacement">>, <<"Different">>]),
            with_keyword_owner(fun() ->
                {ok, #{<<"freshness">> := #{<<"source">> := <<"server">>}}} = run(Q),
                #{last := #{fetched := 2, indexed := 2}} = await_shadow(completed, 120),
                {ok, #{<<"count">> := 0}} = run(Q),
                {ok, #{<<"count">> := 1}} = run(Q#{<<"text">> => <<"replacement">>})
            end),
            File = filename:join([mailio_mcp_config:data_dir(), "imap-keyword", "index.v1"]),
            {ok, #file_info{mode = Mode}} = file:read_file_info(File),
            ?assertEqual(8#600, Mode band 8#777),
            {ok, <<"MKI2", _:32/binary, Bin/binary>>} = file:read_file(File),
            {Scope, UV, Docs, Ix} = binary_to_term(Bin, [safe]),
            %% Reopen a valid checkpoint from the UID-only prototype.
            Old = term_to_binary({Scope, UV, lists:sort(maps:keys(Docs)), Ix}),
            ok = file:write_file(File, [<<"MKI1">>, crypto:hash(sha256, Old), Old]),
            with_keyword_owner(fun() ->
                {ok, #{<<"freshness">> := #{<<"source">> := <<"server">>}}} = run(Q),
                #{last := #{fetched := 2}} = await_shadow(completed, 120)
            end),
            ok = file:write_file(File, <<"damaged checkpoint">>),
            with_keyword_owner(fun() ->
                {ok, #{<<"freshness">> := #{<<"source">> := <<"server">>}}} = run(Q),
                #{last := #{fetched := 2}} = await_shadow(completed, 120),
                {ok, #{<<"count">> := 1}} = run(Q#{<<"text">> => <<"replacement">>})
            end)
        after
            application:unset_env(mailio_mcp, search)
        end
    end).

with_keyword_owner(Fun) ->
    {ok, Owner} = mailio_mcp_shadow:start_link(),
    try
        Fun()
    after
        gen_server:stop(Owner)
    end.

body_reads(Srv, Uid) ->
    Needle = <<"UID FETCH ", (integer_to_binary(Uid))/binary, " (BODY.PEEK[1]">>,
    length([C || C <- mailio_fake_imap:commands(Srv), binary:match(C, Needle) =/= nomatch]).
change_poll_updates_keyword_index_test() ->
    with_index(#{}, fun(Srv) ->
        {ok, #{<<"checkpoint">> := Token}} = mailio_mcp_changes:run(<<"p1">>, #{}),
        #{last := #{indexed := 2}} = await_shadow(completed, 120),
        ok = mailio_fake_imap:deliver(Srv, <<"Urgent">>),
        ok = mailio_fake_imap:expunge(Srv, 100),
        check_index_after_changes(Srv, Token)
    end).

check_index_after_changes(Srv, Token) ->
    {ok, #{<<"unchanged">> := false}} = mailio_mcp_changes:run(<<"p1">>, #{
        <<"checkpoint">> => Token
    }),
    #{last := #{fetched := 1, removed := 1}} = await_runs(2, 120),
    ?assertEqual(1, body_reads(Srv, 101)),
    {ok, #{<<"count">> := 1, <<"freshness">> := #{<<"source">> := <<"keyword_index">>}}} =
        run(#{<<"text">> => <<"urgent">>}),
    ok = mailio_fake_imap:new_validity(Srv, [<<"New generation">>]),
    ?assertEqual(
        {error, checkpoint_expired}, mailio_mcp_changes:run(<<"p1">>, #{<<"checkpoint">> => Token})
    ),
    #{last := #{indexed := 1, fetched := 1}} = await_runs(3, 120),
    {ok, #{<<"count">> := 0}} = run(#{<<"text">> => <<"urgent">>}).

failed_incremental_batch_preserves_published_index_test() ->
    with_index(#{}, fun(Srv) ->
        Q = #{<<"text">> => <<"first">>},
        {ok, _} = run(Q),
        await_shadow(completed, 120),
        File = filename:join([mailio_mcp_config:data_dir(), "imap-keyword", "index.v1"]),
        {ok, Original} = file:read_file(File),
        ok = mailio_fake_imap:deliver(Srv, <<"Third">>),
        ok = mailio_fake_imap:deliver(Srv, <<"Fourth">>),
        ok = mailio_fake_imap:set_failure(Srv, {body, 103}, true),
        {ok, _} = run(Q),
        await_shadow(failed, 120),
        ?assertEqual({ok, Original}, file:read_file(File)),
        ok = mailio_fake_imap:set_failure(Srv, {body, 103}, false),
        {ok, _} = run(Q),
        #{last := #{indexed := 4, fetched := 1}} = await_runs(2, 120),
        ?assertEqual(1, body_reads(Srv, 102))
    end).

periodic_keyword_reconcile_test_() ->
    {timeout, 10, fun() ->
        with_index(#{reconcile_seconds => 1, principal => <<"p1">>}, fun(Srv) ->
            #{last := #{indexed := 2}} = await_runs(1, 150),
            ok = mailio_fake_imap:deliver(Srv, <<"New arrival">>),
            #{last := #{indexed := 3, fetched := 1}} = await_runs(2, 150),
            ?assertEqual(1, body_reads(Srv, 100)),
            ok = application:set_env(mailio_mcp, principals, []),
            Before = mailio_fake_imap:commands(Srv),
            await_shadow(failed, 140),
            ?assertEqual(Before, mailio_fake_imap:commands(Srv))
        end)
    end}.

await_runs(_, 0) ->
    error({expected_completed_build, mailio_mcp_shadow:status()});
await_runs(N, Attempts) ->
    case mailio_mcp_shadow:status() of
        #{completed := N, state := idle} = Status ->
            Status;
        _ ->
            timer:sleep(20),
            await_runs(N, Attempts - 1)
    end.

with_index(Extra, Fun) ->
    with(fun(Srv, _) ->
        ok = mailio_fake_imap:set_option(Srv, meta_headers, true),
        ok = mailio_fake_imap:set_option(Srv, part_one, true),
        Config = #{
            mode => imap_keyword, account => <<"fake">>, mailbox => <<"INBOX">>, batch_size => 1
        },
        ok = application:set_env(mailio_mcp, search, maps:merge(Config, Extra)),
        try
            with_keyword_owner(fun() -> Fun(Srv) end)
        after
            application:unset_env(mailio_mcp, search)
        end
    end).

busy_index_coalesces_change_notifications_test() ->
    with_index(#{deadline_ms => 1200}, fun(Srv) ->
        ok = mailio_fake_imap:set_option(Srv, stall_section, true),
        Notify = fun() -> mailio_mcp_shadow:changed(<<"p1">>, <<"fake">>, <<"INBOX">>) end,
        ok = Notify(),
        await_section(Srv, 50),
        Owner = whereis(mailio_mcp_shadow),
        ok = sys:suspend(Owner),
        try
            lists:foreach(fun(_) -> Notify() end, lists:seq(1, 500)),
            ?assertEqual({message_queue_len, 1}, process_info(Owner, message_queue_len)),
            ok = mailio_fake_imap:set_option(Srv, stall_section, false)
        after
            ok = sys:resume(Owner)
        end,
        #{timed_out := 1, last := #{indexed := 2}, lag_seconds := 0} = await_runs(1, 175)
    end).

keyword_pause_stops_active_and_queued_work_test() ->
    with_index(#{}, fun(Srv) ->
        P = <<"p1">>,
        ok = mailio_fake_imap:set_option(Srv, stall_section, true),
        ok = mailio_mcp_shadow:rebuild(P),
        await_section(Srv, 50),
        ok = mailio_mcp_shadow:changed(P, <<"fake">>, <<"INBOX">>),
        _ = sys:get_state(mailio_mcp_shadow),
        ?assertMatch(#{state := running, queued := true}, mailio_mcp_shadow:status()),
        ?assertEqual({error, busy}, mailio_mcp_shadow:rebuild(P)),
        ok = mailio_mcp_shadow:pause(),
        ok = mailio_mcp_shadow:pause(),
        ?assertMatch(#{state := paused, queued := false}, mailio_mcp_shadow:status()),
        ?assertEqual({error, paused}, mailio_mcp_shadow:rebuild(P)),
        ok = mailio_fake_imap:set_option(Srv, stall_section, false),
        ok = mailio_mcp_shadow:changed(P, <<"fake">>, <<"INBOX">>),
        {ok, #{<<"freshness">> := #{<<"source">> := <<"server">>}}} = run(#{
            <<"text">> => <<"first">>
        }),
        ?assertEqual({error, unknown_account}, mailio_mcp_shadow:resume(<<"denied">>)),
        ?assertMatch(#{state := paused}, mailio_mcp_shadow:status()),
        ok = mailio_mcp_shadow:resume(P),
        #{
            last := #{indexed := 2},
            last_success_at := At,
            age_seconds := Age,
            lag_seconds := 0,
            queued := false
        } = await_runs(1, 150),
        ?assert(is_integer(At) andalso Age >= 0),
        ?assertEqual(2, body_reads(Srv, 100))
    end).

keyword_rebuild_preserves_active_index_and_resumes_test() ->
    with_index(#{}, fun(Srv) ->
        P = <<"p1">>,
        Q = #{<<"text">> => <<"first">>},
        {ok, _} = run(Q),
        #{last_success_at := At} = await_runs(1, 120),
        ?assertEqual({error, unknown_account}, mailio_mcp_shadow:rebuild(<<"denied">>)),
        ok = mailio_fake_imap:set_failure(Srv, {body, 101}, true),
        ok = mailio_mcp_shadow:rebuild(P),
        #{last_success_at := At, last_outcome := failed, lag_seconds := Lag} = await_shadow(
            failed, 120
        ),
        ?assert(is_integer(Lag) andalso Lag >= 0),
        ?assertEqual(2, body_reads(Srv, 100)),
        {ok, #{<<"count">> := 1, <<"freshness">> := #{<<"source">> := <<"keyword_index">>}}} = run(
            Q
        ),
        ok = mailio_fake_imap:set_failure(Srv, {body, 101}, false),
        ok = mailio_mcp_shadow:refresh(P),
        #{last := #{fetched := 1}, last_outcome := completed} = await_runs(2, 150),
        ?assertEqual(2, body_reads(Srv, 100)),
        ?assertEqual(3, body_reads(Srv, 101))
    end).

index_controls_require_keyword_mode_test() ->
    ?assertEqual({error, disabled}, mailio_mcp_shadow:pause()),
    with_shadow([<<"fake">>], 2000, fun() ->
        ?assertEqual({error, unsupported}, mailio_mcp_shadow:rebuild(<<"p1">>)),
        ?assertEqual({error, unsupported}, mailio_mcp_shadow:pause())
    end).

paused_index_ignores_periodic_checks_test() ->
    with_index(#{principal => <<"p1">>, reconcile_seconds => 1}, fun(Srv) ->
        #{age_seconds := unknown, lag_seconds := unknown} = mailio_mcp_shadow:status(),
        ok = mailio_mcp_shadow:pause(),
        Before = mailio_fake_imap:commands(Srv),
        timer:sleep(1150),
        ?assertEqual(Before, mailio_fake_imap:commands(Srv)),
        ?assertMatch(#{state := paused, completed := 0}, mailio_mcp_shadow:status())
    end).

keyword_batch_reuses_selection_and_rejects_missing_body_test() ->
    with_index(#{batch_size => 4}, fun(Srv) ->
        ok = mailio_fake_imap:set_failure(Srv, {body, 101}, true),
        ok = mailio_mcp_shadow:refresh(<<"p1">>),
        #{completed := 0} = await_shadow(failed, 120),
        ?assertEqual(2, selections(Srv)),
        ok = mailio_fake_imap:set_failure(Srv, {body, 101}, false),
        ok = mailio_mcp_shadow:refresh(<<"p1">>),
        #{last := #{indexed := 2, fetched := 2}} = await_runs(1, 120),
        ?assertEqual(5, selections(Srv)),
        ?assertEqual(2, body_reads(Srv, 100)),
        ?assertEqual(2, body_reads(Srv, 101))
    end).

selections(Srv) ->
    length([ok || <<"EXAMINE ", _/binary>> <- mailio_fake_imap:commands(Srv)]).
