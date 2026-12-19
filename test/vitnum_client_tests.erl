-module(vitnum_client_tests).
-include_lib("eunit/include/eunit.hrl").

-define(KEY, ~"vtn_0123456789abcdefghijklmnopqrstuvwxyzABCDEFG").
-define(FAKE, vitnum_client_fake_http).
-define(RECEIPT,
    ~"{\"event_id\":\"e1\",\"sequence_num\":7,\"event_hash\":\"ab\",\"stream\":\"main\",\"content_mode\":\"hashed\"}"
).

client() ->
    {ok, C} = vitnum_client:new(#{url => ~"https://v.example/", key => ?KEY, http => ?FAKE}),
    C.

event() ->
    #{
        event_id => ~"e1",
        ai_system => ~"claims",
        kind => ~"model.call",
        occurred_at => 1797667200123456,
        payload_hash => binary:copy(~"a", 64)
    }.

sent_body(N) ->
    case lists:nth(N, ?FAKE:sent()) of
        {_Url, _Headers, Body, _Timeout} when is_binary(Body) -> json:decode(Body)
    end.

new_refuses_bad_options_test_() ->
    [
        ?_assertEqual({error, {invalid_option, url}}, vitnum_client:new(#{key => ?KEY})),
        ?_assertEqual(
            {error, {invalid_option, url}}, vitnum_client:new(#{url => ~"ftp://x", key => ?KEY})
        ),
        ?_assertEqual(
            {error, {invalid_option, key}}, vitnum_client:new(#{url => ~"https://x", key => ~"k"})
        ),
        ?_assertEqual(
            {error, {invalid_option, key}},
            vitnum_client:new(#{url => ~"https://x", key => <<"vtn_a b">>})
        ),
        ?_assertEqual(
            {error, {invalid_option, key}},
            vitnum_client:new(#{url => ~"https://x", key => {env, "VITNUM_CLIENT_UNSET_KEY"}})
        ),
        ?_assertEqual(
            {error, {invalid_option, timeout}},
            vitnum_client:new(#{url => ~"https://x", key => ?KEY, timeout => 0})
        ),
        ?_assertEqual(
            {error, {invalid_option, attempts}},
            vitnum_client:new(#{url => ~"https://x", key => ?KEY, attempts => -1})
        ),
        ?_assertEqual(
            {error, {invalid_option, http}},
            vitnum_client:new(#{url => ~"https://x", key => ?KEY, http => "m"})
        )
    ].

key_is_read_from_the_environment_test() ->
    os:putenv("VITNUM_CLIENT_TEST_KEY", binary_to_list(?KEY)),
    try
        ?assertMatch(
            {ok, #{key := ?KEY}},
            vitnum_client:new(#{url => ~"https://x", key => {env, "VITNUM_CLIENT_TEST_KEY"}})
        )
    after
        os:unsetenv("VITNUM_CLIENT_TEST_KEY")
    end.

a_stored_event_returns_its_receipt_test() ->
    ?FAKE:script([{ok, 201, [], ?RECEIPT}]),
    ?assertEqual(
        {ok, #{
            event_id => ~"e1",
            sequence_num => 7,
            event_hash => ~"ab",
            stream => ~"main",
            content_mode => ~"hashed"
        }},
        vitnum_client:send(client(), event())
    ),
    [{Url, Headers, _Body, Timeout}] = ?FAKE:sent(),
    ?assertEqual("https://v.example/v1/events", Url),
    ?assertEqual(
        {"authorization", "Bearer " ++ binary_to_list(?KEY)},
        lists:keyfind("authorization", 1, Headers)
    ),
    ?assertEqual(5000, Timeout),
    ?assertEqual(
        #{
            ~"event_id" => ~"e1",
            ~"ai_system" => ~"claims",
            ~"kind" => ~"model.call",
            ~"occurred_at" => ~"2026-12-19T08:00:00.123456Z",
            ~"payload_hash" => binary:copy(~"a", 64)
        },
        sent_body(1)
    ).

a_time_given_as_text_is_sent_as_it_is_test() ->
    ?FAKE:script([{ok, 200, [], ?RECEIPT}]),
    {ok, _} = vitnum_client:send(client(), (event())#{occurred_at => ~"2026-12-19T08:00:00Z"}),
    ?assertMatch(#{~"occurred_at" := ~"2026-12-19T08:00:00Z"}, sent_body(1)).

a_busy_server_gets_the_same_body_again_test() ->
    ?FAKE:script([
        {ok, 503, [{"retry-after", "0"}], ~""},
        {ok, 429, [{"retry-after", "0"}], ~""},
        {ok, 200, [], ?RECEIPT}
    ]),
    ?assertMatch({ok, #{sequence_num := 7}}, vitnum_client:send(client(), event())),
    [{_, _, B1, _}, {_, _, B2, _}, {_, _, B3, _}] = ?FAKE:sent(),
    ?assertEqual([B1, B1], [B2, B3]).

a_lost_connection_is_retried_test() ->
    ?FAKE:script([{error, closed}, {ok, 201, [], ?RECEIPT}]),
    ?assertMatch({ok, _}, vitnum_client:send(client(), event())).

attempts_run_out_test() ->
    ?FAKE:script(lists:duplicate(3, {ok, 503, [{"retry-after", "0"}], ~""})),
    ?assertEqual({error, {unavailable, {status, 503}}}, vitnum_client:send(client(), event())),
    ?assertEqual(3, length(?FAKE:sent())).

a_gateway_error_is_retried_test() ->
    {ok, C} = vitnum_client:new(#{url => ~"https://v", key => ?KEY, http => ?FAKE, attempts => 2}),
    ?FAKE:script([{ok, 502, [], ~""}, {error, timeout}]),
    ?assertEqual({error, {unavailable, timeout}}, vitnum_client:send(C, event())).

answers_that_are_not_retried_test_() ->
    Cases = [
        {{ok, 401, [], ~"{\"error\":\"unauthorized\"}"}, {error, unauthorized}},
        {{ok, 409, [], ~"{\"error\":\"event_id_conflict\"}"}, {error, event_id_conflict}},
        {
            {ok, 400, [],
                ~"{\"error\":\"invalid_event\",\"field\":\"kind\",\"code\":\"invalid_kind\"}"},
            {error, {invalid_event, ~"kind", ~"invalid_kind"}}
        },
        {
            {ok, 400, [], ~"{\"error\":\"malformed_json\"}"},
            {error, {refused, 400, ~"malformed_json"}}
        },
        {
            {ok, 403, [], ~"{\"error\":\"content_mode_not_allowed\"}"},
            {error, {refused, 403, ~"content_mode_not_allowed"}}
        },
        {{ok, 404, [], ~"not json"}, {error, {refused, 404, ~"unknown"}}},
        {{ok, 201, [], ~"{\"event_id\":\"e1\"}"}, {error, {unavailable, malformed_receipt}}},
        {{ok, 201, [], ~"[1]"}, {error, {unavailable, malformed_receipt}}}
    ],
    [
        ?_test(begin
            ?FAKE:script([Answer]),
            ?assertEqual(Expected, vitnum_client:send(client(), event())),
            ?assertEqual(1, length(?FAKE:sent()))
        end)
     || {Answer, Expected} <- Cases
    ].

optional_fields_are_sent_only_when_given_test() ->
    ?FAKE:script([{ok, 201, [], ?RECEIPT}]),
    Event = maps:remove(payload_hash, (event())#{trace_id => ~"t", payload => #{~"a" => 1}}),
    {ok, _} = vitnum_client:send(client(), Event),
    Body = sent_body(1),
    ?assertEqual({~"t", #{~"a" => 1}}, {maps:get(~"trace_id", Body), maps:get(~"payload", Body)}),
    ?assertNot(maps:is_key(~"payload_hash", Body)),
    ?assertNot(maps:is_key(~"parent_event_id", Body)).

commitment_is_hmac_sha256_test() ->
    ?assertEqual(
        ~"5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843",
        vitnum_client:commitment(~"Jefe", ~"what do ya want for nothing?")
    ).

answers_that_are_retried_test_() ->
    [
        ?_assertEqual({retry, {status, 502}, 250}, vitnum_client:answer({ok, 502, [], ~""})),
        ?_assertEqual({retry, {status, 504}, 250}, vitnum_client:answer({ok, 504, [], ~""})),
        ?_assertEqual({retry, closed, 250}, vitnum_client:answer({error, closed})),
        ?_assertEqual(
            {retry, {status, 503}, 1000},
            vitnum_client:answer({ok, 503, [{"retry-after", "1"}], ~""})
        ),
        ?_assertEqual({error, {refused, 505, ~"unknown"}}, vitnum_client:answer({ok, 505, [], ~""}))
    ].

retry_after_is_read_and_capped_test_() ->
    [
        ?_assertEqual(Wait, vitnum_client:wait(Headers))
     || {Headers, Wait} <- [
            {[{"retry-after", "0"}], 0},
            {[{"retry-after", "1"}], 1000},
            {[{"retry-after", "2"}], 2000},
            {[{"retry-after", "3"}], 2000},
            {[{"retry-after", "-1"}], 1000},
            {[{"retry-after", "soon"}], 1000},
            {[{"retry-after", ~"1"}], 1000},
            {[{"other", "1"}, {"retry-after", "1 "}], 1000},
            {[], 1000}
        ]
    ].

a_retry_waits_test() ->
    ?FAKE:script([{ok, 503, [{"retry-after", "1"}], ~""}, {ok, 201, [], ?RECEIPT}]),
    T0 = erlang:monotonic_time(millisecond),
    {ok, _} = vitnum_client:send(client(), event()),
    ?assert(erlang:monotonic_time(millisecond) - T0 >= 900).

a_negative_sequence_is_not_a_receipt_test() ->
    ?FAKE:script([{ok, 201, [], ~"{\"event_id\":\"e\",\"sequence_num\":-1,\"event_hash\":\"a\"}"}]),
    ?assertEqual({error, {unavailable, malformed_receipt}}, vitnum_client:send(client(), event())),
    ?FAKE:script([{ok, 201, [], ~"{\"event_id\":\"e\",\"sequence_num\":0,\"event_hash\":\"a\"}"}]),
    ?assertEqual(
        {ok, #{event_id => ~"e", sequence_num => 0, event_hash => ~"a"}},
        vitnum_client:send(client(), event())
    ).

key_characters_test_() ->
    New = fun(Key) -> element(1, vitnum_client:new(#{url => ~"https://x", key => Key})) end,
    [
        ?_assertEqual(error, New(<<"vtn_a", 31>>)),
        ?_assertEqual(error, New(<<"vtn_a", 127>>)),
        ?_assertEqual(ok, New(<<"vtn_a", 33, 126>>))
    ].

the_smallest_timeout_is_one_test() ->
    ?assertMatch(
        {ok, #{timeout := 1, attempts := 1}},
        vitnum_client:new(#{url => ~"https://x", key => ?KEY, timeout => 1, attempts => 1})
    ).
