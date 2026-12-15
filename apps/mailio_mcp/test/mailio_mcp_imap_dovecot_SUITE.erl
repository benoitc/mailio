%%% Copyright (c) 2026 Benoit Chesneau
%%% Apache License 2.0
%%%
%%% The IMAP adapter against a real server (Dovecot), for what GreenMail and the
%%% fake server cannot show: QRESYNC, STARTTLS, implicit TLS, UTF-8 search and
%%% UTF-7 mailbox names. Start it first:
%%%   apps/mailio/test/mailpit/gen-certs.sh
%%%   (cd apps/mailio_mcp/test/dovecot && docker compose up -d --build)
-module(mailio_mcp_imap_dovecot_SUITE).
-include_lib("common_test/include/ct.hrl").

-export([all/0, init_per_suite/1, end_per_suite/1, init_per_testcase/2]).
-export([
    larger_keyword_mailbox/1,
    persistent_keyword_index/1,
    keyword_snippets_and_coverage/1,
    shadow_compares_body_matches/1,
    advertises_qresync/1,
    search_and_read/1,
    reading_keeps_mail_unread/1,
    utf8_search_uses_a_literal/1,
    utf7_mailbox_name/1,
    changes_with_qresync/1,
    changes_fall_back_without_a_modseq/1,
    idle_times_out/1,
    idle_wakes_for_new_mail_flags_and_expunges/1,
    idle_sees_a_change_made_before_it_started/1,
    implicit_tls_verified/1,
    starttls_verified/1,
    untrusted_certificate_refused/1,
    wrong_password_is_not_retried/1
]).

-define(PLAIN, 31143).
-define(TLS, 31993).

all() ->
    [
        larger_keyword_mailbox,
        persistent_keyword_index,
        keyword_snippets_and_coverage,
        shadow_compares_body_matches,
        advertises_qresync,
        search_and_read,
        reading_keeps_mail_unread,
        utf8_search_uses_a_literal,
        utf7_mailbox_name,
        changes_with_qresync,
        changes_fall_back_without_a_modseq,
        idle_times_out,
        idle_wakes_for_new_mail_flags_and_expunges,
        idle_sees_a_change_made_before_it_started,
        implicit_tls_verified,
        starttls_verified,
        untrusted_certificate_refused,
        wrong_password_is_not_retried
    ].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(ssl),
    %% the counters live in an ETS table, so it needs an owner that outlives init
    Self = self(),
    Holder = spawn(fun() ->
        ok = mailio_mcp_stats:init(),
        Self ! stats_ready,
        receive
            stop -> ok
        end
    end),
    receive
        stats_ready -> ok
    end,
    case reachable(?PLAIN) of
        false ->
            {skip, "Dovecot is not running (see the header of this suite)"};
        true ->
            case find_ca(proplists:get_value(data_dir, Config)) of
                undefined ->
                    {skip, "run apps/mailio/test/mailpit/gen-certs.sh and restart Dovecot"};
                CA ->
                    case wait_ready(120) of
                        ok ->
                            [{ca, CA}, {holder, Holder} | Config];
                        timeout ->
                            Holder ! stop,
                            {skip, "Dovecot is running but does not accept logins after 60 seconds"}
                    end
            end
    end.

end_per_suite(Config) ->
    case proplists:get_value(holder, Config) of
        undefined ->
            ok;
        Pid ->
            Pid ! stop,
            ok
    end.

init_per_testcase(_, Config) ->
    purge(<<"INBOX">>),
    mailio_mcp_stats:reset(),
    Config.

reachable(Port) ->
    case gen_tcp:connect("127.0.0.1", Port, [binary], 500) of
        {ok, S} ->
            gen_tcp:close(S),
            true;
        _ ->
            false
    end.

find_ca(Dir) ->
    Rel = "apps/mailio/test/mailpit/certs/ca.pem",
    case filelib:is_file(filename:join(Dir, Rel)) of
        true ->
            filename:join(Dir, Rel);
        false ->
            Up = filename:dirname(string:trim(Dir, trailing, "/")),
            case Up =:= Dir of
                true -> undefined;
                false -> find_ca(Up)
            end
    end.

%%--------------------------------------------------------------------
%% Helpers

account() -> account(#{}).
account(Over) ->
    #{
        id => <<"dovecot">>,
        incoming => maps:merge(
            #{protocol => imap, host => "127.0.0.1", port => ?PLAIN, tls => none}, Over
        ),
        auth => #{user => <<"testuser">>, secret => {value, <<"testpass">>}, mechanism => plain}
    }.

%% Dovecot answers "waiting for authentication" for a few seconds after start.
%% Wait for Dovecot to accept a login, once for the whole suite: a cold
%% container takes a while, and one skip is clearer than every case failing.
wait_ready(0) ->
    timeout;
wait_ready(N) ->
    case mailio_mcp_imap_io:open(account()) of
        {ok, C} ->
            mailio_mcp_imap_io:close(C),
            ok;
        {error, _} ->
            timer:sleep(500),
            wait_ready(N - 1)
    end.

