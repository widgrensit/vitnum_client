-module(vitnum_client_source_tests).

-include_lib("eunit/include/eunit.hrl").

-define(FAKE, vitnum_client_fake_server).
-define(SYSTEM, ~"claims-triage").

source_test_() ->
    {foreach, fun setup/0, fun cleanup/1, [
        fun events_are_numbered_from_one/1,
        fun a_retry_keeps_its_number/1,
        fun a_refused_number_is_recorded_as_refused/1,
        fun a_quiet_source_sends_heartbeats/1,
        fun close_sends_the_last_number/1,
        fun a_stopped_source_closes/1,
        fun a_crashed_source_does_not_close/1,
        fun another_system_or_a_reserved_kind_is_refused/1,
        fun the_gakudan_sink_sends_through_a_source/1,
        fun a_malformed_event_takes_no_number/1,
        fun a_heartbeat_that_does_not_arrive_is_sent_again/1,
        fun a_refusal_just_before_close_is_still_filled/1,
        fun a_source_that_does_not_answer_times_out/1,
        fun the_client_is_kept_out_of_the_status/1,
        fun a_named_source_and_its_child_spec/1,
        fun only_a_4xx_answer_is_refused/1,
        fun a_fill_teaches_the_interval/1,
        fun a_number_puts_the_heartbeat_off/1,
        fun a_failed_close_is_an_error/1,
        fun close_sends_what_is_waiting_first/1,
        fun a_waiting_event_is_sent_again_on_retry/1,
        fun at_most_64_are_in_flight/1,
        fun waiting_heartbeats_are_capped/1,
        fun a_waiting_heartbeat_kept_again_drops_none/1,
        fun numbers_awaiting_a_retry_are_capped/1,
        fun a_shutdown_with_a_reason_closes/1,
        fun a_linked_crash_stops_the_source/1,
        fun odd_calls_and_answers/1
    ]}.

