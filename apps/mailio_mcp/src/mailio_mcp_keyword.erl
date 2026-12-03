%%% Copyright (c) 2026 Benoit Chesneau
%%% Apache License 2.0
%%%
%%% @doc An opt-in keyword index for one IMAP mailbox. A snapshot contains
%%% BM25 term frequencies and UIDs. Inventory equality is checked on use.
-module(mailio_mcp_keyword).
-export([lookup/4, backfill/5]).

-define(MAX_FILE, 33554432).

lookup(
    P,
    #{id := Id, incoming := #{protocol := imap}} = Account,
    #{mailboxes := [Box], text := T} = Q,
    CountOnly
) when
    is_binary(T), byte_size(T) > 0, byte_size(T) =< 512
->
    Filters = [since, before, has_attachment],
    case
        {
            configured_limit(Id, Box),
            lists:all(fun(K) -> maps:get(K, Q, undefined) =:= undefined end, Filters)
        }
    of
        {Max, true} when is_integer(Max) ->
            %% Other callers go live while a request loads and scores the snapshot.
            Lock = {{?MODULE, node()}, self()},
            try
                global:trans(
                    Lock, fun() -> serve(P, Account, Box, Q, Max, CountOnly) end, [node()], 0
                )
            of
                aborted -> fallback;
                Reply -> Reply
            catch
                _:_ -> fallback
            end;
        _ ->
            live
    end;
lookup(_, _, _, _) ->
    live.

configured_limit(Id, Box) ->
    try
        ets:lookup_element(mailio_mcp_shadow, {keyword, Id, Box}, 2)
    catch
        error:badarg -> disabled
    end.

