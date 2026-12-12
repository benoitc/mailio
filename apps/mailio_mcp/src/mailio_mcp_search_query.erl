%%% Copyright (c) 2026 Benoit Chesneau
%%% Apache License 2.0
%%%
%%% @doc Normalize mail_search filters and bind a cursor to its query and ordering.
-module(mailio_mcp_search_query).
-export([parse/1, for_account/2, cursor/4, cursor_order/2]).
-export_type([filters/0, plan/0]).

-define(DEFAULT_FIELDS, [from, subject, date, flags, attachments]).

-type filters() :: #{
    mailboxes := [binary()],
    from := binary() | undefined,
    to := binary() | undefined,
    subject := binary() | undefined,
    text := binary() | undefined,
    unread := boolean() | undefined,
    has_attachment := boolean() | undefined,
    basis := received_at | sent_at | first_seen_at,
    since := integer() | undefined,
    before := integer() | undefined,
    max_candidates := pos_integer()
}.
-type plan() :: #{
    mailboxes := [binary()],
    basis := atom(),
    max_candidates := pos_integer(),
    count_only := boolean(),
    refresh := boolean(),
    atom() => term()
}.

%% Both backends receive exactly these filters, including the account override.
-spec for_account(plan(), map()) -> filters().
for_account(Plan, Account) ->
    Filters = maps:with(
        [
            mailboxes,
            from,
            to,
            subject,
            text,
            unread,
            has_attachment,
            basis,
            since,
            before,
            max_candidates
        ],
        Plan
    ),
    Filters#{max_candidates := maps:get(max_candidates, Account, maps:get(max_candidates, Plan))}.

-spec parse(map()) -> {ok, plan()} | {error, term()}.
parse(Args) ->
    Tz = maps:get(<<"time_zone">>, Args, undefined),
    maybe
        {ok, Basis} ?= basis(maps:get(<<"time_basis">>, Args, <<"received_at">>)),
        {ok, Since, Before} ?= window(Args, Tz),
        {ok, Fields} ?= fields(maps:get(<<"fields">>, Args, undefined)),
        {ok, #{
            mailboxes => mailboxes(maps:get(<<"mailbox">>, Args, undefined)),
            from => str(maps:get(<<"from">>, Args, undefined)),
            to => str(maps:get(<<"to">>, Args, undefined)),
            subject => str(maps:get(<<"subject">>, Args, undefined)),
            text => str(maps:get(<<"text">>, Args, undefined)),
            unread => maps:get(<<"unread">>, Args, undefined),
            has_attachment => maps:get(<<"has_attachment">>, Args, undefined),
            basis => Basis,
            since => Since,
            before => Before,
            limit => maps:get(<<"limit">>, Args, undefined),
            fields => Fields,
            count_only => maps:get(<<"count_only">>, Args, false) =:= true,
            excerpt => maps:get(<<"excerpt">>, Args, false) =:= true orelse
                lists:member(excerpt, Fields),
            group_copies => maps:get(<<"group_copies">>, Args, true) =/= false,
            refresh => maps:get(<<"refresh">>, Args, false) =:= true,
            max_candidates => mailio_mcp_config:limit(max_candidates, 200)
        }}
    end.

str(undefined) -> undefined;
str(<<>>) -> undefined;
str(B) when is_binary(B) -> B;
str(_) -> undefined.

mailboxes(undefined) -> [<<"INBOX">>];
mailboxes(B) when is_binary(B) -> [B];
mailboxes(L) when is_list(L), L =/= [] -> lists:usort(L);
mailboxes(_) -> [<<"INBOX">>].

basis(<<"received_at">>) -> {ok, received_at};
basis(<<"sent_at">>) -> {ok, sent_at};
basis(<<"first_seen_at">>) -> {ok, first_seen_at};
basis(_) -> {error, {bad_argument, <<"time_basis (received_at, sent_at or first_seen_at)">>}}.

window(Args, Tz) ->
    case maps:get(<<"on">>, Args, undefined) of
        undefined ->
            maybe
                {ok, S} ?= bound(maps:get(<<"since">>, Args, undefined), Tz),
                {ok, B} ?= bound(maps:get(<<"before">>, Args, undefined), Tz),
                {ok, S, B}
            end;
        _ when is_map_key(<<"since">>, Args); is_map_key(<<"before">>, Args) ->
            {error, {bad_argument, <<"use on alone or use since and before">>}};
        _ when Tz =:= undefined ->
            {error, time_zone_required};
        Day ->
            case mailio_mcp_time:day_window(Day, Tz) of
                {ok, S, E} -> {ok, S, E};
                {error, _} = Er -> Er
            end
    end.

bound(undefined, _) ->
    {ok, undefined};
bound(V, Tz) ->
    case mailio_mcp_time:parse_bound(V, Tz) of
        {ok, T, _} -> {ok, T};
        {error, _} = E -> E
    end.

fields(undefined) ->
    {ok, ?DEFAULT_FIELDS};
fields(L) when is_list(L) ->
    Known = #{
        <<"from">> => from,
        <<"to">> => to,
        <<"subject">> => subject,
        <<"date">> => date,
        <<"flags">> => flags,
        <<"attachments">> => attachments,
        <<"size">> => size,
        <<"excerpt">> => excerpt,
        <<"copies">> => copies
    },
    case [maps:find(F, Known) || F <- L] of
        Fs when Fs =/= [] ->
            case
                lists:all(
                    fun
                        ({ok, _}) -> true;
                        (_) -> false
                    end,
                    Fs
                )
            of
                true ->
                    {ok, [F || {ok, F} <- Fs]};
                false ->
                    {error,
                        {bad_argument,
                            <<"fields (from,to,subject,date,flags,attachments,size,excerpt,copies)">>}}
            end;
        _ ->
            {ok, ?DEFAULT_FIELDS}
    end;
fields(_) ->
    {error, {bad_argument, <<"fields">>}}.

%% Maps can serialize their atom keys in VM-specific order. Sort the pairs
%% and fix the external term format so a restart preserves the query digest.
cursor(Principal, Accounts, Q, Args) ->
    Canon = maps:without([limit, fields, count_only, excerpt, refresh], Q),
    Scope = lists:sort(Accounts),
    Hash = digest(term_to_binary({Scope, lists:sort(maps:to_list(Canon))}, [{minor_version, 2}])),
    case maps:get(<<"cursor">>, Args, undefined) of
        undefined ->
            {ok, Hash, undefined};
        Token ->
            case mailio_mcp_handle:decode(cursor, Principal, Token) of
                {ok, #{<<"q">> := Hash, <<"k">> := K}} when is_list(K) ->
                    {ok, Hash, list_to_tuple(K)};
                {ok, #{<<"q">> := Old, <<"k">> := K}} when is_list(K) ->
                    %% Accept the previous format wherever its original hash still verifies.
                    case digest(term_to_binary({Scope, Canon})) of
                        Old -> {ok, Hash, list_to_tuple(K)};
                        _ -> {error, cursor_query_mismatch}
                    end;
                {ok, _} ->
                    {error, cursor_query_mismatch};
                {error, _} ->
                    {error, invalid_cursor}
            end
    end.

digest(Bytes) ->
    binary:encode_hex(crypto:hash(sha256, Bytes), lowercase).

cursor_order(undefined, _) -> ok;
cursor_order({Revision, _}, Revision) when is_binary(Revision) -> ok;
cursor_order(After, live) when tuple_size(After) =:= 4 -> ok;
cursor_order(_, _) -> {error, cursor_query_mismatch}.
