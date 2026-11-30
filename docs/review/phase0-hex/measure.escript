#!/usr/bin/env escript
-mode(compile).
-export([embed/2]).

main(Args) ->
    ok = code:add_paths(filelib:wildcard("_build/default/lib/*/ebin")),
    ok = application:load(barrel_vectordb),
    {ok, "2.7.0"} = application:get_key(barrel_vectordb, vsn),
    {ok, _} = application:ensure_all_started(rocksdb),
    Script = filename:absname(escript:script_name()),
    Root = filename:dirname(filename:dirname(filename:dirname(filename:dirname(Script)))),
    case Args of
        ["interrupt", Backend, Dir] -> interrupt(backend(Backend), Dir);
        _ ->
            Dir = filename:join("/tmp", "mailio-phase0-" ++ binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(12)))),
            ok = file:make_dir(Dir),
            try run(Args, Root, Dir, Script)
            after ok = file:del_dir_r(Dir) end
    end.

run(["relevance"], Root, Dir, _) ->
    Messages = corpus(Root),
    lists:foreach(fun(B) -> relevance(B, Dir, Messages) end, [memory, disk]);
run(["scale", B, Size], Root, Dir, _) ->
    {Docs, _} = corpus(Root),
    scale(backend(B), list_to_integer(Size), Dir, Docs);
run(["cancel"], _, Dir, _) -> cancellation(Dir);
run(["recovery", B], _, Dir, Script) -> recovery(backend(B), Dir, Script).

backend("memory") -> memory;
backend("disk") -> disk.

config(B, Dir) ->
    #{name => <<"measure">>, path => filename:join(Dir, atom_to_list(B)),
      dimension => 16, bm25_backend => B, max_scans => 1}.

%% Compile just the pure mailio readers with this OTP, including when the
%% mailio checkout's existing beams were built with a different emulator.
corpus(Root) ->
    lists:foreach(fun(M) ->
        File = filename:join([Root, "apps/mailio/src", atom_to_list(M) ++ ".erl"]),
        {ok, M, Beam} = compile:file(File, [binary, report_errors]),
        {module, M} = code:load_binary(M, File, Beam)
    end, [mailio_ascii, mailio_rfc5322, mailio_html_text]),
    File = filename:join(Root, "apps/mailio_mcp/test/fixtures/mail_search_corpus.terms"),
    {ok, Terms} = file:consult(File),
    Docs = [document(Id, M) || {message, Id, M} <- Terms],
    {Docs, [{Case, Q, Ids} || {judgment, Case, Q, Ids} <- Terms]}.

document(Id, M) ->
    Body = case maps:find(html, M) of
        {ok, Html} -> mailio_html_text:to_text(Html);
        error -> maps:get(body, M)
    end,
    Fields = [maps:get(K, M) || K <- [subject, from, to]] ++ [Body],
    Text = iolist_to_binary(lists:join(<<"\n">>, Fields)),
    Text = unicode:characters_to_binary(Text),
    {ok, Stamp} = mailio_rfc5322:parse_date(maps:get(date, M)),
    {Day, _} = calendar:system_time_to_universal_time(Stamp, second),
    Meta = #{sender => maps:get(from, M), day => Day, mailbox => maps:get(mailbox, M),
             unread => not lists:member(<<"\\Seen">>, maps:get(flags, M, []))},
    {Id, Text, Meta, vector(Id)}.

%% Synthetic vectors measure retrieval work only. No semantic relevance
%% claim can be made from their scores.
vector(Id) ->
    [B / 128.0 - 1.0 || <<B>> <= crypto:hash(md5, Id)].