with_conn(Fun) ->
    {ok, C} = mailio_mcp_imap_io:open(account()),
    try
        Fun(C)
    after
        mailio_mcp_imap_io:close(C)
    end.

run(C, Parts) ->
    {ok, Events, _} = mailio_mcp_imap_io:cmd(C, Parts),
    Events.

purge(Box) ->
    with_conn(fun(C) ->
        case
            mailio_mcp_imap_io:cmd(C, [
                <<"SELECT ">>, mailio_mcp_imap_io:quote(mailio_mcp_imap_io:utf7_encode(Box))
            ])
        of
            {ok, Ev, _} ->
                case [N || {exists, N} <- Ev, N > 0] of
                    [] ->
                        ok;
                    _ ->
                        run(C, [<<"STORE 1:* +FLAGS (\\Deleted)">>]),
                        run(C, [<<"EXPUNGE">>])
                end;
            _ ->
                ok
        end
    end).

append(Box, Flags, Date, Raw) ->
    with_conn(fun(C) ->
        {ok, _, _} = mailio_mcp_imap_io:cmd(C, [
            <<"APPEND ">>,
            mailio_mcp_imap_io:quote(mailio_mcp_imap_io:utf7_encode(Box)),
            <<" (">>,
            Flags,
            <<") \"">>,
            Date,
            <<"\" ">>,
            {literal, iolist_to_binary(Raw)}
        ]),
        ok
    end).

msg(Spec) -> mailio_mcp_lib:msg(Spec).

flags_of(Uid) ->
    with_conn(fun(C) ->
        run(C, [<<"EXAMINE INBOX">>]),
        Ev = run(C, [<<"UID FETCH ">>, integer_to_binary(Uid), <<" (FLAGS)">>]),
        [
            [string:lowercase(F) || F <- proplists:get_value(flags, Items, [])]
         || {fetch, _, Items} <- Ev
        ]
    end).

all_uids() ->
    with_conn(fun(C) ->
        run(C, [<<"EXAMINE INBOX">>]),
        lists:sort(lists:append([U || {search, U} <- run(C, [<<"UID SEARCH ALL">>])]))
    end).

counter(Kind) -> maps:get({<<"dovecot">>, Kind, req}, mailio_mcp_stats:snapshot(), 0).

changes(Prev) -> mailio_mcp_imap:changes(account(), <<"INBOX">>, Prev).

%%--------------------------------------------------------------------
%% Cases

advertises_qresync(_) ->
    #{reachable := true, extensions := Ext} = mailio_mcp_imap:capabilities(account()),
    true = lists:member(<<"QRESYNC">>, Ext),
    true = lists:member(<<"CONDSTORE">>, Ext),
    ok.

seed_three() ->
    Pdf = crypto:strong_rand_bytes(2000),
    append(
        <<"INBOX">>,
        <<>>,
        <<"10-Mar-2026 10:00:00 +0000">>,
        msg(#{
            from => <<"billing@vendor.test">>,
            to => <<"me@x.test">>,
            subject => <<"Invoice 2026">>,
            body => <<"Please pay.\r\n">>,
            attachment => {<<"inv.pdf">>, <<"application/pdf">>, Pdf}
        })
    ),
    append(
        <<"INBOX">>,
        <<>>,
        <<"11-Mar-2026 10:00:00 +0000">>,
        msg(#{
            from => <<"a@x.test">>,
            to => <<"me@x.test">>,
            subject => <<"Café noir"/utf8>>,
            body => <<"Un café, merci.\r\n"/utf8>>
        })
    ),
    append(
        <<"INBOX">>,
        <<"\\Seen">>,
        <<"12-Mar-2026 10:00:00 +0000">>,
        msg(#{
            from => <<"b@x.test">>,
            to => <<"me@x.test">>,
            subject => <<"Lunch">>,
            date => <<"Mon, 23 Nov 2026 10:00:01 +0100">>,
            body => <<"Noon?\r\n">>
        })
    ),
    Pdf.

