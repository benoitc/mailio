%%% Copyright (c) 2026 Benoit Chesneau
%%% Apache License 2.0
%%%
%%% @doc mail_search: scope check, parallel per-account search, exact time
%%% filtering, stable merge, copy grouping, cursor paging and the result
%%% budget.
-module(mailio_mcp_search).

-export([run/2]).

%% One absolute deadline, shared by every account worker of one request, so
%% the total wait does not grow with the number of accounts searched.
deadline_ms() -> mailio_mcp_config:limit(search_deadline_ms, 25000).

-spec run(binary(), map()) -> {ok, map()} | {error, term()}.
run(Principal, Args) ->
    maybe
        {ok, Accounts} ?= mailio_mcp_authz:select_accounts(Principal, Args),
        {ok, Q} ?= mailio_mcp_search_query:parse(Args),
        {ok, QHash, After} ?= mailio_mcp_search_query:cursor(Principal, Accounts, Q, Args),
        CountOnly = maps:get(count_only, Q),
        %% One absolute deadline for the whole request: account workers,
        %% fingerprint workers and excerpt fetching share it, so the total
        %% wait does not grow with the number of accounts or stages.
        Deadline = erlang:monotonic_time(millisecond) + deadline_ms(),
        Results = parallel(Principal, Accounts, Q, Deadline),
        {Hits0, Cov, Ages} = merge(Results),
        Order =
            case Ages of
                [{keyword, Revision}] -> Revision;
                _ -> live
            end,
        ok ?= mailio_mcp_search_query:cursor_order(After, Order),
        OrderQ = Q#{order => Order},
        Hits1 = [H || H <- Hits0, first_seen_ok(H, Q)],
        Sorted = lists:sort(fun(A, B) -> sort_key(A, OrderQ) =< sort_key(B, OrderQ) end, Hits1),
        Grouped =
            case {maps:get(group_copies, Q), CountOnly} of
                %% count_only never triggers provider fingerprint fetches;
                %% the count may then include copies a grouped search would
                %% have merged, so it is reported as approximate
                {true, false} -> group_copies(Principal, Sorted, Deadline);
                _ -> Sorted
            end,
        Approx =
            lists:any(fun(#{status := S}) -> S =/= complete end, Cov) orelse
                lists:any(
                    fun
                        (#{capped := C}) -> C;
                        (_) -> false
                    end,
                    Cov
                ) orelse
                (CountOnly andalso maps:get(group_copies, Q) andalso has_msgid_dupes(Grouped)),
        Count = length(Grouped),
        Env0 = #{
            <<"count">> => Count,
            <<"count_approximate">> => Approx,
            <<"accounts_searched">> => Accounts,
            <<"time_basis">> => atom_to_binary(maps:get(basis, Q))
        },
        Env1 =
            case [coverage_out(C) || C = #{status := S} <- Cov, S =/= complete] of
                [] -> Env0;
                Partial -> Env0#{<<"coverage">> => Partial}
            end,
        Env2 = Env1#{<<"freshness">> => freshness(Ages)},
        case CountOnly of
            true ->
                {ok, Env2};
            false ->
                Rest = skip_to(Grouped, After, OrderQ),
                Limit = mailio_mcp_budget:page_size(maps:get(limit, Q)),
                {Page, Remaining} = take(Rest, Limit),
                Page2 =
                    case maps:get(excerpt, Q) of
                        true -> with_excerpts(Principal, Page, Q, Deadline);
                        false -> Page
                    end,
                Basis = maps:get(basis, Q),
                Fields =
                    case maps:get(excerpt, Q) of
                        true -> [excerpt | maps:get(fields, Q)];
                        false -> maps:get(fields, Q)
                    end,
                Out = [mailio_mcp_view:hit_out(Principal, H, Fields, Basis) || H <- Page2],
                Keys = maps:from_list([
                    {maps:get(<<"handle">>, O), tuple_to_list(sort_key(H, OrderQ))}
                 || {O, H} <- lists:zip(Out, Page2)
                ]),
                KeyOf = fun(OutHit) -> maps:get(maps:get(<<"handle">>, OutHit), Keys) end,
                CursorFun = fun(OutHit) ->
                    mailio_mcp_handle:encode(
                        cursor,
                        Principal,
                        #{<<"q">> => QHash, <<"k">> => KeyOf(OutHit)}
                    )
                end,
                Reply = mailio_mcp_budget:fit(Env2, Out, CursorFun, Remaining =/= []),
                mailio_mcp_shadow:offer(Principal, Q, After, Cov, Ages, Sorted, Limit),
                {ok, Reply}
        end
    end.

%%====================================================================
%% Per-account search
%%====================================================================

parallel(Principal, Accounts, Q, Deadline) ->
    Self = self(),
    Single = length(Accounts) =:= 1,
    Workers = [
        begin
            Ref = make_ref(),
            {Pid, MRef} = spawn_monitor(fun() ->
                Self ! {Ref, account_search(Principal, Id, Q, Single, Deadline)}
            end),
            {Id, Ref, Pid, MRef}
        end
     || Id <- Accounts
    ],
    [collect(W, Deadline) || W <- Workers].

%% @doc Milliseconds left until the absolute deadline, 0 when it has passed.
left_ms(Deadline) -> max(0, Deadline - erlang:monotonic_time(millisecond)).

collect({Id, Ref, Pid, MRef}, Deadline) ->
    receive
        {Ref, R} ->
            erlang:demonitor(MRef, [flush]),
            {Id, R};
        {'DOWN', MRef, process, Pid, Reason} ->
            {Id, {error, {unavailable, Reason}}}
    after left_ms(Deadline) ->
        cut_worker({Ref, Pid, MRef}, Deadline),
        {Id, {error, {unavailable, <<"timeout">>}}}
    end.

%% @doc Kill a worker that ran past the deadline and clean up so that no
%% message of this request is left in the caller's mailbox. Killing is
%% asynchronous, so the monitor is only deactivated by a plain demonitor:
%% a reply the worker managed to send would then arrive after the drain.
%% Observe the exact worker's termination first (its 'DOWN'), which orders
%% every message it sent before our mailbox, then drain its tagged reply.
cut_worker({Ref, Pid, MRef}, _Deadline) ->
    exit(Pid, kill),
    receive
        {'DOWN', MRef, process, Pid, _} -> ok
    after 5000 ->
        %% unreachable for a killed local process; keep the mailbox safe anyway
        erlang:demonitor(MRef, [flush])
    end,
    receive
        {Ref, _} -> ok
    after 0 -> ok
    end.

%% @doc Run Fun in a monitored worker and wait for its tagged reply until
%% the absolute deadline. {ok, Result} on success, cut when out of budget,
%% {error, Reason} when the worker died.
call_worker(Fun, Deadline) ->
    Ref = make_ref(),
    Self = self(),
    {Pid, MRef} = spawn_monitor(fun() -> Self ! {Ref, Fun()} end),
    receive
        {Ref, Result} ->
            erlang:demonitor(MRef, [flush]),
            {ok, Result};
        {'DOWN', MRef, process, Pid, Reason} ->
            {error, Reason}
    after left_ms(Deadline) ->
        cut_worker({Ref, Pid, MRef}, Deadline),
        cut
    end.

account_search(Principal, Id, Plan, Single, Deadline) ->
    maybe
        ok ?= mailio_mcp_authz:check(Principal, Id, read),
        {ok, Account} ?= mailio_mcp_config:account(Id),
        Filters = mailio_mcp_search_query:for_account(Plan, Account),
        Options = #{
            principal => Principal,
            deadline => Deadline,
            refresh => maps:get(refresh, Plan),
            count_only => maps:get(count_only, Plan)
        },
        {ok, Hits, Info, Source} ?=
            mailio_mcp_search_backend:run(Account, Filters, Options, Single),
        {ok, decorate(Hits), Info, Source}
    else
        error -> {error, unknown_account};
        {error, _} = E -> E
    end.

%% Record each occurrence once (restart and retry safe) and attach its
%% first_seen_at.
decorate(Hits) ->
    [
        begin
            {_, First} = mailio_mcp_store:observe(occ_key(H), #{}),
            H#{first_seen_at => First}
        end
     || H <- Hits
    ].

occ_key(#{account := A, mailbox := M, uv := V, uid := U}) -> {imap, A, M, V, U};
occ_key(#{account := A, mailbox := M, uidl := L}) -> {pop3, A, M, L}.

merge(Results) ->
    lists:foldl(
        fun
            ({Id, {ok, Hits, Info, Age}}, {HA, CA, AA}) ->
                Status =
                    case
                        maps:get(capped, Info, false) orelse maps:get(failed_mailboxes, Info, 0) > 0 orelse
                            maps:get(index_incomplete, Info, false)
                    of
                        true -> partial;
                        false -> complete
                    end,
                Cov = #{
                    account => Id,
                    status => Status,
                    capped => maps:get(capped, Info, false),
                    reason => cov_reason(Info)
                },
                {HA ++ Hits, [Cov | CA], [Age | AA]};
            ({Id, {error, R}}, {HA, CA, AA}) ->
                Status =
                    case R of
                        {basis_unavailable, _, _} -> unsupported;
                        {unsupported_filter, _, _} -> unsupported;
                        _ -> offline
                    end,
                Cov = #{
                    account => Id,
                    status => Status,
                    capped => false,
                    reason => mailio_mcp_view:error_text(norm_error(R))
                },
                {HA, [Cov | CA], AA}
        end,
        {[], [], []},
        Results
    ).

norm_error({unavailable, _} = U) -> U;
norm_error(R) -> R.

cov_reason(#{capped := true}) ->
    <<"More matches exist than were examined. Narrow the time range or filters for complete results.">>;
cov_reason(#{failed_mailboxes := N}) when N > 0 -> <<"Some mailboxes could not be searched.">>;
cov_reason(#{index_incomplete := true}) ->
    <<"The local index is still being built; results may be missing.">>;
cov_reason(_) ->
    undefined.

coverage_out(#{account := A, status := S, reason := R}) ->
    Base = #{<<"account">> => A, <<"status">> => atom_to_binary(S)},
    case R of
        undefined -> Base;
        _ -> Base#{<<"note">> => R}
    end.

freshness([]) ->
    #{<<"source">> => <<"none">>};
freshness([{keyword, _}]) ->
    #{<<"source">> => <<"keyword_index">>};
freshness(Sources) ->
    Cached = [A || {cache, A} <- Sources],
    case {Cached, length(Cached) =:= length(Sources)} of
        {[], _} ->
            #{<<"source">> => <<"server">>};
        {_, All} ->
            #{
                <<"source">> =>
                    case All of
                        true -> <<"cache">>;
                        false -> <<"mixed">>
                    end,
                <<"age_s">> => lists:max(Cached),
                <<"note">> => <<"Pass refresh=true to re-query the server.">>
            }
    end.

first_seen_ok(Hit, #{basis := first_seen_at, since := S, before := B}) ->
    T = maps:get(first_seen_at, Hit),
    (S =:= undefined orelse T >= S) andalso (B =:= undefined orelse T < B);
first_seen_ok(_, _) ->
    true.

%% Whether two hits share a Message-ID, the hint copy grouping uses.
has_msgid_dupes(Hits) ->
    lists:any(
        fun(N) -> N > 1 end,
        maps:values(
            lists:foldl(
                fun(H, M) ->
                    case maps:get(msgid, H, undefined) of
                        undefined -> M;
                        Id -> maps:update_with(Id, fun(C) -> C + 1 end, 1, M)
                    end
                end,
                #{},
                Hits
            )
        )
    ).

%%====================================================================
%% Ordering, paging
%%====================================================================

sort_key(#{keyword_rank := Rank}, #{order := Revision}) when is_binary(Revision) ->
    {Revision, Rank};
sort_key(H, #{basis := Basis}) ->
    T =
        case mailio_mcp_view:basis_value(Basis, H) of
            undefined -> maps:get(received_at, H, maps:get(sent_at, H, 0));
            V -> V
        end,
    T2 =
        case T of
            undefined -> 0;
            _ -> T
        end,
    {-T2, maps:get(account, H), maps:get(mailbox, H), id_of(H)}.

id_of(#{uid := U}) -> U;
id_of(#{uidl := L}) -> L.

skip_to(Hits, undefined, _) -> Hits;
skip_to(Hits, After, Q) -> [H || H <- Hits, tuple_to_list(sort_key(H, Q)) > tuple_to_list(After)].

take(L, N) when length(L) =< N -> {L, []};
take(L, N) -> lists:split(N, L).

with_excerpts(_Principal, Page, _Q, _Deadline) when Page =:= [] ->
    Page;
with_excerpts(Principal, Page, Q, Deadline) ->
    Query =
        case maps:get(text, Q, undefined) of
            undefined -> maps:get(subject, Q, undefined);
            T -> T
        end,
    ByAcc = lists:foldl(
        fun(H, M) -> maps:update_with(maps:get(account, H), fun(L) -> [H | L] end, [H], M) end,
        #{},
        Page
    ),
    %% Each account's excerpt fetch runs in its own worker bounded by the
    %% same absolute deadline as the rest of the request: a fetch that
    %% started with budget left can no longer hold the search open past
    %% it. When the budget is gone the remaining hits keep their prefix
    %% excerpts; excerpts are optional enrichment.
    Ex =
        lists:foldl(
            fun(Id, Acc) ->
                case left_ms(Deadline) of
                    0 ->
                        Acc;
                    _ ->
                        Hs = lists:reverse(maps:get(Id, ByAcc)),
                        case
                            call_worker(
                                fun() -> excerpt_call(Principal, Id, Hs, Query) end, Deadline
                            )
                        of
                            {ok, Map} ->
                                maps:merge(
                                    Acc,
                                    maps:from_list([{{Id, K}, V} || {K, V} <- maps:to_list(Map)])
                                );
                            _ ->
                                Acc
                        end
                end
            end,
            #{},
            lists:sort(maps:keys(ByAcc))
        ),
    [
        case maps:find({maps:get(account, H), excerpt_key(H)}, Ex) of
            {ok, Text} -> H#{excerpt => Text};
            error -> H
        end
     || H <- Page
    ].

excerpt_call(Principal, Id, Hits, Query) ->
    maybe
        ok ?= mailio_mcp_authz:check(Principal, Id, read),
        {ok, Account} ?= mailio_mcp_config:account(Id),
        Snippets =
            case Hits of
                [#{keyword_scope := _} | _] -> mailio_mcp_keyword:excerpts(Account, Hits, Query);
                _ -> mailio_mcp_adapter:call(Account, excerpts, [Hits, Query])
            end,
        ok ?= mailio_mcp_authz:check(Principal, Id, read),
        {ok, Account} ?= mailio_mcp_config:account(Id),
        Snippets
    else
        _ -> #{}
    end.

excerpt_key(#{mailbox := M, uv := V, uid := U}) -> {M, V, U};
excerpt_key(#{mailbox := M, uidl := L}) -> {M, L}.

%%====================================================================
%% Copy grouping
%%====================================================================

%% Copies are grouped only when a content fingerprint confirms they are the
%% same message. Message-ID is used to pick candidates and nothing else.
group_copies(Principal, Sorted, Deadline) ->
    ByMsgid = lists:foldl(
        fun(H, M) ->
            case maps:get(msgid, H, undefined) of
                undefined -> M;
                Id -> maps:update_with(Id, fun(L) -> [H | L] end, [H], M)
            end
        end,
        #{},
        Sorted
    ),
    Cands = [lists:reverse(L) || L <- maps:values(ByMsgid), length(L) > 1],
    case Cands of
        [] ->
            Sorted;
        _ ->
            Fp = fingerprints(lists:append(Cands), Deadline),
            Merged = lists:foldl(
                fun(Group, Acc) -> merge_group(Principal, Group, Fp, Acc) end, #{}, Cands
            ),
            Drop = maps:from_list([
                {occ_key(H), true}
             || {_, #{dropped := Ds}} <- maps:to_list(Merged), H <- Ds
            ]),
            [
                case maps:find(occ_key(H), Merged) of
                    {ok, #{copies := C}} -> H#{copies => C};
                    error -> H
                end
             || H <- Sorted, not maps:is_key(occ_key(H), Drop)
            ]
    end.

merge_group(Principal, Group, Fp, Acc) ->
    Verified = [{H, maps:get(occ_key(H), Fp, undefined)} || H <- Group],
    ByPrint = lists:foldl(
        fun
            ({_, undefined}, M) -> M;
            ({H, Print}, M) -> maps:update_with(Print, fun(L) -> [H | L] end, [H], M)
        end,
        #{},
        Verified
    ),
    lists:foldl(
        fun(Hs0, A) ->
            case lists:reverse(Hs0) of
                [Leader | Others] when Others =/= [] ->
                    Copies = [copy_out(Principal, O) || O <- lists:sublist(Others, 5)],
                    A#{occ_key(Leader) => #{copies => Copies, dropped => Others}};
                _ ->
                    A
            end
        end,
        Acc,
        maps:values(ByPrint)
    ).

copy_out(Principal, H) ->
    #{
        <<"account">> => maps:get(account, H),
        <<"mailbox">> => maps:get(mailbox, H),
        <<"handle">> => mailio_mcp_view:handle(Principal, H),
        <<"unread">> => maps:get(unread, H, false)
    }.

fingerprints(Hits, Deadline) ->
    Self = self(),
    %% A worker is only launched while the request still has budget: once
    %% the deadline has passed, no new fingerprint work starts, because a
    %% spawned worker could only be killed again. Candidates left over stay
    %% ungrouped; merging needs a confirmed fingerprint.
    Workers = launch_fingerprint_workers(Hits, Deadline, Self, []),
    maps:from_list(
        lists:filtermap(
            fun({Key, Ref, Pid, MRef}) ->
                receive
                    {Ref, {ok, Print}} ->
                        erlang:demonitor(MRef, [flush]),
                        {true, {Key, Print}};
                    {Ref, _} ->
                        erlang:demonitor(MRef, [flush]),
                        false;
                    {'DOWN', MRef, process, Pid, _} ->
                        false
                after left_ms(Deadline) ->
                    cut_worker({Ref, Pid, MRef}, Deadline),
                    false
                end
            end,
            Workers
        )
    ).

launch_fingerprint_workers([], _Deadline, _Self, Acc) ->
    lists:reverse(Acc);
launch_fingerprint_workers([H | Rest], Deadline, Self, Acc) ->
    case left_ms(Deadline) of
        0 ->
            %% out of budget: no further launch, keep what is running
            lists:reverse(Acc);
        _ ->
            Ref = make_ref(),
            {Pid, MRef} = spawn_monitor(fun() -> Self ! {Ref, one_fingerprint(H)} end),
            launch_fingerprint_workers(Rest, Deadline, Self, [{occ_key(H), Ref, Pid, MRef} | Acc])
    end.

one_fingerprint(H) ->
    Id = maps:get(account, H),
    CKey = {fp, occ_key(H)},
    case mailio_mcp_cache:get(Id, CKey) of
        {ok, P, _} ->
            {ok, P};
        miss ->
            {ok, Account} = mailio_mcp_config:account(Id),
            case
                mailio_mcp_adapter:call(
                    Account,
                    fingerprint,
                    [mailio_mcp_view:loc(H), mailio_mcp_config:limit(max_fingerprint, 1048576)]
                )
            of
                {ok, P} ->
                    mailio_mcp_cache:put(Id, CKey, P),
                    {ok, P};
                E ->
                    E
            end
    end.
