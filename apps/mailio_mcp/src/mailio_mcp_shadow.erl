%%% Copyright (c) 2026 Benoit Chesneau
%%% Apache License 2.0
%%%
%%% @doc Compare live keyword searches with a disposable in-memory BM25 sample.
-module(mailio_mcp_shadow).
-behaviour(gen_server).

-export([start_link/0, offer/7, status/0, document/1, document_fields/1, request_build/3, changed/3]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% The first message to a reply alias consumes it. Concurrent callers can
%% neither enqueue another sample nor block waiting for the worker.
offer(
    P,
    #{text := T, mailboxes := [Box]} = Q,
    undefined,
    [#{account := Id, status := complete}],
    [fresh],
    Sorted,
    Limit
) when
    is_binary(T), byte_size(T) =< 512, is_binary(Box), byte_size(Box) =< 1024
->
    case slot(Id) of
        [{slot, Alias}] ->
            Filters = [from, to, subject, unread, has_attachment, since, before],
            case lists:all(fun(K) -> maps:get(K, Q) =:= undefined end, Filters) of
                true ->
                    K = min(20, Limit),
                    Live = [key(H) || H <- lists:sublist(Sorted, K)],
                    _ = Alias ! {sample, Alias, P, Id, Box, T, K, Live},
                    ok;
                false ->
                    ok
            end;
        _ ->
            ok
    end;
offer(_, _, _, _, _, _, _) ->
    ok.

slot(Id) ->
    try
        case ets:member(?MODULE, {account, Id}) of
            true -> ets:lookup(?MODULE, slot);
            false -> []
        end
    catch
        error:badarg -> []
    end.

%% The same one-shot slot bounds persistent backfills.
request_build(P, Id, Box) ->
    notify({build, Id, Box}, P).

%% A change during a build can reserve one follow-up inventory check.
changed(P, Id, Box) ->
    notify({changed, Id, Box}, P).

notify(Key, P) ->
    try ets:lookup_element(?MODULE, Key, 2) of
        Alias ->
            _ = Alias ! {build, Alias, P},
            ok
    catch
        error:badarg -> ok
    end.

%% Only counts and elapsed time are retained between samples.
status() ->
    try
        ets:lookup_element(?MODULE, status, 2)
    catch
        error:badarg -> disabled
    end.

init([]) ->
    case application:get_env(mailio_mcp, search, #{}) of
        #{mode := imap_keyword, account := Id, mailbox := Box} = Config when
            is_binary(Id), is_binary(Box), byte_size(Box) > 0, byte_size(Box) =< 1024
        ->
            Max = maps:get(max_messages, Config, 128),
            Batch = maps:get(batch_size, Config, 4),
            Ms = maps:get(deadline_ms, Config, 5000),
            Periodic = periodic(Config),
            case
                Periodic =/= invalid andalso valid([Id], Batch, Ms) andalso is_integer(Max) andalso
                    Max >= 1 andalso Max =< 256
            of
                true ->
                    S = init_worker([Id], Batch, Ms),
                    true = ets:insert(?MODULE, {{keyword, Id, Box}, Max}),
                    {ok, ready(S#{slot => {build, Id, Box}, max => Max, periodic => Periodic})};
                false ->
                    {stop, invalid_keyword_config}
            end;
        #{mode := imap_keyword} ->
            {stop, invalid_keyword_config};
        #{mode := shadow, accounts := Ids} = Config when is_list(Ids), Ids =/= [] ->
            N = maps:get(sample_size, Config, 16),
            Ms = maps:get(deadline_ms, Config, 5000),
            case valid(Ids, N, Ms) of
                true ->
                    S = init_worker(Ids, N, Ms),
                    true = ets:insert(?MODULE, [{{account, Id}} || Id <- Ids]),
                    {ok, ready(S#{slot => slot})};
                false ->
                    {stop, invalid_shadow_config}
            end;
        #{mode := shadow} ->
            {stop, invalid_shadow_config};
        _ ->
            ignore
    end.

periodic(#{reconcile_seconds := Sec, principal := P}) when
    is_integer(Sec), Sec >= 1, Sec =< 86400, is_binary(P), byte_size(P) > 0
->
    {Sec * 1000, P};
periodic(#{reconcile_seconds := _}) ->
    invalid;
periodic(_) ->
    disabled.

init_worker(Ids, N, Ms) ->
    process_flag(trap_exit, true),
    _ = ets:new(?MODULE, [named_table, protected, {read_concurrency, true}]),
    #{
        accounts => maps:from_keys(Ids, true),
        size => N,
        timeout => Ms,
        stats => #{completed => 0, failed => 0, timed_out => 0}
    }.

valid(Ids, N, Ms) ->
    is_integer(N) andalso N >= 1 andalso N =< 32 andalso
        is_integer(Ms) andalso Ms >= 1 andalso Ms =< 30000 andalso
        lists:all(fun is_binary/1, Ids).

ready(#{stats := Stats, slot := Key} = S) ->
    %% Reuse the change slot across worker exit. A notification still in
    %% transit then reaches the idle owner even if the worker exits first.
    Alias =
        case maps:find(pending, S) of
            {ok, Pending} -> Pending;
            error -> erlang:alias([reply])
        end,
    Clean = maps:without([worker, timer, expired, outcome, pending, again], S),
    true = ets:insert(?MODULE, [{Key, Alias}, {status, Stats#{state => idle}}]),
    _ =
        case Key of
            {build, Id, Box} ->
                true = ets:insert(?MODULE, {{changed, Id, Box}, Alias}),
                case maps:find(again, S) of
                    {ok, P} -> self() ! {build, Alias, P};
                    error -> ok
                end;
            slot ->
                ok
        end,
    case maps:get(periodic, S, disabled) of
        disabled ->
            Clean#{alias => Alias};
        {Ms, Principal} ->
            T = erlang:send_after(Ms, self(), {build, Alias, Principal}),
            Clean#{alias => Alias, poll => T}
    end.

handle_call(_, _, S) -> {reply, {error, unsupported}, S}.
handle_cast(_, S) -> {noreply, S}.

handle_info(
    {sample, Alias, P, Id, Box, T, K, Live},
    #{alias := Alias, slot := slot, size := N, accounts := Accounts} = S
) when is_map_key(Id, Accounts) ->
    start_work(fun() -> compare(P, Id, Box, T, K, Live, N) end, S);
handle_info(
    {build, Alias, P}, #{alias := Alias, slot := {build, Id, Box}, max := Max, size := N} = S
) ->
    _ =
        case maps:find(poll, S) of
            {ok, T} -> erlang:cancel_timer(T);
            error -> ok
        end,
    erlang:unalias(Alias),
    Pending = erlang:alias([reply]),
    true = ets:insert(?MODULE, {{changed, Id, Box}, Pending}),
    start_work(fun() -> mailio_mcp_keyword:backfill(P, Id, Box, Max, N) end, S#{pending => Pending});
handle_info({build, Pending, P}, #{pending := Pending} = S) ->
    {noreply, S#{again => P}};
handle_info({finished, Worker, Outcome}, #{worker := Worker} = S) ->
    {noreply, S#{outcome => Outcome}};
handle_info({timeout, Timer, Worker}, #{timer := Timer, worker := Worker} = S) ->
    exit(Worker, kill),
    {noreply, S#{expired => true}};
handle_info(
    {'EXIT', Worker, Reason},
    #{worker := Worker, timer := Timer, expired := Expired, stats := Stats} = S
) ->
    _ = erlang:cancel_timer(Timer),
    Counts = record(Expired, Reason, maps:get(outcome, S, failed), Stats),
    {noreply, ready(S#{stats => Counts})};
handle_info(_, S) ->
    {noreply, S}.

start_work(Fun, #{slot := Key, timeout := Ms, stats := Stats} = S) ->
    true = ets:delete(?MODULE, Key),
    true = ets:insert(?MODULE, {status, Stats#{state => running}}),
    Owner = self(),
    Worker = spawn_link(fun() ->
        process_flag(sensitive, true),
        Outcome =
            try
                Fun()
            catch
                _:_ -> failed
            end,
        Owner ! {finished, self(), Outcome}
    end),
    Timer = erlang:start_timer(Ms, self(), Worker),
    {noreply, (maps:remove(alias, S))#{worker => Worker, timer => Timer, expired => false}}.

record(true, _, _, Stats) ->
    maps:update_with(timed_out, fun incr/1, Stats);
record(false, normal, Result, Stats) when is_map(Result) ->
    (maps:update_with(completed, fun incr/1, Stats))#{last => Result};
record(false, _, _, Stats) ->
    maps:update_with(failed, fun incr/1, Stats).

incr(N) -> N + 1.

terminate(_, #{worker := Pid}) ->
    exit(Pid, kill),
    ok;
terminate(_, _) ->
    ok.

compare(P, Id, Box, Text, K, Live, N) ->
    Start = erlang:monotonic_time(millisecond),
    ok = mailio_mcp_authz:check(P, Id, read),
    {ok, Account} = mailio_mcp_config:account(Id),
    Cap = min(N, maps:get(max_candidates, Account, N)),
    {ok, Hits, Info} = mailio_mcp_adapter:call(
        Account,
        search,
        [#{mailboxes => [Box], max_candidates => Cap}]
    ),
    false = maps:get(index_incomplete, Info, false),
    0 = maps:get(failed_mailboxes, Info, 0),
    true = length(Hits) =< Cap,
    Init = {barrel_vectordb_bm25:new(), #{}},
    {Index, Seen} = lists:foldl(
        fun(#{account := A, mailbox := B} = Hit, {Ix, Keys}) when
            A =:= Id, B =:= Box
        ->
            ok = mailio_mcp_authz:check(P, Id, read),
            Loc = mailio_mcp_view:loc(Hit),
            {ok, #{account := Id, mailbox := Box} = Doc} =
                mailio_mcp_adapter:call(Account, read_message, [Loc, #{limit => 4096}]),
            Loc = mailio_mcp_view:loc(Doc),
            Key = key(Doc),
            {barrel_vectordb_bm25:add(Ix, Key, document(Doc)), Keys#{Key => true}}
        end,
        Init,
        Hits
    ),
    Ranked = barrel_vectordb_bm25:search(Index, Text, K),
    #{
        sampled => map_size(Seen),
        sample_capped => maps:get(capped, Info, false),
        live_top => length(Live),
        bm25_top => length(Ranked),
        live_in_sample => length([X || X <- Live, is_map_key(X, Seen)]),
        overlap => length([X || {X, _} <- Ranked, lists:member(X, Live)]),
        elapsed_ms => erlang:monotonic_time(millisecond) - Start
    }.

key(H) -> crypto:hash(sha256, term_to_binary(mailio_mcp_view:loc(H))).

document(H) ->
    iolist_to_binary(lists:join(<<" ">>, document_fields(H))).

document_fields(H) ->
    Addrs = [
        field(A, F, 256)
     || List <- [from, to, cc],
        A <- lists:sublist(maps:get(List, H, []), 4),
        F <- [name, address]
    ],
    Names = [field(A, name, 256) || A <- lists:sublist(maps:get(attachments, H, []), 4)],
    [field(H, subject, 512), field(H, text, 4096) | Addrs ++ Names].

field(M, K, Max) ->
    case maps:get(K, M, undefined) of
        B when is_binary(B) ->
            Prefix = binary:part(B, 0, min(byte_size(B), Max)),
            case unicode:characters_to_binary(Prefix) of
                Good when is_binary(Good) -> Good;
                {_, Good, _} -> Good
            end;
        _ ->
            <<>>
    end.