relevance(B, Dir, {Docs, Judgments}) ->
    {ok, S} = barrel_vectordb:start_link(config(B, Dir)),
    try
        {ok, #{inserted := 12}} = barrel_vectordb:add_vector_batch(S, Docs),
        lists:foreach(fun({Case, Q, Expected}) ->
            [begin
                 Ids = hits(S, Case, Q, K),
                 Matched = length([Id || Id <- Expected, lists:member(Id, Ids)]),
                 io:format("~p ~p k=~p hits=~p relevant=~p/~p ids=~p~n",
                           [B, Case, K, length(Ids), Matched, length(Expected), Ids]),
                 true = Matched =:= length(Expected),
                 true = lists:sort(Ids) =:= lists:usort(Ids),
                 case Case of
                     sender_and_date -> true = lists:sort(Ids) =:= lists:sort(Expected);
                     mailbox_or_flags -> true = lists:sort(Ids) =:= lists:sort(Expected);
                     _ -> ok
                 end
             end || K <- [5,20]]
        end, Judgments),
        [] = hits(S, sender_and_date, <<"from billing@vendor.test on 2026-03-04">>, 20),
        [] = hits(S, mailbox_or_flags, <<"budget review unread in INBOX">>, 20),
        [<<"html1">>] = hits(S, html_only, <<"scarves">>, 5),
        io:format("~p single-term controls (typo, synonym)=~p~n",
                  [B, [hits(S, keywords, Q, 5) || Q <- [<<"wekly">>, <<"leave">>]]])
    after ok = barrel_vectordb:stop(S) end.

%% The fixture supplies normalized constraints. This exercises an exact
%% structured query without introducing a public natural-language parser.
hits(S, sender_and_date, <<"from ", Rest/binary>>, K) ->
    [Sender, Date] = binary:split(Rest, <<" on ">>),
    Day = list_to_tuple([binary_to_integer(N) || N <- binary:split(Date, <<"-">>, [global])]),
    F = fun(M) -> maps:get(sender, M) =:= Sender andalso maps:get(day, M) =:= Day end,
    {ok, Rows} = barrel_vectordb:search_vector(S, vector(<<"query">>), #{filter => F, k => K}),
    [maps:get(key, Row) || Row <- Rows];
hits(S, mailbox_or_flags, Q, K) ->
    [Words, Box] = binary:split(Q, <<" unread in ">>),
    F = fun(M) -> maps:get(mailbox, M) =:= Box andalso maps:get(unread, M) end,
    lexical(S, Words, #{filter => F, k => K});
hits(S, _, Q, K) -> lexical(S, Q, #{k => K}).

lexical(S, Q, Opts) ->
    {ok, Pairs} = barrel_vectordb:search_bm25(S, Q, Opts),
    [Id || {Id, _} <- Pairs].

scale(B, N, Dir, Docs) when N >= 1000, N =< 100000 ->
    C = config(B, Dir),
    {ok, S} = barrel_vectordb:start_link(C),
    try
        {BuildUs, Bytes} = timer:tc(fun() -> batches(S, 1, N, list_to_tuple(Docs), 0) end),
        {CpUs, ok} = timer:tc(fun() -> barrel_vectordb:checkpoint(S) end),
        io:format("~p n=~p build_us=~p source_text_bytes=~p checkpoint_us=~p~n",
                  [B, N, BuildUs, Bytes, CpUs]),
        Scope = fun(M) -> maps:get(bucket, M) =:= 0 end,
        Opts = #{k => 5, filter => Scope, include_metadata => false, include_text => false},
        QV = vector(<<"query">>),
        Funs = [{bm25, fun() -> barrel_vectordb:search_bm25(S, <<"invoice">>, Opts) end},
                {vector, fun() -> barrel_vectordb:search_vector(S, QV, Opts) end},
                {hybrid, fun() -> barrel_vectordb:search_hybrid(S, <<"invoice">>, Opts#{query_vector => QV}) end}],
        lists:foreach(fun({Mode, F}) ->
            {ok, Warm} = F(),
            Times = lists:sort([begin {T, {ok, R}} = timer:tc(F), true = length(R) =:= length(Warm), T end
                                || _ <- lists:seq(1,100)]),
            io:format("~p hits=~p p50_us=~p p95_us=~p p99_us=~p~n",
                      [Mode, length(Warm), lists:nth(50, Times), lists:nth(95, Times), lists:nth(99, Times)])
        end, Funs)
    after ok = barrel_vectordb:stop(S) end,
    {OpenUs, {ok, Open}} = timer:tc(fun() -> barrel_vectordb:start_link(C) end),
    try N = barrel_vectordb:count(Open) after ok = barrel_vectordb:stop(Open) end,
    Disk = filelib:fold_files(Dir, ".*", true, fun(P, A) -> A + filelib:file_size(P) end, 0),
    io:format("restart_us=~p file_bytes=~p~n", [OpenUs, Disk]).

batches(_, Start, N, _, Bytes) when Start > N -> Bytes;
batches(S, Start, N, Docs, Bytes) ->
    End = min(Start + 99, N),
    Batch = [begin
        {_, Text, Meta, _} = element(1 + ((I-1) rem tuple_size(Docs)), Docs),
        Id = integer_to_binary(I),
        {Id, Text, Meta#{bucket => erlang:phash2(Id,100)}, vector(Id)}
    end || I <- lists:seq(Start, End)],
    Len = length(Batch),
    {ok, #{inserted := Len}} = barrel_vectordb:add_vector_batch(S, Batch),
    batches(S, End+1, N, Docs, Bytes + lists:sum([byte_size(T) || {_, T, _, _} <- Batch])).

simple_docs(N) ->
    [{Id, <<"needle">>, #{}, vector(Id)} || I <- lists:seq(1, N), Id <- [integer_to_binary(I)]].

%% Only the disposable child's VM is halted. Require a live write stack
%% inside BM25 indexing after the durable vector batch has committed.
interrupt(B, Dir) ->
    Config = config(B, Dir),
    ok = file:make_dir(maps:get(path, Config)),
    {ok, S} = barrel_vectordb:start_link(Config),
    {ok, _} = barrel_vectordb:add_vector_batch(S, [{<<"prior">>, <<"needle">>, #{}, vector(<<"prior">>)}]),
    ok = barrel_vectordb:checkpoint(S),
    process_flag(priority, high),
    MFA = {barrel_vectordb_server, bm25_add, 3},
    1 = erlang:trace_pattern(MFA, [{['_', <<"256">>, '_'], [], []}], [local]),
    1 = erlang:trace(S, true, [call, arity]),
    _ = spawn_link(fun() -> barrel_vectordb:add_vector_batch(S, simple_docs(512)) end),
    receive
        {trace, S, call, MFA} ->
            true = erlang:suspend_process(S),
            {current_stacktrace, Stack} = process_info(S, current_stacktrace),
            true = lists:any(fun({M,F,_,_}) -> M =:= barrel_vectordb_server andalso
                                                (F =:= bm25_add orelse F =:= bm25_add_all) end, Stack),
            erlang:halt(86)
    after 30000 -> error(interruption_point_not_observed) end.

recovery(B, Dir, Script) ->
    Port = open_port({spawn_executable, os:find_executable("escript")},
                     [{args, [Script, "interrupt", atom_to_list(B), Dir]}, exit_status,
                      binary, stderr_to_stdout, use_stdio]),
    child_status(Port),
    {ok, S} = barrel_vectordb:start_link(config(B, Dir)),
    try
        Expected = lists:sort([<<"prior">> | [Id || {Id,_,_,_} <- simple_docs(512)]]),
        513 = barrel_vectordb:count(S),
        lists:foreach(fun(Id) -> {ok, #{text := <<"needle">>}} = barrel_vectordb:get(S, Id) end, Expected),
        Found = lists:sort(lexical(S, <<"needle">>, #{k => 513})),
        true = lists:member(<<"prior">>, Found),
        io:format("~p acked=1 durable_ids=513 searchable_ids=~p~n", [B, length(Found)]),
        case Expected =:= Found of true -> ok; false -> error(lexical_inventory_mismatch) end
    after ok = barrel_vectordb:stop(S) end.

child_status(Port) ->
    receive
        {Port, {data, Text}} -> io:put_chars(Text), child_status(Port);
        {Port, {exit_status, 86}} -> ok;
        {Port, {exit_status, Code}} -> error({unexpected_child_exit, Code})
    after 60000 -> error(child_timeout) end.

embed(_, #{observer := P}) ->
    P ! {embedding, self()},
    receive finish_embedding -> {ok, vector(<<"query">>)} after 3000 -> {error, probe_timeout} end.

cancellation(Dir) ->
    C = (config(memory, Dir))#{embedder => {?MODULE, #{observer => self()}}},
    {ok, S} = barrel_vectordb:start_link(C),
    try
        {ok, _} = barrel_vectordb:add_vector_batch(S, simple_docs(1024)),
        Observer = self(),
        Filter = fun(_) ->
            %% Hold one running fallback scan until its caller is known dead.
            case self() =/= S andalso get(entered) =/= true of
                true ->
                    put(entered, true),
                    Observer ! {scanning, self()},
                    receive resume_scan -> ok after 3000 -> error(probe_timeout) end;
                false -> ok
            end,
            false
        end,
        {Caller, Ref} = spawn_monitor(fun() ->
            barrel_vectordb:search_vector(S, vector(<<"query">>), #{k => 5, filter => Filter})
        end),
        Worker = receive {scanning, W} -> W after 5000 -> error(no_worker) end,
        WorkerRef = monitor(process, Worker),
        kill_caller(Caller, Ref),
        Start = erlang:monotonic_time(microsecond),
        Worker ! resume_scan,
        receive {'DOWN', WorkerRef, process, Worker, normal} -> ok after 2000 -> error(scan_still_running) end,
        ok = await_idle(S, 100),
        io:format("scan released after caller death and callback return: ~p us~n",
                  [erlang:monotonic_time(microsecond)-Start]),
        {EmbedCaller, ERef} = spawn_monitor(fun() -> barrel_vectordb:search(S, <<"query">>, #{}) end),
        EmbedPid = receive {embedding, E} -> E after 3000 -> error(no_embedding) end,
        kill_caller(EmbedCaller, ERef),
        CountCaller = spawn_link(fun() -> Observer ! {counted, self(), barrel_vectordb:count(S)} end),
        Responsive = receive {counted, CountCaller, 1024} -> true after 250 -> false end,
        EmbedPid ! finish_embedding,
        case Responsive of
            true -> ok;
            false -> receive {counted, CountCaller, 1024} -> ok after 2000 -> error(store_still_blocked) end
        end,
        {ok, Hybrid} = barrel_vectordb:search_hybrid(S, <<"needle">>,
                                                      #{query_vector => vector(<<"query">>), k => 5}),
        5 = length(Hybrid),
        receive {embedding, _} -> error(unexpected_embedding) after 0 -> ok end,
        io:format("precomputed hybrid hits=5 embedder calls=0~n"),
        io:format("embedding in store=~p responsive within 250ms after caller death=~p~n",
                  [EmbedPid =:= S, Responsive]),
        case Responsive of true -> ok; false -> error(embedded_search_blocks_store) end
    after ok = barrel_vectordb:stop(S) end.

await_idle(S, Left) ->
    case barrel_vectordb:stats(S) of
        {ok, #{scans := #{running := 0, queued := 0}}} -> ok;
        {ok, _} when Left > 0 -> timer:sleep(5), await_idle(S, Left - 1);
        _ -> error(scan_slot_still_busy)
    end.

kill_caller(Pid, Ref) ->
    exit(Pid, kill),
    receive {'DOWN', Ref, process, Pid, killed} -> ok after 2000 -> error(caller_alive) end.