hits(Q) ->
    {ok, Hits, _} = mailio_mcp_imap:search(account(), maps:merge(#{mailboxes => [<<"INBOX">>]}, Q)),
    Hits.

subjects(Hits) -> lists:sort([maps:get(subject, H) || H <- Hits]).

search_and_read(_) ->
    Pdf = seed_three(),
    [<<"Invoice 2026">>] = subjects(hits(#{subject => <<"Invoice">>})),
    [<<"Invoice 2026">>] = subjects(hits(#{from => <<"vendor">>})),
    [<<"Lunch">>] = subjects(hits(#{text => <<"Noon">>})),
    %% flags and attachments
    [<<"Café noir"/utf8>>, <<"Invoice 2026">>] = subjects(hits(#{unread => true})),
    [<<"Lunch">>] = subjects(hits(#{unread => false})),
    [<<"Invoice 2026">>] = subjects(hits(#{has_attachment => true})),
    %% exact time window on the received date (inclusive start, exclusive end)
    {ok, S, _} = mailio_mcp_time:parse_bound(<<"2026-03-11T00:00:00Z">>, undefined),
    {ok, E, _} = mailio_mcp_time:parse_bound(<<"2026-03-12T00:00:00Z">>, undefined),
    [<<"Café noir"/utf8>>] = subjects(hits(#{since => S, before => E})),
    %% read the message with the attachment, then fetch just that part
    [Inv] = hits(#{subject => <<"Invoice">>}),
    Loc = maps:with([mailbox, uv, uid], Inv),
    {ok, Msg} = mailio_mcp_imap:read_message(account(), Loc, #{}),
    <<"Please pay.">> = string:trim(maps:get(text, Msg)),
    [#{id := PartId, name := <<"inv.pdf">>, type := <<"application/pdf">>}] = maps:get(
        attachments, Msg
    ),
    {ok, #{bytes := Pdf, complete := true}} = mailio_mcp_imap:fetch_part(
        account(), Loc, PartId, 1000000
    ),
    ok.

reading_keeps_mail_unread(_) ->
    seed_three(),
    [Inv] = hits(#{subject => <<"Invoice">>}),
    Loc = maps:with([mailbox, uv, uid], Inv),
    {ok, _} = mailio_mcp_imap:read_message(account(), Loc, #{}),
    {ok, _, _} = mailio_mcp_imap:thread(account(), Loc, 10),
    _ = hits(#{text => <<"pay">>}),
    [Flags] = flags_of(maps:get(uid, Loc)),
    false = lists:member(<<"\\seen">>, Flags),
    ok.

utf8_search_uses_a_literal(_) ->
    seed_three(),
    %% a subject with a non-ASCII character goes to the server as a literal
    [<<"Café noir"/utf8>>] = subjects(hits(#{subject => <<"Café"/utf8>>})),
    [<<"Café noir"/utf8>>] = subjects(hits(#{text => <<"café"/utf8>>})),
    ok.

utf7_mailbox_name(_) ->
    Name = <<"Envoy\xc3\xa9s"/utf8>>,
    with_conn(fun(C) ->
        _ = mailio_mcp_imap_io:cmd(C, [
            <<"CREATE ">>, mailio_mcp_imap_io:quote(mailio_mcp_imap_io:utf7_encode(Name))
        ])
    end),
    purge(Name),
    append(
        Name,
        <<>>,
        <<"10-Mar-2026 10:00:00 +0000">>,
        msg(#{from => <<"a@x.test">>, to => <<"me@x.test">>, subject => <<"In a folder">>})
    ),
    {ok, Boxes} = mailio_mcp_imap:list_mailboxes(account(), true),
    [Box] = [B || B = #{name := N} <- Boxes, N =:= Name],
    1 = maps:get(messages, Box),
    {ok, [Hit], _} = mailio_mcp_imap:search(account(), #{mailboxes => [Name]}),
    <<"In a folder">> = maps:get(subject, Hit),
    ok.

changes_with_qresync(_) ->
    seed_three(),
    [U1, U2, U3] = all_uids(),
    {ok, #{baseline := true, snapshot := S0}} = changes(undefined),
    true = is_integer(maps:get(modseq, S0)),
    3 = maps:get(exists, S0),
    %% the baseline is the only call that lists the flags; count from here
    mailio_mcp_stats:reset(),
    %% nothing happened
    {ok, #{unchanged := true}} = changes(S0),
    1 = counter(changes_qresync),
    %% a flag changes on the server
    with_conn(fun(C) ->
        run(C, [<<"SELECT INBOX">>]),
        run(C, [<<"UID STORE ">>, integer_to_binary(U1), <<" +FLAGS (\\Seen)">>])
    end),
    {ok, R1} = changes(S0),
    [#{uid := U1, unread := false}] = maps:get(updated, R1),
    [] = maps:get(added, R1),
    [] = maps:get(removed, R1),
    S1 = maps:get(snapshot, R1),
    %% a message arrives
    append(
        <<"INBOX">>,
        <<>>,
        <<"13-Mar-2026 10:00:00 +0000">>,
        msg(#{from => <<"c@x.test">>, to => <<"me@x.test">>, subject => <<"Fresh">>})
    ),
    {ok, R2} = changes(S1),
    1 = maps:get(added_total, R2),
    [#{subject := <<"Fresh">>}] = maps:get(added, R2),
    S2 = maps:get(snapshot, R2),
    4 = maps:get(exists, S2),
    %% a message is expunged
    with_conn(fun(C) ->
        run(C, [<<"SELECT INBOX">>]),
        run(C, [<<"UID STORE ">>, integer_to_binary(U2), <<" +FLAGS (\\Deleted)">>]),
        run(C, [<<"EXPUNGE">>])
    end),
    {ok, R3} = changes(S2),
    [U2] = maps:get(removed, R3),
    S3 = maps:get(snapshot, R3),
    3 = maps:get(exists, S3),
    %% the chain is consistent: nothing is reported twice
    {ok, #{unchanged := true}} = changes(S3),
    %% and the checkpoint from before the expunge still sees it, once
    {ok, R4} = changes(S2),
    [U2] = maps:get(removed, R4),
    %% every call above took the QRESYNC path, none listed the whole mailbox
    0 = counter(changes_full),
    true = counter(changes_qresync) >= 6,
    true = lists:member(U3, maps:keys(maps:get(flags, S3))),
    ok.

changes_fall_back_without_a_modseq(_) ->
    seed_three(),
    {ok, #{snapshot := S0}} = changes(undefined),
    mailio_mcp_stats:reset(),
    [U | _] = all_uids(),
    with_conn(fun(C) ->
        run(C, [<<"SELECT INBOX">>]),
        run(C, [<<"UID STORE ">>, integer_to_binary(U), <<" +FLAGS (\\Seen)">>])
    end),
    {ok, R} = changes(S0#{modseq => undefined}),
    [#{uid := U}] = maps:get(updated, R),
    1 = counter(changes_full),
    0 = counter(changes_qresync),
    ok.

wait(Snap, Ms) -> mailio_mcp_imap:wait_for_change(account(), <<"INBOX">>, Snap, Ms).

timed(Fun) ->
    T0 = erlang:monotonic_time(millisecond),
    R = Fun(),
    {R, erlang:monotonic_time(millisecond) - T0}.

baseline() ->
    {ok, #{snapshot := S}} = changes(undefined),
    S.

idle_times_out(_) ->
    seed_three(),
    S = baseline(),
    {timeout, Ms} = timed(fun() -> wait(S, 1500) end),
    true = Ms >= 1400,
    1 = counter(idle_timeout),
    ok.

idle_wakes_for_new_mail_flags_and_expunges(_) ->
    seed_three(),
    [U1, U2, _] = all_uids(),
    S0 = baseline(),
    %% new mail from another connection while the wait is in IDLE
    spawn_link(fun() ->
        timer:sleep(700),
        append(
            <<"INBOX">>,
            <<>>,
            <<"14-Mar-2026 10:00:00 +0000">>,
            msg(#{from => <<"d@x.test">>, to => <<"me@x.test">>, subject => <<"Pushed">>})
        )
    end),
    {changed, Ms1} = timed(fun() -> wait(S0, 20000) end),
    true = Ms1 < 10000,
    {ok, #{snapshot := S1, added := [#{subject := <<"Pushed">>}]}} = changes(S0),
    %% a flag change
    spawn_link(fun() ->
        timer:sleep(700),
        with_conn(fun(C) ->
            run(C, [<<"SELECT INBOX">>]),
            run(C, [<<"UID STORE ">>, integer_to_binary(U1), <<" +FLAGS (\\Seen)">>])
        end)
    end),
    {changed, Ms2} = timed(fun() -> wait(S1, 20000) end),
    true = Ms2 < 10000,
    {ok, #{snapshot := S2}} = changes(S1),
    %% an expunge
    spawn_link(fun() ->
        timer:sleep(700),
        with_conn(fun(C) ->
            run(C, [<<"SELECT INBOX">>]),
            run(C, [<<"UID STORE ">>, integer_to_binary(U2), <<" +FLAGS (\\Deleted)">>]),
            run(C, [<<"EXPUNGE">>])
        end)
    end),
    {changed, Ms3} = timed(fun() -> wait(S2, 20000) end),
    true = Ms3 < 10000,
    3 = counter(idle_woken),
    ok.

%% The checkpoint is compared before IDLE starts, so a change made just
%% before the wait is reported at once.
idle_sees_a_change_made_before_it_started(_) ->
    seed_three(),
    S = baseline(),
    append(
        <<"INBOX">>,
        <<>>,
        <<"15-Mar-2026 10:00:00 +0000">>,
        msg(#{from => <<"e@x.test">>, to => <<"me@x.test">>, subject => <<"Earlier">>})
    ),
    {changed, Ms} = timed(fun() -> wait(S, 20000) end),
    true = Ms < 5000,
    ok.

implicit_tls_verified(Config) ->
    A = account(#{
        host => "localhost", port => ?TLS, tls => implicit, cacertfile => ?config(ca, Config)
    }),
    seed_three(),
    {ok, Hits, _} = mailio_mcp_imap:search(A, #{mailboxes => [<<"INBOX">>]}),
    3 = length(Hits),
    ok.

starttls_verified(Config) ->
    A = account(#{
        host => "localhost", port => ?PLAIN, tls => starttls, cacertfile => ?config(ca, Config)
    }),
    seed_three(),
    {ok, Hits, _} = mailio_mcp_imap:search(A, #{mailboxes => [<<"INBOX">>]}),
    3 = length(Hits),
    ok.

untrusted_certificate_refused(_) ->
    %% the test CA is not in the default trust store
    {error, {unavailable, _}} =
        mailio_mcp_imap:search(
            account(#{host => "localhost", port => ?TLS, tls => implicit}),
            #{mailboxes => [<<"INBOX">>]}
        ),
    {error, {unavailable, _}} =
        mailio_mcp_imap:search(
            account(#{host => "localhost", port => ?PLAIN, tls => starttls}),
            #{mailboxes => [<<"INBOX">>]}
        ),
    ok.

wrong_password_is_not_retried(_) ->
    A = (account())#{
        auth => #{user => <<"testuser">>, secret => {value, <<"nope">>}, mechanism => plain}
    },
    T0 = erlang:monotonic_time(millisecond),
    {error, {unavailable, authentication_failed}} = mailio_mcp_imap:search(A, #{
        mailboxes => [<<"INBOX">>]
    }),
    {error, {unavailable, authentication_failed}} = mailio_mcp_imap:search(A, #{
        mailboxes => [<<"INBOX">>]
    }),
    true = erlang:monotonic_time(millisecond) - T0 < 20000,
    ok.

shadow_compares_body_matches(Config) ->
    _ = seed_three(),
    Id = <<"dovecot">>,
    Principal = <<"reader">>,
    Settings = [
        {data_dir, filename:join(?config(priv_dir, Config), "shadow")},
        {accounts, [account()]},
        {principals, [#{id => Principal, grants => #{Id => #{role => read, identities => []}}}]},
        {search, #{mode => shadow, accounts => [Id]}}
    ],
    Old = [{K, application:get_env(mailio_mcp, K)} || {K, _} <- Settings],
    ok = application:set_env([{mailio_mcp, Settings}]),
    try
        {ok, Sup} = mailio_mcp_sup:start_link(),
        try
            {ok, #{<<"count">> := 1}} = mailio_mcp_search:run(
                Principal,
                #{<<"account_ids">> => [Id], <<"text">> => <<"merci">>}
            ),
            #{
                last := #{
                    sampled := 3,
                    live_top := 1,
                    bm25_top := 1,
                    overlap := 1,
                    sample_capped := false
                }
            } = mailio_mcp_lib:wait_sample(300),
            [#{uid := Uid}] = hits(#{text => <<"merci">>}),
            [Flags] = flags_of(Uid),
            false = lists:member(<<"\\seen">>, Flags)
        after
            unlink(Sup),
            gen_server:stop(Sup)
        end
    after
        lists:foreach(
            fun
                ({K, undefined}) -> application:unset_env(mailio_mcp, K);
                ({K, {ok, V}}) -> application:set_env(mailio_mcp, K, V)
            end,
            Old
        )
    end.

persistent_keyword_index(Config) ->
    _ = seed_three(),
    Id = <<"dovecot">>,
    Box = <<"INBOX">>,
    Args = #{<<"account_ids">> => [Id], <<"text">> => <<"invoice pay">>},
    with_keyword_config(Config, "keyword", fun() ->
        FirstCutoff = with_keyword_sup(fun() ->
            #{<<"count">> := 1} = keyword_query(#{<<"subject">> => <<"Lunch">>}),
            [#{uv := Generation, uid := LunchUid}] = hits(#{subject => <<"Lunch">>}),
            {known, First} = mailio_mcp_store:observe({imap, Id, Box, Generation, LunchUid}, #{}),
            %% Give the backfill a later observation second than the earlier live search.
            timer:sleep(max(0, (First + 1) * 1000 - erlang:system_time(millisecond))),
            #{<<"count">> := 0} = keyword_query(Args#{<<"count_only">> => true}),
            #{completed := 0, state := idle} = mailio_mcp_shadow:status(),
            #{<<"count">> := 0} = keyword_query(Args),
            #{last := #{indexed := 3, fetched := 3}} = mailio_mcp_lib:wait_sample(400),
            #{
                <<"hits">> := [#{<<"subject">> := <<"Invoice 2026">>}],
                <<"freshness">> := #{<<"source">> := <<"keyword_index">>}
            } = keyword_query(Args),
            mailio_mcp_time:to_rfc3339(First + 1)
        end),
        with_keyword_sup(fun() ->
            #{<<"count">> := 1, <<"freshness">> := #{<<"source">> := <<"keyword_index">>}} =
                keyword_query(Args),
            #{completed := 0, state := idle} = mailio_mcp_shadow:status(),
            [#{uid := Uid}] = hits(#{subject => <<"Invoice">>}),
            [Flags] = flags_of(Uid),
            false = lists:member(<<"\\seen">>, Flags),
            Page = Args#{<<"text">> => <<"invoice pay lunch">>, <<"limit">> => 1},
            #{<<"next_cursor">> := Token, <<"hits">> := [#{<<"subject">> := <<"Invoice 2026">>}]} =
                keyword_query(Page),
            #{<<"hits">> := [#{<<"subject">> := <<"Lunch">>}]} =
                keyword_query(Page#{<<"cursor">> => Token}),
            #{<<"hits">> := [#{<<"excerpt">> := <<"inv.pdf">>, <<"excerpt_untrusted">> := true}]} =
                keyword_query(Args#{
                    <<"text">> => <<"unrelated/PDF">>, <<"fields">> => [<<"excerpt">>]
                }),
            filtered_keyword_queries(Args, Uid, FirstCutoff),
            purge(Box),
            #{<<"count">> := 0, <<"freshness">> := #{<<"source">> := <<"server">>}} = keyword_query(
                Args
            ),
            #{last := #{indexed := 0}} = mailio_mcp_lib:wait_sample(400),
            {error, cursor_query_mismatch} =
                mailio_mcp_search:run(<<"reader">>, Page#{<<"cursor">> => Token}),
            #{<<"count">> := 0, <<"freshness">> := #{<<"source">> := <<"keyword_index">>}} =
                keyword_query(Args)
        end)
    end).

with_keyword_config(Config, Name, Fun) ->
    Id = <<"dovecot">>,
    Box = <<"INBOX">>,
    Dir = filename:join(?config(priv_dir, Config), Name),
    Settings = [
        {data_dir, Dir},
        {accounts, [account()]},
        {principals, [#{id => <<"reader">>, grants => #{Id => #{role => read, identities => []}}}]},
        {search, #{
            mode => imap_keyword,
            account => Id,
            mailbox => Box,
            batch_size => 1,
            deadline_ms => 30000
        }}
    ],
    Old = [{K, application:get_env(mailio_mcp, K)} || {K, _} <- Settings],
    ok = application:set_env([{mailio_mcp, Settings}]),
    try
        Fun()
    after
        lists:foreach(
            fun
                ({K, undefined}) -> application:unset_env(mailio_mcp, K);
                ({K, {ok, V}}) -> application:set_env(mailio_mcp, K, V)
            end,
            Old
        )
    end.

filtered_keyword_queries(Args, InvoiceUid, FirstCutoff) ->
    Query = Args#{
        <<"text">> => <<"invoice pay lunch">>,
        <<"from">> => <<"b@x.test">>,
        <<"to">> => <<"me@x.test">>,
        <<"subject">> => <<"Lunch">>,
        <<"unread">> => false
    },
    Old = application:get_env(mailio_mcp, limits),
    Limits = application:get_env(mailio_mcp, limits, #{}),
    ok = application:set_env(mailio_mcp, limits, Limits#{max_candidates => 1}),
    try
        #{
            <<"hits">> := [#{<<"subject">> := <<"Lunch">>}],
            <<"count_approximate">> := false,
            <<"freshness">> := #{<<"source">> := <<"keyword_index">>}
        } = keyword_query(Query),
        keyword_metadata_filters(Args, FirstCutoff),
        lists:foreach(
            fun({K, V}) ->
                #{<<"count">> := 0, <<"freshness">> := #{<<"source">> := <<"keyword_index">>}} =
                    keyword_query(Query#{K => V})
            end,
            [
                {<<"from">>, <<"absent">>},
                {<<"to">>, <<"absent">>},
                {<<"subject">>, <<"absent">>},
                {<<"unread">>, true}
            ]
        )
    after
        case Old of
            undefined -> application:unset_env(mailio_mcp, limits);
            {ok, Value} -> application:set_env(mailio_mcp, limits, Value)
        end
    end,
    #{<<"count">> := 1, <<"freshness">> := #{<<"source">> := <<"keyword_index">>}} =
        keyword_query(Args#{<<"text">> => <<"merci">>, <<"subject">> => <<"Café"/utf8>>}),
    Page = Args#{<<"text">> => <<"invoice pay merci">>, <<"unread">> => true, <<"limit">> => 1},
    #{<<"next_cursor">> := Cursor} = keyword_query(Page),
    with_conn(fun(C) ->
        run(C, [<<"SELECT INBOX">>]),
        run(C, [<<"UID STORE ">>, integer_to_binary(InvoiceUid), <<" +FLAGS.SILENT (\\Seen)">>])
    end),
    {error, cursor_query_mismatch} =
        mailio_mcp_search:run(<<"reader">>, Page#{<<"cursor">> => Cursor}).

keyword_metadata_filters(Args, FirstCutoff) ->
    Cases = [
        {#{<<"time_basis">> => <<"first_seen_at">>, <<"before">> => FirstCutoff}, [<<"Lunch">>]},
        {#{<<"since">> => <<"2026-03-12T10:00:00Z">>}, [<<"Lunch">>]},
        {#{<<"before">> => <<"2026-03-12T10:00:00Z">>}, [<<"Invoice 2026">>]},
        {#{<<"time_basis">> => <<"sent_at">>, <<"since">> => <<"2026-11-23T09:00:01Z">>}, [
            <<"Lunch">>
        ]},
        {#{<<"has_attachment">> => false}, [<<"Lunch">>]},
        {#{<<"has_attachment">> => true}, [<<"Invoice 2026">>]},
        {#{<<"has_attachment">> => true, <<"since">> => <<"2026-03-12T10:00:00Z">>}, []},
        {#{<<"time_basis">> => <<"first_seen_at">>, <<"before">> => <<"2000-01-01T00:00:00Z">>}, []}
    ],
    lists:foreach(
        fun({Filters, Expected}) ->
            Query = maps:merge(Args#{<<"text">> => <<"invoice pay lunch">>}, Filters),
            #{
                <<"hits">> := Results,
                <<"count_approximate">> := false,
                <<"freshness">> := #{<<"source">> := <<"keyword_index">>}
            } = keyword_query(Query),
            Expected = [S || #{<<"subject">> := S} <- Results],
            %% Ask live search about each text candidate without a cap hiding the other.
            Live = [
                S
             || S <- [<<"Invoice 2026">>, <<"Lunch">>],
                maps:get(
                    <<"count">>, keyword_query(Filters#{<<"subject">> => S, <<"refresh">> => true})
                ) =:= 1
            ],
            Expected = Live
        end,
        Cases
    ).

%% Compare the public search results on the checked-in mail corpus. Extra
%% messages exercise the page and byte limits beyond the small judged set.
keyword_snippets_and_coverage(Config) ->
    Dir = filename:dirname(code:which(?MODULE)),
    {ok, Terms} = file:consult(filename:join([Dir, "fixtures", "mail_search_corpus.terms"])),
    Inbox = [{Id, M} || {message, Id, #{mailbox := <<"INBOX">>} = M} <- Terms],
    lists:foreach(
        fun({_Id, M}) ->
            Flags = iolist_to_binary(lists:join(<<" ">>, maps:get(flags, M, []))),
            append(<<"INBOX">>, Flags, <<"10-Mar-2026 10:00:00 +0000">>, corpus_message(M))
        end,
        Inbox
    ),
    lists:foreach(
        fun(N) ->
            Subject = iolist_to_binary([
                binary:copy(<<"箱"/utf8>>, 100), <<" receipt ">>, integer_to_binary(N)
            ]),
            Body =
                case N of
                    1 ->
                        iolist_to_binary([
                            binary:copy(<<"partialtokenized words.\r\n">>, 90), <<"real token.">>
                        ]);
                    _ ->
                        <<"body">>
                end,
            append(
                <<"INBOX">>,
                <<>>,
                <<"12-Mar-2026 10:00:00 +0000">>,
                msg(#{
                    from => <<"pages@size.test">>,
                    to => <<"pages@size.test">>,
                    subject => Subject,
                    body => Body
                })
            )
        end,
        lists:seq(1, 24)
    ),
    with_keyword_config(Config, "keyword-corpus", fun() ->
        with_keyword_sup(fun() ->
            #{<<"freshness">> := #{<<"source">> := <<"server">>}} = keyword_query(#{
                <<"text">> => <<"coats">>
            }),
            Total = length(Inbox) + 24,
            #{last := #{indexed := Total}} = mailio_mcp_lib:wait_sample(1500),
            lists:foreach(
                fun({judgment, Case, Query, [Id]}) ->
                    #{subject := Expected} = proplists:get_value(Id, Inbox),
                    #{
                        <<"hits">> := [
                            #{
                                <<"subject">> := Expected,
                                <<"excerpt">> := Ex,
                                <<"excerpt_untrusted">> := true
                            }
                        ]
                    } =
                        keyword_query(#{<<"text">> => Query, <<"excerpt">> => true}),
                    Needle =
                        case Case of
                            html_only -> <<"coats">>;
                            multilingual -> <<"café"/utf8>>
                        end,
                    true = binary:match(Ex, Needle) =/= nomatch
                end,
                [
                    J
                 || {judgment, Case, _, _} = J <- Terms,
                    Case =:= html_only orelse Case =:= multilingual
                ]
            ),
            #{<<"hits">> := [#{<<"excerpt">> := Late}]} = keyword_query(#{
                <<"text">> => <<"token/nothere">>, <<"fields">> => [<<"excerpt">>]
            }),
            true = binary:match(Late, <<"real token.">>) =/= nomatch,
            true = string:length(Late) =< 160,
            corpus_filter_parity(),
            Budget = #{<<"text">> => <<"receipt">>, <<"limit">> => 100, <<"excerpt">> => true},
            First = keyword_query(Budget),
            #{
                <<"count">> := 24,
                <<"returned">> := Returned,
                <<"truncated">> := #{<<"reason">> := <<"result_budget">>}
            } = First,
            ct:pal("Ranked excerpt page: ~p hits, ~p bytes", [
                Returned, mailio_mcp_budget:size(First)
            ]),
            24 = length(corpus_handles(Budget))
        end)
    end).

corpus_message(#{html := Html} = M) ->
    mailio_mime_render:render(#{
        headers => [
            {<<"From">>, maps:get(from, M)},
            {<<"To">>, maps:get(to, M)},
            {<<"Subject">>, maps:get(subject, M)},
            {<<"Date">>, maps:get(date, M)}
        ],
        type => <<"text">>,
        subtype => <<"html">>,
        charset => <<"utf-8">>,
        body => Html
    });
corpus_message(M) ->
    msg(M).

corpus_filter_parity() ->
    %% Every sender and recipient belongs to a .test domain. The common term
    %% makes the same corpus eligible for the indexed and live comparisons.
    Filters = [
        #{<<"from">> => <<"billing@vendor.test">>},
        #{<<"to">> => <<"me@example.test">>},
        #{<<"subject">> => <<"Weekly digest">>},
        #{<<"unread">> => false},
        #{<<"unread">> => true},
        #{<<"has_attachment">> => true},
        #{<<"has_attachment">> => false},
        #{<<"since">> => <<"2026-03-10T10:00:00Z">>, <<"before">> => <<"2026-03-12T10:00:00Z">>},
        #{
            <<"time_basis">> => <<"sent_at">>,
            <<"on">> => <<"2026-03-03">>,
            <<"time_zone">> => <<"UTC">>
        },
        #{<<"time_basis">> => <<"first_seen_at">>, <<"before">> => <<"2000-01-01T00:00:00Z">>}
    ],
    lists:foreach(
        fun(F) ->
            Args = F#{<<"fields">> => [<<"subject">>], <<"group_copies">> => false},
            Live = corpus_handles(Args#{<<"refresh">> => true}),
            Live = corpus_handles(Args#{<<"text">> => <<"test">>})
        end,
        Filters
    ).

corpus_handles(Args) ->
    corpus_handles(Args, [], []).

corpus_handles(Args, Prev, SeenCursors) ->
    #{
        <<"hits">> := Hits,
        <<"returned">> := N,
        <<"count">> := Count,
        <<"count_approximate">> := false,
        <<"freshness">> := #{<<"source">> := Source}
    } = R = keyword_query(Args),
    Source =
        case maps:is_key(<<"text">>, Args) of
            true -> <<"keyword_index">>;
            false -> <<"server">>
        end,
    true = N =:= length(Hits) andalso N =< 20,
    true = mailio_mcp_budget:size(R) =< 8192,
    Handles = [H || #{<<"handle">> := H} <- Hits] ++ Prev,
    case maps:find(<<"next_cursor">>, R) of
        {ok, C} ->
            true = N > 0 andalso length(Handles) < Count,
            false = lists:member(C, SeenCursors),
            corpus_handles(Args#{<<"cursor">> => C}, Handles, [C | SeenCursors]);
        error ->
            Count = length(Handles),
            Sorted = lists:usort(Handles),
            Count = length(Sorted),
            Sorted
    end.

with_keyword_sup(Fun) ->
    {ok, Sup} = mailio_mcp_sup:start_link(),
    try
        Fun()
    after
        unlink(Sup),
        gen_server:stop(Sup)
    end.

keyword_query(Args) ->
    {ok, Result} = mailio_mcp_search:run(<<"reader">>, Args),
    Result.

%% Time from acknowledged APPEND through a change poll to the first
%% verified ranked result. Timings are observations, not pass thresholds.
larger_keyword_mailbox(Config) ->
    with_keyword_config(Config, "large", fun() ->
        {ok, Search} = application:get_env(mailio_mcp, search),
        ok = application:set_env(mailio_mcp, search, Search#{max_messages => 1024, batch_size => 32}),
        with_conn(fun(C) ->
            lists:foreach(fun(N) -> append_sample(C, <<"archive">>, N) end, lists:seq(1, 1021))
        end),
        with_keyword_sup(fun() ->
            P = <<"reader">>,
            Start = erlang:monotonic_time(millisecond),
            {ok, #{<<"checkpoint">> := Token}} = mailio_mcp_changes:run(P, #{}),
            #{last := #{indexed := 1021, fetched := 1021}} = mailio_mcp_lib:wait_sample(1600),
            ct:pal("Initial 1021 messages in ~p ms", [erlang:monotonic_time(millisecond) - Start]),
            with_conn(fun(C) ->
                lists:foldl(
                    fun(N, Prev) ->
                        Term = <<"delivery", (integer_to_binary(N))/binary>>,
                        append_sample(C, Term, N),
                        T = erlang:monotonic_time(millisecond),
                        {ok, #{<<"checkpoint">> := Next, <<"unchanged">> := false}} =
                            mailio_mcp_changes:run(P, #{<<"checkpoint">> => Prev}),
                        #{last := #{indexed := N, fetched := 1}} = wait_for_index(N - 1020, 1600),
                        #{
                            <<"count">> := 1,
                            <<"hits">> := [#{<<"subject">> := Term}],
                            <<"freshness">> := #{<<"source">> := <<"keyword_index">>}
                        } =
                            keyword_query(#{<<"text">> => Term}),
                        ct:pal("Delivery at ~p messages visible in ~p ms", [
                            N, erlang:monotonic_time(millisecond) - T
                        ]),
                        Next
                    end,
                    Token,
                    lists:seq(1022, 1024)
                ),
                append_sample(C, <<"overflow">>, 1025)
            end),
            #{<<"freshness">> := #{<<"source">> := <<"server">>}} =
                keyword_query(#{<<"text">> => <<"overflow">>, <<"count_only">> => true})
        end)
    end).

wait_for_index(_, 0) ->
    ct:fail(mailio_mcp_shadow:status());
wait_for_index(N, Left) ->
    case mailio_mcp_shadow:status() of
        #{completed := N} = Status ->
            Status;
        #{failed := 0, timed_out := 0} ->
            timer:sleep(20),
            wait_for_index(N, Left - 1);
        Other ->
            ct:fail(Other)
    end.

append_sample(C, Subject, N) ->
    Raw = msg(#{
        from => <<"billing@example.test">>,
        to => <<"reader@example.test">>,
        subject => Subject,
        body => <<"Invoice reference ", (integer_to_binary(N))/binary>>
    }),
    run(C, [<<"APPEND INBOX ">>, {literal, iolist_to_binary(Raw)}]).
