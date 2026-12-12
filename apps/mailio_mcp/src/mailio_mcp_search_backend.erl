%%% Copyright (c) 2026 Benoit Chesneau
%%% Apache License 2.0
%%%
%%% @doc Per-account search contract. Both backends run in the request's monitored
%%% worker. Only the keyword backend may hand a query back to live search.
-module(mailio_mcp_search_backend).
-export([run/4]).
-export_type([options/0, result/0]).

-type options() :: #{
    principal := binary(),
    deadline := integer(),
    count_only := boolean(),
    refresh := boolean()
}.
-type result() ::
    {ok, [map()], map(), fresh | {cache, non_neg_integer()} | {keyword, binary()}}
    | {error, term()}.
-callback search(map(), mailio_mcp_search_query:filters(), options()) ->
    result() | {use_live, default | refresh}.

-spec run(map(), mailio_mcp_search_query:filters(), options(), boolean()) -> result().
run(Account, Filters, Options, false) ->
    invoke(mailio_mcp_search_live, Account, Filters, Options);
run(Account, Filters, Options, true) ->
    case invoke(mailio_mcp_keyword, Account, Filters, Options) of
        {use_live, default} ->
            invoke(mailio_mcp_search_live, Account, Filters, Options);
        {use_live, refresh} ->
            invoke(mailio_mcp_search_live, Account, Filters, Options#{refresh := true});
        Result ->
            Result
    end.

%% Check again before a fallback, which can run after an inventory read.
invoke(Module, #{id := Id} = Account, Filters, #{principal := P, deadline := Deadline} = Options) ->
    maybe
        ok ?= mailio_mcp_authz:check(P, Id, read),
        {ok, Account} ?= mailio_mcp_config:account(Id),
        case erlang:monotonic_time(millisecond) < Deadline of
            true -> Module:search(Account, Filters, Options);
            false -> {error, {unavailable, <<"timeout">>}}
        end
    else
        _ -> {error, unknown_account}
    end.
