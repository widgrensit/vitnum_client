-module(vitnum_gakudan_audit_tests).
-include_lib("eunit/include/eunit.hrl").

-define(KEY, ~"vtn_0123456789abcdefghijklmnopqrstuvwxyzABCDEFG").
-define(FAKE, vitnum_client_fake_http).
-define(SECRET, ~"0123456789abcdef").
-define(RECEIPT, ~"{\"event_id\":\"x\",\"sequence_num\":1,\"event_hash\":\"ab\"}").

opts(Extra) ->
    maps:merge(#{url => ~"https://v", key => ?KEY, http => ?FAKE, ai_system => ~"claims"}, Extra).

state(Extra) ->
    {ok, State} = vitnum_gakudan_audit:init(opts(Extra)),
    State.

event() ->
    #{
        type => run_started,
        run_id => ~"r1",
        timestamp => 1797667200123,
        detail => #{b => 1, a => ~"x"}
    }.

sent() ->
    case ?FAKE:sent() of
        [{_Url, _Headers, Body, _Timeout}] when is_binary(Body) -> json:decode(Body)
    end.

init_refuses_bad_options_test_() ->
    [
        ?_assertEqual(
            {error, {invalid_option, ai_system}},
            vitnum_gakudan_audit:init(maps:remove(ai_system, opts(#{})))
        ),
        ?_assertEqual(
            {error, {invalid_option, key}}, vitnum_gakudan_audit:init(opts(#{key => ~"x"}))
        ),
        ?_assertEqual(
            {error, {invalid_option, content}},
            vitnum_gakudan_audit:init(opts(#{content => {hashed, ~"short"}}))
        ),
        ?_assertEqual(
            {error, {invalid_option, content}},
            vitnum_gakudan_audit:init(opts(#{content => {hashed, {env, "VITNUM_CLIENT_UNSET"}}}))
        ),
        ?_assertEqual(
            {error, {invalid_option, content}}, vitnum_gakudan_audit:init(opts(#{content => plain}))
        ),
        ?_assertEqual(
            {error, {invalid_option, receipt_file}},
            vitnum_gakudan_audit:init(opts(#{receipt_file => 1}))
        )
    ].

an_event_is_recorded_without_content_by_default_test() ->
    ?FAKE:script([{ok, 201, [], ?RECEIPT}]),
    ?assertEqual(ok, vitnum_gakudan_audit:record(state(#{}), event())),
    Body = sent(),
    ?assertEqual(
        [~"ai_system", ~"event_id", ~"kind", ~"occurred_at", ~"trace_id"],
        lists:sort(maps:keys(Body))
    ),
    ?assertMatch(
        #{
            ~"ai_system" := ~"claims",
            ~"kind" := ~"gakudan.run_started",
            ~"occurred_at" := ~"2026-12-19T08:00:00.123000Z",
            ~"trace_id" := ~"r1",
            ~"event_id" := <<"gk-", _:40/binary>>
        },
        Body
    ).

the_event_id_follows_the_event_test() ->
    State = state(#{}),
    Id = fun(Event) ->
        ?FAKE:script([{ok, 201, [], ?RECEIPT}]),
        ok = vitnum_gakudan_audit:record(State, Event),
        maps:get(~"event_id", sent())
    end,
    ?assertEqual(Id(event()), Id(event())),
    ?assertNotEqual(Id(event()), Id((event())#{timestamp => 1797667200124})).

hashed_content_is_an_hmac_of_canonical_json_test() ->
    ?FAKE:script([{ok, 201, [], ?RECEIPT}]),
    ok = vitnum_gakudan_audit:record(state(#{content => {hashed, ?SECRET}}), event()),
    Canonical =
        ~"{\"detail\":{\"a\":\"x\",\"b\":1},\"run_id\":\"r1\",\"timestamp\":1797667200123,\"type\":\"run_started\"}",
    Body = sent(),
    ?assertEqual(vitnum_client:commitment(?SECRET, Canonical), maps:get(~"payload_hash", Body)),
    ?assertNot(maps:is_key(~"payload", Body)).

a_commitment_key_is_read_from_the_environment_test() ->
    os:putenv("VITNUM_CLIENT_TEST_SECRET", binary_to_list(?SECRET)),
    try
        ?assertMatch(
            {ok, #{content := {hashed, ?SECRET}}},
            vitnum_gakudan_audit:init(
                opts(#{content => {hashed, {env, "VITNUM_CLIENT_TEST_SECRET"}}})
            )
        )
    after
        os:unsetenv("VITNUM_CLIENT_TEST_SECRET")
    end.

full_content_sends_the_event_as_json_test() ->
    ?FAKE:script([{ok, 201, [], ?RECEIPT}]),
    Event = (event())#{agent_id => triage, detail => #{tool => lookup, args => {1, "abc"}}},
    ok = vitnum_gakudan_audit:record(state(#{content => full}), Event),
    ?assertEqual(
        #{
            ~"type" => ~"run_started",
            ~"run_id" => ~"r1",
            ~"timestamp" => 1797667200123,
            ~"agent_id" => ~"triage",
            ~"detail" => #{~"tool" => ~"lookup", ~"args" => [1, ~"abc"]}
        },
        maps:get(~"payload", sent())
    ).

payload_makes_any_term_json_test() ->
    Payload = vitnum_gakudan_audit:payload(#{
        type => tool_finished,
        run_id => ~"r",
        detail => #{
            1 => true,
            ok => null,
            pid => self(),
            raw => <<255>>,
            big => 1 bsl 70,
            f => 1.5,
            empty => [],
            list => [a, 2]
        }
    }),
    #{~"detail" := D} = Payload,
    ?assertMatch(
        #{
            ~"1" := true,
            ~"ok" := null,
            ~"raw" := #{~"base64" := ~"/w=="},
            ~"f" := 1.5,
            ~"empty" := [],
            ~"list" := [~"a", 2]
        },
        D
    ),
    ?assert(is_binary(maps:get(~"pid", D))),
    ?assert(is_binary(maps:get(~"big", D))),
    ?assert(is_binary(iolist_to_binary(json:encode(Payload)))).

a_failure_is_returned_for_on_error_to_decide_test() ->
    ?FAKE:script([{ok, 409, [], ~"{}"}]),
    ?assertEqual({error, event_id_conflict}, vitnum_gakudan_audit:record(state(#{}), event())).

receipts_are_appended_to_the_file_test() ->
    File = filename:join(
        filename:basedir(user_cache, "vitnum_client_tests"),
        integer_to_list(erlang:unique_integer([positive])) ++ ".jsonl"
    ),
    ok = filelib:ensure_dir(File),
    try
        State = state(#{receipt_file => File}),
        ?FAKE:script([{ok, 201, [], ?RECEIPT}, {ok, 200, [], ?RECEIPT}]),
        ok = vitnum_gakudan_audit:record(State, event()),
        ok = vitnum_gakudan_audit:record(State, event()),
        {ok, Text} = file:read_file(File),
        Lines = [json:decode(L) || L <- binary:split(Text, ~"\n", [global, trim_all])],
        ?assertEqual(2, length(Lines)),
        ?assertMatch([#{~"sequence_num" := 1} | _], Lines)
    after
        file:delete(File)
    end.

an_unwritable_receipt_file_does_not_fail_the_event_test() ->
    ?FAKE:script([{ok, 201, [], ?RECEIPT}]),
    State = state(#{receipt_file => "/nonexistent-dir-vitnum/receipts.jsonl"}),
    ?assertEqual(ok, vitnum_gakudan_audit:record(State, event())).

the_event_id_is_a_prefix_of_the_json_hash_test() ->
    ?FAKE:script([{ok, 201, [], ?RECEIPT}]),
    ok = vitnum_gakudan_audit:record(state(#{}), event()),
    Canonical =
        ~"{\"detail\":{\"a\":\"x\",\"b\":1},\"run_id\":\"r1\",\"timestamp\":1797667200123,\"type\":\"run_started\"}",
    Hex = binary:encode_hex(crypto:hash(sha256, Canonical), lowercase),
    ?assertEqual(<<"gk-", (binary:part(Hex, 0, 40))/binary>>, maps:get(~"event_id", sent())).

a_large_map_is_hashed_with_sorted_keys_test() ->
    ?FAKE:script([{ok, 201, [], ?RECEIPT}]),
    Names = [<<"k", (integer_to_binary(N))/binary>> || N <- lists:seq(1, 40)],
    Detail = #{binary_to_atom(Name) => 1 || Name <- Names},
    ok = vitnum_gakudan_audit:record(state(#{content => {hashed, ?SECRET}}), (event())#{
        detail => Detail
    }),
    <<",", Inner/binary>> = <<
        <<",\"", Name/binary, "\":1">>
     || Name <- lists:sort(Names), is_binary(Name)
    >>,
    Canonical =
        <<"{\"detail\":{", Inner/binary,
            "},\"run_id\":\"r1\",\"timestamp\":1797667200123,\"type\":\"run_started\"}">>,
    ?assertEqual(vitnum_client:commitment(?SECRET, Canonical), maps:get(~"payload_hash", sent())).

payload_names_keys_and_atoms_plainly_test() ->
    #{~"detail" := D} = vitnum_gakudan_audit:payload(#{
        detail => #{
            'Odd key' => 'Odd value',
            ~"bin" => 1,
            max => (1 bsl 63) - 1,
            over => 1 bsl 63,
            under => -(1 bsl 63)
        }
    }),
    ?assertEqual(
        #{
            ~"Odd key" => ~"Odd value",
            ~"bin" => 1,
            ~"max" => (1 bsl 63) - 1,
            ~"over" => integer_to_binary(1 bsl 63),
            ~"under" => integer_to_binary(-(1 bsl 63))
        },
        D
    ).

ai_system_length_test_() ->
    Init = fun(System) -> element(1, vitnum_gakudan_audit:init(opts(#{ai_system => System}))) end,
    [
        ?_assertEqual(error, Init(~"")),
        ?_assertEqual(ok, Init(~"s")),
        ?_assertEqual(ok, Init(binary:copy(~"s", 255))),
        ?_assertEqual(error, Init(binary:copy(~"s", 256)))
    ].

commitment_key_length_test_() ->
    Init = fun(Key) -> element(1, vitnum_gakudan_audit:init(opts(#{content => {hashed, Key}}))) end,
    Env = fun(Value) ->
        os:putenv("VITNUM_CLIENT_TEST_SECRET", Value),
        try
            Init({env, "VITNUM_CLIENT_TEST_SECRET"})
        after
            os:unsetenv("VITNUM_CLIENT_TEST_SECRET")
        end
    end,
    [
        ?_assertEqual(error, Init(binary:copy(~"k", 15))),
        ?_assertEqual(ok, Init(binary:copy(~"k", 16))),
        ?_assertEqual(error, Env(lists:duplicate(15, $k))),
        ?_assertEqual(ok, Env(lists:duplicate(16, $k)))
    ].

a_receipt_file_may_be_a_binary_test() ->
    ?assertMatch(
        {ok, #{receipt_file := ~"/tmp/r.jsonl"}},
        vitnum_gakudan_audit:init(opts(#{receipt_file => ~"/tmp/r.jsonl"}))
    ).