serve(P, #{id := Id} = Account, Box, Q, Max, CountOnly) ->
    Scope = scope(Account, Box),
    case load(Scope) of
        {ok, UV, Uids, Index} when length(Uids) =< Max ->
            Limit = min(Max, maps:get(max_candidates, Q)),
            Scored = barrel_vectordb_bm25:search(Index, maps:get(text, Q), Max),
            Ranked = lists:sort([{-Score, binary_to_integer(K)} || {K, Score} <- Scored]),
            Ids = [Uid || {_, Uid} <- Ranked],
            Filters = maps:filter(
                fun(_, V) -> V =/= undefined end, maps:with([from, to, subject, unread], Q)
            ),
            case mailio_mcp_imap:keyword_hits(Account, Box, UV, Uids, Ids, Filters, Limit) of
                {ok, Hits, Eligible} ->
                    ok = mailio_mcp_authz:check(P, Id, read),
                    {ok, Account} = mailio_mcp_config:account(Id),
                    State =
                        case map_size(Filters) of
                            0 -> {Scope, UV, Uids};
                            _ -> {Scope, UV, Uids, Eligible}
                        end,
                    Revision = binary:encode_hex(
                        crypto:hash(sha256, term_to_binary(State)), lowercase
                    ),
                    Ordered = [H#{keyword_rank => N} || {N, H} <- lists:enumerate(Hits)],
                    {ok, Ordered, #{capped => length(Eligible) > Limit, candidates => length(Hits)},
                        Revision};
                {error, unavailable_filter} ->
                    fallback;
                _ ->
                    schedule(P, Id, Box, CountOnly)
            end;
        _ ->
            schedule(P, Id, Box, CountOnly)
    end.

%% Count-only requests can use a ready index without initiating body fetches.
schedule(_, _, _, true) ->
    fallback;
schedule(P, Id, Box, false) ->
    ok = mailio_mcp_shadow:request_build(P, Id, Box),
    fallback.

backfill(P, Id, Box, Max, Batch) ->
    ok = mailio_mcp_authz:check(P, Id, read),
    {ok, #{incoming := #{protocol := imap}} = Account} = mailio_mcp_config:account(Id),
    Scope = scope(Account, Box),
    {ok, UV, All} = mailio_mcp_imap:keyword_inventory(Account, Box, Max),
    {Held, Index} =
        case load(Scope) of
            {ok, UV, Known, Old} -> {Known, Old};
            _ -> {[], barrel_vectordb_bm25:new()}
        end,
    Keep = ordsets:intersection(Held, All),
    Clean = lists:foldl(
        fun(U, I) -> barrel_vectordb_bm25:remove(I, integer_to_binary(U)) end,
        Index,
        ordsets:subtract(Held, All)
    ),
    Missing = ordsets:subtract(All, Keep),
    %% Saving each batch makes a killed worker resumable. An incomplete
    %% checkpoint cannot serve because its UID inventory differs.
    Batches = batches(Missing, Batch, length(Missing)),
    Fetch = fun(Uid, I) ->
        ok = mailio_mcp_authz:check(P, Id, read),
        {ok, Account} = mailio_mcp_config:account(Id),
        Loc = #{mailbox => Box, uv => UV, uid => Uid},
        {ok, Doc} = mailio_mcp_imap:read_message(Account, Loc, #{
            limit => 4096, strict_index => true
        }),
        Loc = mailio_mcp_view:loc(Doc),
        barrel_vectordb_bm25:add(I, integer_to_binary(Uid), mailio_mcp_shadow:document(Doc))
    end,
    Write = fun(Us, {Ks, I}) ->
        Ix = lists:foldl(Fetch, I, Us),
        Keys = ordsets:union(Ks, Us),
        ok = save(Scope, UV, Keys, Ix),
        {Keys, Ix}
    end,
    case Batches of
        [] ->
            ok = save(Scope, UV, Keep, Clean);
        _ ->
            _ = lists:foldl(Write, {Keep, Clean}, Batches),
            ok
    end,
    #{indexed => length(All), fetched => length(Missing)}.

batches([], _, 0) ->
    [];
batches(Uids, N, Left) ->
    Count = min(N, Left),
    {Head, Tail} = lists:split(Count, Uids),
    [Head | batches(Tail, N, Left - Count)].

%% Bind a snapshot to the server and login as well as the configured account.
scope(#{id := Id, incoming := In, auth := #{user := User}}, Box) ->
    crypto:hash(sha256, term_to_binary({1, Id, In, User, Box})).

path() -> filename:join([mailio_mcp_config:data_dir(), "imap-keyword", "index.v1"]).

load(Scope) ->
    %% Ensure BM25's schema atoms are loaded before safe term decoding on a cold VM.
    _ = barrel_vectordb_bm25:new(),
    case file:open(path(), [read, raw, binary]) of
        {ok, F} ->
            try
                {ok, Size} = file:position(F, eof),
                true = Size >= 36 andalso Size =< ?MAX_FILE,
                {ok, 0} = file:position(F, bof),
                {ok, <<"MKI1", Hash:32/binary, Bin/binary>>} = file:read(F, Size),
                Hash = crypto:hash(sha256, Bin),
                %% An uncompressed external tuple, as emitted by save/4.
                <<131, 104, 4, _/binary>> = Bin,
                {Scope, UV, Uids, Index} = binary_to_term(Bin, [safe]),
                {ok, UV, Uids, Index}
            catch
                _:_ -> missing
            after
                ok = file:close(F)
            end;
        _ ->
            missing
    end.

save(Scope, UV, Keys, Index) ->
    File = path(),
    ok = filelib:ensure_dir(File),
    ok = file:change_mode(filename:dirname(File), 8#700),
    Bin = term_to_binary({Scope, UV, Keys, Index}),
    true = byte_size(Bin) + 36 =< ?MAX_FILE,
    Tmp = File ++ ".tmp",
    ok = file:write_file(Tmp, [<<"MKI1">>, crypto:hash(sha256, Bin), Bin], [raw, binary, sync]),
    ok = file:change_mode(Tmp, 8#600),
    ok = file:rename(Tmp, File).
