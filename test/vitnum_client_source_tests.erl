-module(vitnum_client_source_tests).

-include_lib("eunit/include/eunit.hrl").

-define(FAKE, vitnum_client_fake_server).
-define(SYSTEM, ~"claims-triage").

source_test_() ->
    {foreach, fun setup/0, fun cleanup/1, [
        fun events_are_numbered_from_one/1,
        fun a_retry_keeps_its_number/1,
        fun a_refused_number_is_taken_by_a_heartbeat/1,
        fun a_quiet_source_sends_heartbeats/1,
        fun close_sends_the_last_number/1,
        fun a_stopped_source_closes/1,
        fun a_crashed_source_does_not_close/1,
        fun another_system_or_a_reserved_kind_is_refused/1,
        fun the_gakudan_sink_sends_through_a_source/1
    ]}.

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

a_refused_number_is_taken_by_a_heartbeat(#{source := Source}) ->
    ok = ?FAKE:answer(fun
        (#{~"kind" := ~"bad.kind"}) ->
            {400, #{~"error" => ~"invalid_event", ~"field" => ~"kind", ~"code" => ~"invalid_kind"}};
        (Event) ->
            (?FAKE:receipt(null))(Event)
    end),
    Refused = vitnum_client:send(Source, (event(~"a"))#{kind := ~"bad.kind"}),
    Filled = wait_for(fun() -> lists:member({~"vitnum.heartbeat", 1}, numbers()) end),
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
    Closed = vitnum_client:close(Source),
    After = vitnum_client:send(Source, event(~"c")),
    [
        ?_assertEqual(ok, Closed),
        ?_assertEqual({~"vitnum.source_closed", 3}, lists:last(numbers())),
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
    {ok, Sink} = vitnum_gakudan_audit:init(#{
        url => ~"http://localhost:1",
        key => ~"vtn_test",
        http => ?FAKE,
        ai_system => ?SYSTEM,
        source => sink_source
    }),
    Event = #{type => run_started, run_id => ~"run-1", timestamp => 1766480400000},
    Sent = vitnum_gakudan_audit:record(Sink, Event),
    {ok, Other} = vitnum_gakudan_audit:init(#{
        url => ~"http://localhost:1",
        key => ~"vtn_test",
        http => ?FAKE,
        ai_system => ~"other",
        source => sink_source
    }),
    [
        ?_assertEqual(ok, Sent),
        ?_assertEqual([{~"gakudan.run_started", 1}], numbers()),
        ?_assertEqual({error, {invalid_option, source}}, vitnum_gakudan_audit:record(Other, Event)),
        ?_assertEqual(
            {error, {invalid_option, source}},
            vitnum_gakudan_audit:init(#{
                url => ~"http://localhost:1", key => ~"vtn_test", ai_system => ?SYSTEM, source => 1
            })
        )
    ].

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
