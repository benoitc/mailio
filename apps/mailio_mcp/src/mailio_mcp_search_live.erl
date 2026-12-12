%%% Copyright (c) 2026 Benoit Chesneau
%%% Apache License 2.0
%%%
%%% @doc Search an account through its live IMAP or POP3 adapter and cache the result.
-module(mailio_mcp_search_live).
-behaviour(mailio_mcp_search_backend).
-export([search/3]).

search(#{id := Id} = Account, AQ, #{refresh := Refresh}) ->
    %% The generation is captured before the provider call: an
    %% invalidation that lands while the search runs must not be
    %% overwritten by this result when it comes back.
    Epoch = mailio_mcp_cache:epoch(Id),
    Key = {search, maps:get(mailboxes, AQ), cache_hash(AQ)},
    case Refresh of
        false ->
            case mailio_mcp_cache:get(Id, Key) of
                {ok, {Hits, Info}, Age} -> {ok, Hits, Info, {cache, Age}};
                miss -> fresh(Account, Id, Key, AQ, Epoch)
            end;
        true ->
            fresh(Account, Id, Key, AQ, Epoch)
    end.

fresh(Account, Id, Key, AQ, Epoch) ->
    case mailio_mcp_adapter:call(Account, search, [AQ]) of
        {ok, Hits, Info} ->
            mailio_mcp_cache:put(Id, Key, {Hits, Info}, Epoch),
            {ok, Hits, Info, fresh};
        {error, _} = E ->
            E
    end.

%% Collision-resistant hash of the canonical per-account query. A phash2
%% bucket could return one query's hits for a different query.
cache_hash(AQ) ->
    binary:encode_hex(crypto:hash(sha256, term_to_binary(AQ)), lowercase).