ids_are_random_base32_test() ->
    ok = ?FAKE:start(?FAKE:receipt(null)),
    {ok, Client} = vitnum_client:new(#{
        url => ~"http://localhost:1", key => ~"vtn_test", http => ?FAKE
    }),
    Ids = [
        begin
            {ok, Source} = vitnum_client_source:start_link(#{client => Client, ai_system => ?SYSTEM}),
            unlink(Source),
            Id = vitnum_client_source:id(Source),
            exit(Source, kill),
            Id
        end
     || _ <- lists:seq(1, 60)
    ],
    ?FAKE:stop(),
    Columns = [lists:usort([binary:at(Id, P) || Id <- Ids]) || P <- lists:seq(0, 25)],
    ?assertEqual([], [Id || Id <- Ids, byte_size(Id) =/= 26]),
    ?assertEqual([], [Column || Column <- Columns, length(Column) < 2]),
    ?assertEqual(
        lists:sort("abcdefghijklmnopqrstuvwxyz234567"),
        lists:usort(binary_to_list(iolist_to_binary(Ids)))
    ).

setup() ->
    ok = ?FAKE:start(?FAKE:receipt(null)),
    {ok, Client} = vitnum_client:new(#{
        url => ~"http://localhost:1",
        key => ~"vtn_test",
        http => ?FAKE,
        deadline => 1000
    }),
    {ok, Source} = vitnum_client_source:start_link(#{client => Client, ai_system => ?SYSTEM}),
    unlink(Source),
    #{client => Client, source => Source}.

cleanup(#{source := Source}) ->
    exit(Source, kill),
    ?FAKE:stop().

event(Id) ->
    #{
        event_id => Id,
        ai_system => ?SYSTEM,
        kind => ~"model.call",
        occurred_at => ~"2026-12-23T09:00:00Z"
    }.

numbers() ->
    [{K, N} || #{~"kind" := K, ~"source_seq" := N} <- ?FAKE:posted()].

events_are_numbered_from_one(#{source := Source}) ->
    _ = [{ok, _} = vitnum_client:send(Source, event(Id)) || Id <- [~"a", ~"b", ~"c"]],
    Posted = ?FAKE:posted(),
    Id = vitnum_client_source:id(Source),
    [
        ?_assertEqual([1, 2, 3], [N || #{~"source_seq" := N} <- Posted]),
        ?_assertEqual([Id, Id, Id], [S || #{~"source" := S} <- Posted]),
        ?_assertEqual(26, byte_size(Id)),
        ?_assertEqual([], [
            C
         || <<C>> <= Id, not lists:member(C, "abcdefghijklmnopqrstuvwxyz234567")
        ])
    ].

a_retry_keeps_its_number(#{source := Source}) ->
    ok = ?FAKE:answer(fun(_) -> {502, #{}} end),
    Lost = vitnum_client:send(Source, event(~"a")),
    ok = ?FAKE:answer(?FAKE:receipt(null)),
    {ok, _} = vitnum_client:send(Source, event(~"a")),
    {ok, _} = vitnum_client:send(Source, event(~"b")),
    Seqs = [{E, N} || #{~"event_id" := E, ~"source_seq" := N} <- ?FAKE:posted()],
    [
        ?_assertMatch({error, {unavailable, status_502}}, Lost),
        ?_assertEqual([{~"a", 1}, {~"b", 2}], lists:usort(Seqs))
    ].

a_refused_number_is_recorded_as_refused(#{source := Source}) ->
    ok = ?FAKE:answer(fun
        (#{~"kind" := ~"bad.kind"}) ->
            {400, #{~"error" => ~"invalid_event", ~"field" => ~"kind", ~"code" => ~"invalid_kind"}};
        (Event) ->
            (?FAKE:receipt(null))(Event)
    end),
    Refused = vitnum_client:send(Source, (event(~"a"))#{kind := ~"bad.kind"}),
    Filled = wait_for(fun() -> lists:member({~"vitnum.refused", 1}, numbers()) end),
    {ok, _} = vitnum_client:send(Source, event(~"b")),
    [
        ?_assertMatch({error, {invalid_event, ~"kind", ~"invalid_kind"}}, Refused),
        ?_assert(Filled),
        ?_assertEqual({~"model.call", 2}, lists:last(numbers())),
        ?_assertEqual([], [P || #{~"payload" := P} <- ?FAKE:posted()])
    ].

a_quiet_source_sends_heartbeats(#{source := Source}) ->
    ok = ?FAKE:answer(?FAKE:receipt(1)),
    {ok, #{heartbeat_interval := 1}} = vitnum_client:send(Source, event(~"a")),
    Beat = wait_for(fun() -> lists:member({~"vitnum.heartbeat", 2}, numbers()) end),
    [?_assert(Beat)].

close_sends_the_last_number(#{source := Source}) ->
    _ = [{ok, _} = vitnum_client:send(Source, event(Id)) || Id <- [~"a", ~"b"]],
    Ref = monitor(process, Source),
    Closed = vitnum_client:close(Source),
    receive
        {'DOWN', Ref, process, Source, _} -> ok
    end,
    After = vitnum_client:send(Source, event(~"c")),
    [#{~"event_id" := <<"vitnum-", Hex/binary>>}] = [
        E
     || #{~"kind" := ~"vitnum.source_closed"} = E <- ?FAKE:posted()
    ],
    [
        ?_assertEqual(ok, Closed),
        ?_assertEqual({~"vitnum.source_closed", 3}, lists:last(numbers())),
        ?_assertEqual(32, byte_size(Hex)),
        ?_assertEqual(Hex, binary:encode_hex(binary:decode_hex(Hex), lowercase)),
        ?_assertNot(is_process_alive(Source)),
        ?_assertEqual({error, {unavailable, source_closed}}, After),
        ?_assertEqual({error, {unavailable, source_closed}}, vitnum_client:close(Source))
    ].

a_stopped_source_closes(#{source := Source}) ->
    {ok, _} = vitnum_client:send(Source, event(~"a")),
    Ref = monitor(process, Source),
    exit(Source, shutdown),
    receive
        {'DOWN', Ref, process, Source, _} -> ok
    end,
    [?_assertEqual({~"vitnum.source_closed", 2}, lists:last(numbers()))].

a_crashed_source_does_not_close(#{source := Source}) ->
    {ok, _} = vitnum_client:send(Source, event(~"a")),
    Ref = monitor(process, Source),
    exit(Source, crashed),
    receive
        {'DOWN', Ref, process, Source, _} -> ok
    end,
    [?_assertEqual([{~"model.call", 1}], numbers())].

another_system_or_a_reserved_kind_is_refused(#{source := Source, client := Client}) ->
    [
        ?_assertError(badarg, vitnum_client:send(Source, (event(~"a"))#{ai_system := ~"other"})),
        ?_assertError(
            badarg, vitnum_client:send(Source, (event(~"a"))#{kind := ~"vitnum.heartbeat"})
        ),
        ?_assertError(
            badarg, vitnum_client:send(Client, (event(~"a"))#{kind := ~"vitnum.source_closed"})
        ),
        ?_assertEqual([], ?FAKE:posted())
    ].

the_gakudan_sink_sends_through_a_source(#{source := Source}) ->
    true = register(sink_source, Source),
    {ok, Sink} = vitnum_gakudan_audit:init(#{ai_system => ?SYSTEM, source => sink_source}),
    Event = #{type => run_started, run_id => ~"run-1", timestamp => 1766480400000},
    Sent = vitnum_gakudan_audit:record(Sink, Event),
    {ok, Other} = vitnum_gakudan_audit:init(#{ai_system => ~"other", source => sink_source}),
    [
        ?_assertEqual(ok, Sent),
        ?_assertEqual([{~"gakudan.run_started", 1}], numbers()),
        ?_assertEqual({error, {invalid_option, source}}, vitnum_gakudan_audit:record(Other, Event)),
        ?_assertEqual(
            {error, {invalid_option, source}},
            vitnum_gakudan_audit:init(#{ai_system => ?SYSTEM, source => 1})
        ),
        ?_assertEqual(
            {error, {invalid_option, url}},
            vitnum_gakudan_audit:init(#{
                ai_system => ?SYSTEM, source => sink_source, url => ~"http://localhost:1"
            })
        )
    ].

a_malformed_event_takes_no_number(#{source := Source}) ->
    NoTime = maps:remove(occurred_at, event(~"a")),
    Pid = (event(~"b"))#{payload => #{~"who" => self()}},
    [
        ?_assertError(badarg, vitnum_client:send(Source, NoTime)),
        ?_assertError(badarg, vitnum_client:send(Source, Pid)),
        ?_assertMatch({ok, _}, vitnum_client:send(Source, event(~"c"))),
        ?_assertEqual([{~"model.call", 1}], numbers())
    ].

%% During an outage the waiting heartbeat is sent again, and no new number
%% is taken for another, so the outage leaves no run of missing numbers.
a_heartbeat_that_does_not_arrive_is_sent_again(#{source := Source}) ->
    ok = ?FAKE:answer(?FAKE:receipt(1)),
    {ok, _} = vitnum_client:send(Source, event(~"a")),
    ok = ?FAKE:answer(fun(_) -> {502, #{}} end),
    timer:sleep(2500),
    During = lists:usort([N || {~"vitnum.heartbeat", N} <- numbers()]),
    ok = ?FAKE:answer(?FAKE:receipt(1)),
    Emptied = wait_for(fun() -> map_size(maps:get(unsent, state(Source))) =:= 0 end),
    {ok, _} = vitnum_client:send(Source, event(~"b")),
    Numbers = lists:usort([N || {_, N} <- numbers()]),
    [
        ?_assertEqual([2], During),
        ?_assert(Emptied),
        ?_assertEqual(lists:seq(1, length(Numbers)), Numbers),
        ?_assert(lists:member({~"model.call", lists:last(Numbers)}, numbers()))
    ].

a_refusal_just_before_close_is_still_filled(#{source := Source}) ->
    ok = ?FAKE:answer(fun
        (#{~"kind" := ~"bad.kind"}) -> {400, #{~"error" => ~"invalid_event"}};
        (Event) -> (?FAKE:receipt(null))(Event)
    end),
    {error, _} = vitnum_client:send(Source, (event(~"a"))#{kind := ~"bad.kind"}),
    ok = vitnum_client:close(Source),
    Filled = wait_for(fun() -> lists:member({~"vitnum.refused", 1}, numbers()) end),
    [?_assert(Filled), ?_assert(lists:member({~"vitnum.source_closed", 2}, numbers()))].

a_source_that_does_not_answer_times_out(_Setup) ->
    Mute = spawn(fun() ->
        receive
            stop -> ok
        end
    end),
    true = register(mute_source, Mute),
    {ok, Sink} = vitnum_gakudan_audit:init(#{ai_system => ?SYSTEM, source => mute_source}),
    Event = #{type => run_started, run_id => ~"run-1", timestamp => 1766480400000},
    Sent = vitnum_client:send(mute_source, event(~"a")),
    Recorded = vitnum_gakudan_audit:record(Sink, Event),
    Mute ! stop,
    [
        ?_assertEqual({error, {unavailable, timeout}}, Sent),
        ?_assertEqual({error, {unavailable, timeout}}, Recorded)
    ].

the_client_is_kept_out_of_the_status(#{source := Source}) ->
    {status, _, _, Items} = sys:get_status(Source),
    Text = iolist_to_binary(io_lib:format("~p", [Items])),
    [?_assertEqual(nomatch, binary:match(Text, ~"vtn_test"))].

%% Events in the shape a source keeps them waiting in.
waiting(Seq) ->
    #{
        event_id => <<"w", (integer_to_binary(Seq))/binary>>,
        ai_system => ?SYSTEM,
        kind => ~"vitnum.heartbeat",
        occurred_at => ~"2026-12-23T09:00:00Z",
        source => ~"aaaaaaaaaaaaaaaaaaaaaaaaaa",
        source_seq => Seq
    }.

kinds_answered(Answers) ->
    fun(#{~"event_id" := Id} = Event) ->
        case Answers of
            #{Id := Answer} -> Answer;
            #{} -> (?FAKE:receipt(null))(Event)
        end
    end.

refused_numbers() ->
    lists:sort([N || {~"vitnum.refused", N} <- numbers()]).

a_named_source_and_its_child_spec(#{client := Client}) ->
    Opts = #{client => Client, ai_system => ?SYSTEM, name => named_source},
    {ok, Pid} = vitnum_client_source:start_link(Opts),
    unlink(Pid),
    Where = whereis(named_source),
    exit(Pid, kill),
    [
        ?_assertEqual(Pid, Where),
        ?_assertEqual(
            #{
                id => named_source,
                start => {vitnum_client_source, start_link, [Opts]},
                shutdown => 3000
            },
            vitnum_client_source:child_spec(Opts)
        ),
        ?_assertMatch(
            #{id := vitnum_client_source},
            vitnum_client_source:child_spec(maps:remove(name, Opts))
        )
    ].

%% A refused number is filled with `vitnum.refused`; one the server may
%% have stored is kept for a retry instead.
only_a_4xx_answer_is_refused(#{source := Source}) ->
    ok = ?FAKE:answer(
        kinds_answered(#{
            ~"seq" => {409, #{~"error" => ~"source_seq_conflict"}},
            ~"key" => {401, #{}},
            ~"taken" => {409, #{~"error" => ~"event_id_conflict"}},
            ~"down" => {500, #{}},
            ~"edge" => {499, #{}},
            ~"moved" => {302, #{}}
        })
    ),
    _ = [
        vitnum_client:send(Source, event(Id))
     || Id <- [~"seq", ~"key", ~"taken", ~"down", ~"edge", ~"moved"]
    ],
    _ = wait_for(fun() -> length(refused_numbers()) >= 3 end),
    timer:sleep(200),
    [?_assertEqual([2, 3, 5], refused_numbers())].

a_fill_teaches_the_interval(#{source := Source}) ->
    ok = ?FAKE:answer(fun
        (#{~"kind" := ~"bad.kind"}) -> {400, #{~"error" => ~"invalid_event"}};
        (Event) -> (?FAKE:receipt(1))(Event)
    end),
    {error, _} = vitnum_client:send(Source, (event(~"a"))#{kind := ~"bad.kind"}),
    Beat = wait_for(fun() -> lists:member({~"vitnum.heartbeat", 2}, numbers()) end),
    [?_assert(Beat)].

a_number_puts_the_heartbeat_off(#{source := Source}) ->
    ok = ?FAKE:answer(?FAKE:receipt(1)),
    {ok, _} = vitnum_client:send(Source, event(~"a")),
    timer:sleep(600),
    {ok, _} = vitnum_client:send(Source, event(~"b")),
    timer:sleep(600),
    Early = [N || {~"vitnum.heartbeat", N} <- numbers()],
    Beat = wait_for(fun() -> lists:member({~"vitnum.heartbeat", 3}, numbers()) end),
    [?_assertEqual([], Early), ?_assert(Beat)].

a_failed_close_is_an_error(#{source := Source}) ->
    ok = ?FAKE:answer(fun(_) -> {422, #{~"error" => ~"nope"}} end),
    [?_assertEqual({error, {refused, 422, ~"nope"}}, vitnum_client:close(Source))].

close_sends_what_is_waiting_first(#{source := Source}) ->
    gen_server:cast(Source, {filled, waiting(1), unknown}),
    ok = vitnum_client:close(Source),
    [?_assertEqual([{~"vitnum.heartbeat", 1}, {~"vitnum.source_closed", 1}], numbers())].

a_waiting_event_is_sent_again_on_retry(#{source := Source}) ->
    gen_server:cast(Source, {filled, waiting(1), {stored, undefined}}),
    #{retry := Idle} = state(Source),
    gen_server:cast(Source, {filled, waiting(2), unknown}),
    #{retry := Retry} = state(Source),
    timer:sleep(300),
    Early = numbers(),
    Source ! retry,
    Emptied = wait_for(fun() -> map_size(maps:get(unsent, state(Source))) =:= 0 end),
    [
        ?_assertEqual(undefined, Idle),
        ?_assert(is_reference(Retry)),
        ?_assertEqual([], Early),
        ?_assert(Emptied),
        ?_assertEqual([{~"vitnum.heartbeat", 2}], numbers())
    ].

at_most_64_are_in_flight(#{source := Source}) ->
    ok = ?FAKE:answer(fun(Event) ->
        timer:sleep(5),
        (?FAKE:receipt(null))(Event)
    end),
    _ = [gen_server:cast(Source, {filled, waiting(N), unknown}) || N <- lists:seq(1, 100)],
    Source ! retry,
    Source ! retry,
    #{flying := Flying} = state(Source),
    Landed = wait_for(fun() -> length(?FAKE:posted()) >= 64 end),
    [?_assertEqual(64, map_size(Flying)), ?_assert(Landed)].

waiting_heartbeats_are_capped(#{source := Source}) ->
    _ = [gen_server:cast(Source, {filled, waiting(N), unknown}) || N <- lists:seq(1, 1001)],
    #{unsent := Unsent} = state(Source),
    [
        ?_assertEqual(1000, map_size(Unsent)),
        ?_assertNot(is_map_key(1, Unsent)),
        ?_assert(is_map_key(1001, Unsent))
    ].

a_waiting_heartbeat_kept_again_drops_none(#{source := Source}) ->
    _ = [gen_server:cast(Source, {filled, waiting(N), unknown}) || N <- lists:seq(1, 1000)],
    gen_server:cast(Source, {filled, waiting(500), unknown}),
    #{unsent := Unsent} = state(Source),
    [
        ?_assertEqual(1000, map_size(Unsent)),
        ?_assert(is_map_key(1, Unsent))
    ].

numbers_awaiting_a_retry_are_capped(#{source := Source}) ->
    _ = [
        {ok, _, _, _, N} = gen_server:call(Source, {number, integer_to_binary(N), ?SYSTEM})
     || N <- lists:seq(1, 10001)
    ],
    #{pending := Pending} = state(Source),
    [
        ?_assertEqual(10000, map_size(Pending)),
        ?_assertNot(is_map_key(~"1", Pending)),
        ?_assertEqual(10001, maps:get(~"10001", Pending))
    ].

a_shutdown_with_a_reason_closes(#{source := Source}) ->
    Ref = monitor(process, Source),
    exit(Source, {shutdown, done}),
    receive
        {'DOWN', Ref, process, Source, _} -> ok
    end,
    [?_assertEqual([{~"vitnum.source_closed", 1}], numbers())].

a_linked_crash_stops_the_source(#{source := Source}) ->
    Ref = monitor(process, Source),
    _ = spawn(fun() ->
        link(Source),
        exit(normal)
    end),
    timer:sleep(100),
    Alive = is_process_alive(Source),
    _ = spawn(fun() ->
        link(Source),
        exit(boom)
    end),
    Reason =
        receive
            {'DOWN', Ref, process, Source, R} -> R
        after 1000 -> running
        end,
    [?_assert(Alive), ?_assertEqual(boom, Reason), ?_assertEqual([], numbers())].

odd_calls_and_answers(#{source := Source}) ->
    Junk = spawn(fun Loop() ->
        receive
            {'$gen_call', From, _} ->
                gen_server:reply(From, junk),
                Loop()
        end
    end),
    true = register(junk_source, Junk),
    Sent = vitnum_client:send(junk_source, event(~"a")),
    Closed = vitnum_client:close(junk_source),
    exit(Junk, kill),
    [
        ?_assertEqual({error, unknown_call}, gen_server:call(Source, nonsense)),
        ?_assertError(
            badarg,
            vitnum_client_source:send(
                Source, odd(#{event_id => 1, ai_system => ?SYSTEM, kind => ~"x"})
            )
        ),
        ?_assertEqual({error, {unavailable, source_closed}}, Sent),
        ?_assertEqual({error, {unavailable, source_closed}}, Closed)
    ].

-spec state(pid()) -> dynamic().
state(Source) ->
    sys:get_state(Source).

-spec odd(term()) -> dynamic().
odd(Term) ->
    Term.

wait_for(Done) ->
    wait_for(Done, 40).

wait_for(_Done, 0) ->
    false;
wait_for(Done, N) ->
    case Done() of
        true ->
            true;
        false ->
            timer:sleep(100),
            wait_for(Done, N - 1)
    end.
