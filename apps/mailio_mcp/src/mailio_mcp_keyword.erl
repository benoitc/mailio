%%% Copyright (c) 2026 Benoit Chesneau
%%% Apache License 2.0
%%%
%%% @doc An opt-in keyword index for one IMAP mailbox. A snapshot contains
%%% BM25 term frequencies, dates and attachment counts. Inventory equality is checked on use.
-module(mailio_mcp_keyword).
-behaviour(mailio_mcp_search_backend).
-export([search/3, lookup/4, backfill/5, backfill/6, excerpts/3]).

-define(MAX_FILE, 33554432).

search(Account, Filters, #{principal := P, count_only := CountOnly}) ->
    case lookup(P, Account, Filters, CountOnly) of
        {ok, Hits, Info, Revision} -> {ok, Hits, Info, {keyword, Revision}};
        live -> {use_live, default};
        fallback -> {use_live, refresh}
    end.

lookup(
    P,
    #{id := Id, incoming := #{protocol := imap}} = Account,
    #{mailboxes := [Box], text := T} = Q,
    CountOnly
) when
    is_binary(T), byte_size(T) > 0, byte_size(T) =< 512
->
    case configured_limit(Id, Box) of
        Max when is_integer(Max) ->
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
        {ok, UV, Metadata, Index} when map_size(Metadata) =< Max ->
            Uids = lists:sort(maps:keys(Metadata)),
            Limit = min(Max, maps:get(max_candidates, Q)),
            Scored = barrel_vectordb_bm25:search(Index, maps:get(text, Q), Max),
            Ranked = lists:sort([{-Score, binary_to_integer(K)} || {K, Score} <- Scored]),
            Ids = [
                Uid
             || {_, Uid} <- Ranked, mailio_mcp_imap:local_match(maps:get(Uid, Metadata), Q)
            ],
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
                    Ordered = [
                        H#{keyword_rank => N, keyword_scope => Scope}
                     || {N, H} <- lists:enumerate(Hits)
                    ],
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

%% Enrich only the returned page. Use BM25's own query tokens, including the
%% pieces of invoice numbers and addresses. Its tokens are ASCII alphanumeric.
excerpts(Account, Hits, Query) when is_binary(Query), byte_size(Query) =< 512 ->
    Terms = maps:keys(barrel_vectordb_bm25:encode(barrel_vectordb_bm25:new(), Query)),
    case Terms of
        [] ->
            #{};
        _ ->
            {ok, Pattern} = re:compile(
                [<<"(?<![a-zA-Z0-9])(?:">>, lists:join(<<"|">>, Terms), <<")(?![a-zA-Z0-9])">>],
                [caseless, unicode]
            ),
            lists:foldl(fun(H, Acc) -> snippet(Account, H, Pattern, Acc) end, #{}, Hits)
    end.

snippet(Account, #{keyword_scope := Scope, mailbox := Box, uid := Uid, uv := UV} = H, Pattern, Acc) ->
    case scope(Account, Box) =:= Scope of
        false ->
            Acc;
        true ->
            Text =
                case match_fields(mailio_mcp_shadow:document_fields(H), Pattern) of
                    undefined ->
                        case
                            mailio_mcp_imap:read_message(Account, mailio_mcp_view:loc(H), #{
                                limit => 4096, strict_index => true
                            })
                        of
                            {ok, #{text := Body}} -> match_fields([Body], Pattern);
                            _ -> undefined
                        end;
                    Header ->
                        Header
                end,
            case Text of
                undefined -> Acc;
                _ -> Acc#{{Box, UV, Uid} => Text}
            end
    end.

match_fields([], _) ->
    undefined;
match_fields([Field | Rest], Pattern) ->
    Text = re:replace(Field, <<"\\s+">>, <<" ">>, [global, {return, binary}]),
    case re:run(Text, Pattern, [{capture, first, index}]) of
        {match, [{Pos, _}]} -> mailio_mcp_imap:center_excerpt_at(Text, Pos);
        nomatch -> match_fields(Rest, Pattern)
    end.

%% Count-only requests can use a ready index without initiating body fetches.
schedule(_, _, _, true) ->
    fallback;
schedule(P, Id, Box, false) ->
    ok = mailio_mcp_shadow:request_build(P, Id, Box),
    fallback.

backfill(P, Id, Box, Max, Batch) ->
    backfill(P, Id, Box, Max, Batch, refresh).

backfill(P, Id, Box, Max, Batch, Mode) ->
    ok = mailio_mcp_authz:check(P, Id, read),
    {ok, #{incoming := #{protocol := imap}} = Account} = mailio_mcp_config:account(Id),
    Scope = scope(Account, Box),
    {ok, UV, All} = mailio_mcp_imap:keyword_inventory(Account, Box, Max),
    %% An empty staged generation records the rebuild even if the first
    %% body fails. A later refresh resumes it without replacing the active file.
    {Metadata, Index, Source} =
        case Mode of
            rebuild ->
                ok = check_access(P, Account),
                Fresh = barrel_vectordb_bm25:new(),
                ok = save(Scope, UV, #{}, Fresh),
                {#{}, Fresh, staged};
            refresh ->
                resume(Scope, UV)
        end,
    Held = lists:sort(maps:keys(Metadata)),
    Keep = maps:with(All, Metadata),
    Clean = lists:foldl(
        fun(U, I) -> barrel_vectordb_bm25:remove(I, integer_to_binary(U)) end,
        Index,
        ordsets:subtract(Held, All)
    ),
    Missing = ordsets:subtract(All, Held),
    %% Only the background worker reads staged batches. Searches keep using
    %% the published file, subject to the live inventory check.
    Batches = batches(Missing, Batch, length(Missing)),
    Fetch = fun(Read, Uid, {Docs, I}) ->
        ok = check_access(P, Account),
        Loc = #{mailbox => Box, uv => UV, uid => Uid},
        {ok, Doc} = Read(Uid),
        Loc = mailio_mcp_view:loc(Doc),
        {_, First} = mailio_mcp_store:observe({imap, Id, Box, UV, Uid}, #{}),
        Fields = maps:with([received_at, sent_at, attachment_count], Doc),
        Updated = barrel_vectordb_bm25:add(
            I, integer_to_binary(Uid), mailio_mcp_shadow:document(Doc)
        ),
        {Docs#{Uid => Fields#{first_seen_at => First}}, Updated}
    end,
    Write = fun(Us, Acc) ->
        ok = check_access(P, Account),
        {ok, {Docs, Ix}} = mailio_mcp_imap:with_keyword_reader(Account, Box, UV, fun(Read) ->
            {ok, lists:foldl(fun(Uid, A) -> Fetch(Read, Uid, A) end, Acc, Us)}
        end),
        ok = check_access(P, Account),
        ok = save(Scope, UV, Docs, Ix),
        {Docs, Ix}
    end,
    case Source =:= published andalso Held =:= All of
        true ->
            ok;
        _ ->
            _ =
                case Batches of
                    [] ->
                        ok = check_access(P, Account),
                        ok = save(Scope, UV, Keep, Clean);
                    _ ->
                        lists:foldl(Write, {Keep, Clean}, Batches)
                end,
            ok = check_access(P, Account),
            {ok, UV, All} = mailio_mcp_imap:keyword_inventory(Account, Box, Max),
            ok = check_access(P, Account),
            ok = file:rename(pending(), path())
    end,
    #{indexed => length(All), fetched => length(Missing), removed => length(Held) - map_size(Keep)}.

check_access(P, #{id := Id} = Account) ->
    ok = mailio_mcp_authz:check(P, Id, read),
    {ok, Account} = mailio_mcp_config:account(Id),
    ok.

resume(Scope, UV) ->
    case load(Scope, pending()) of
        {ok, UV, Docs, Index} ->
            {Docs, Index, staged};
        _ ->
            case load(Scope) of
                {ok, UV, Docs, Index} -> {Docs, Index, published};
                _ -> {#{}, barrel_vectordb_bm25:new(), empty}
            end
    end.

batches([], _, 0) ->
    [];
batches(Uids, N, Left) ->
    Count = min(N, Left),
    {Head, Tail} = lists:split(Count, Uids),
    [Head | batches(Tail, N, Left - Count)].

%% Bind a snapshot to the server and login as well as the configured account.
scope(#{id := Id, incoming := In, auth := #{user := User}}, Box) ->
    crypto:hash(sha256, term_to_binary({1, Id, In, User, Box})).

%% Keep the filename stable across upgrades. The header identifies the format.
path() -> filename:join([mailio_mcp_config:data_dir(), "imap-keyword", "index.v1"]).

pending() -> path() ++ ".pending".

load(Scope) -> load(Scope, path()).

load(Scope, File) ->
    %% Ensure BM25's schema atoms are loaded before safe term decoding on a cold VM.
    _ = barrel_vectordb_bm25:new(),
    case file:open(File, [read, raw, binary]) of
        {ok, F} ->
            try
                {ok, Size} = file:position(F, eof),
                true = Size >= 36 andalso Size =< ?MAX_FILE,
                {ok, 0} = file:position(F, bof),
                {ok, <<"MKI2", Hash:32/binary, Bin/binary>>} = file:read(F, Size),
                Hash = crypto:hash(sha256, Bin),
                %% An uncompressed external tuple, as emitted by save/4.
                <<131, 104, 4, _/binary>> = Bin,
                {Scope, UV, Metadata, Index} = binary_to_term(Bin, [safe]),
                true = is_map(Metadata),
                {ok, UV, Metadata, Index}
            catch
                _:_ -> missing
            after
                ok = file:close(F)
            end;
        _ ->
            missing
    end.

save(Scope, UV, Metadata, Index) ->
    File = pending(),
    ok = filelib:ensure_dir(File),
    ok = file:change_mode(filename:dirname(File), 8#700),
    Bin = term_to_binary({Scope, UV, Metadata, Index}),
    true = byte_size(Bin) + 36 =< ?MAX_FILE,
    Tmp = File ++ ".tmp",
    ok = file:write_file(Tmp, [<<"MKI2">>, crypto:hash(sha256, Bin), Bin], [raw, binary, sync]),
    ok = file:change_mode(Tmp, 8#600),
    ok = file:rename(Tmp, File).
