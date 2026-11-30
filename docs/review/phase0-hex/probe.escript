#!/usr/bin/env escript
-mode(compile).
-export([embed/2]).

%% A fixed local query vector makes the ordering independent of a language model.
embed(_, _) -> {ok, [1.0, 0.0]}.

main([]) ->
    ok = code:add_paths(filelib:wildcard("_build/default/lib/*/ebin")),
    ok = application:load(barrel_vectordb),
    {ok, _} = application:ensure_all_started(rocksdb),
    {ok, Version} = application:get_key(barrel_vectordb, vsn),
    io:format("barrel_vectordb ~s, OTP ~s~n", [Version, erlang:system_info(otp_release)]),
    Root = filename:join("/tmp", "hex-vectordb-" ++ binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(12)))),
    Results = try [run(B, Root) || B <- [memory, disk]]
              after file:del_dir_r(Root) end,
    case lists:all(fun(Result) -> Result end, Results) of
        true -> ok;
        false -> io:format("Scoped retrieval gate failed.~n"), halt(1)
    end.

run(Backend, Root) ->
    Name = atom_to_binary(Backend),
    Config = #{name => Name, path => filename:join(Root, atom_to_list(Backend)),
               dimension => 2, bm25_backend => Backend, embedder => {?MODULE, #{}}},
    {ok, Store} = barrel_vectordb:start_link(Config),
    Docs = [doc(I) || I <- lists:seq(1, 50)],
    AllIds = lists:sort([Id || {Id,_,_,_} <- Docs]),
    ScopeOK = try
        {ok, #{inserted := 50}} = barrel_vectordb:add_vector_batch(Store, Docs),
        %% Choose a scope that excludes both unfiltered top fives. This keeps
        %% the check independent of the ANN graph seed and BM25 tie breaks.
        {ok, UV} = barrel_vectordb:search_vector(Store, [1.0,0.0], #{k => 5}),
        {ok, UL} = barrel_vectordb:search_bm25(Store, <<"needle">>, #{k => 5}),
        5 = length(UV), 5 = length(UL),
        Winners = lists:usort([Id || #{key := Id} <- UV] ++ [Id || {Id,_} <- UL]),
        Others = AllIds -- Winners,
        Excluded = lists:sublist(Winners ++ Others, 10),
        Eligible = AllIds -- Excluded,
        40 = length(Eligible),
        Filter = fun(#{id := Id}) -> not lists:member(Id, Excluded) end,
        Opts = #{k => 5, filter => Filter},
        {ok, V} = barrel_vectordb:search_vector(Store, [1.0,0.0], Opts),
        {ok, L} = barrel_vectordb:search_bm25(Store, <<"needle">>, Opts),
        {ok, H} = barrel_vectordb:search_hybrid(Store, <<"needle">>, Opts),
        Counts = [tally([K || #{key := K} <- V], Eligible), tally([K || {K,_} <- L], Eligible),
                  tally([K || #{key := K} <- H], Eligible)],
        Hydrated = length([ok || #{text := _, metadata := _} <- H]),
        io:format("~p eligible=40 vector scoped/returned=~p lexical=~p hybrid=~p hydrated=~p~n",
            [Backend | Counts] ++ [Hydrated]),
        Before = lexical_ids(Store),
        io:format("~p lexical before reopen=~p~n", [Backend, length(Before)]),
        Before =:= AllIds andalso Counts =:= [{5,5},{5,5},{5,5}] andalso Hydrated =:= 5
    after ok = barrel_vectordb:stop(Store) end,
    {ok, Reopened} = barrel_vectordb:start_link(Config),
    try
        After = lexical_ids(Reopened),
        Count = barrel_vectordb:count(Reopened),
        io:format("~p lexical after reopen=~p document count=~p~n", [Backend, length(After), Count]),
        ScopeOK andalso After =:= AllIds andalso Count =:= 50
    after ok = barrel_vectordb:stop(Reopened) end.

doc(I) when I =< 40 ->
    {integer_to_binary(I), <<"needle neutral">>, #{id => integer_to_binary(I)}, [0.0,1.0]};
doc(I) ->
    {integer_to_binary(I), <<"needle needle needle needle">>, #{id => integer_to_binary(I)}, [1.0,0.0]}.

tally(Keys, Eligible) ->
    {length([Id || Id <- lists:usort(Keys), lists:member(Id, Eligible)]), length(Keys)}.

lexical_ids(Store) ->
    {ok, Hits} = barrel_vectordb:search_bm25(Store, <<"needle">>, #{k => 50}),
    lists:sort([Id || {Id, _} <- Hits]).
