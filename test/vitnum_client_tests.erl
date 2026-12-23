-module(vitnum_client_tests).
-include_lib("eunit/include/eunit.hrl").

-define(KEY, ~"vtn_0123456789abcdefghijklmnopqrstuvwxyzABCDEFG").
-define(FAKE, vitnum_client_fake_http).
-define(RECEIPT,
    ~"{\"event_id\":\"e1\",\"sequence_num\":7,\"event_hash\":\"e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855\",\"stream\":\"main\",\"content_mode\":\"hashed\"}"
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
        {_Url, _Headers, Body, _Opts} when is_binary(Body) -> json:decode(Body)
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
            vitnum_client:new(#{url => ~"https://x", key => ~"vtn_a b"})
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
        ),
        ?_assertEqual(
            {error, {invalid_option, http}},
            vitnum_client:new(#{url => ~"https://x", key => ?KEY, http => no_such_module})
        ),
        ?_assertEqual(
            {error, {invalid_option, http}},
            vitnum_client:new(#{url => ~"https://x", key => ?KEY, http => lists})
        ),
        ?_assertEqual(
            {error, {invalid_option, key}},
            vitnum_client:new(#{url => ~"https://x", key => {env, [foo]}})
        ),
        ?_assertEqual(
            {error, {invalid_option, deadline}},
            vitnum_client:new(#{url => ~"https://x", key => ?KEY, deadline => 0})
        ),
        ?_assertEqual(
            {error, {invalid_option, cacerts}},
            vitnum_client:new(#{url => ~"https://x", key => ?KEY, cacerts => [x]})
        ),
        ?_assertEqual(
            {error, {invalid_option, cacerts}},
            vitnum_client:new(#{url => ~"https://x", key => ?KEY, cacerts => []})
        )
    ].

urls_test_() ->
    New = fun(Url) -> element(1, vitnum_client:new(#{url => Url, key => ?KEY, http => ?FAKE})) end,
    [
        ?_assertEqual(ok, New(~"https://v.example")),
        ?_assertEqual(ok, New(~"https://v.example/base/")),
        ?_assertEqual(ok, New(~"http://localhost:4000")),
        ?_assertEqual(ok, New(~"http://127.0.0.1:4000")),
        ?_assertEqual(ok, New(~"http://[::1]:4000")),
        ?_assertEqual(error, New(~"http://v.example")),
        ?_assertEqual(error, New(~"https://user:pw@v.example")),
        ?_assertEqual(error, New(~"https://v.example/?a=1")),
        ?_assertEqual(error, New(~"https://v.example/#f")),
        ?_assertEqual(error, New(~"https://")),
        ?_assertEqual(error, New("https://v.example"))
    ].

a_base_path_keeps_its_path_without_the_slash_test() ->
    {ok, C} = vitnum_client:new(#{url => ~"https://v.example/base/", key => ?KEY, http => ?FAKE}),
    ?FAKE:script([{ok, 201, [], ?RECEIPT}]),
    {ok, _} = vitnum_client:send(C, event()),
    [{Url, _, _, _}] = ?FAKE:sent(),
    ?assertEqual("https://v.example/base/v1/events", Url).

a_loopback_url_loses_its_slash_test() ->
    {ok, C} = vitnum_client:new(#{url => ~"http://localhost:4000/", key => ?KEY, http => ?FAKE}),
    ?FAKE:script([{ok, 201, [], ?RECEIPT}]),
    {ok, _} = vitnum_client:send(C, event()),
    [{Url, _, _, _}] = ?FAKE:sent(),
    ?assertEqual("http://localhost:4000/v1/events", Url).

a_key_that_is_not_text_is_refused_test() ->
    ?assertEqual(
        {error, {invalid_option, key}}, vitnum_client:new(#{url => ~"https://x", key => 42})
    ).

key_is_read_from_the_environment_test() ->
    os:putenv("VITNUM_CLIENT_TEST_KEY", binary_to_list(?KEY)),
    try
        {ok, C} = vitnum_client:new(#{
            url => ~"https://x", key => {env, "VITNUM_CLIENT_TEST_KEY"}, http => ?FAKE
        }),
        ?assertMatch(#{key := {env, "VITNUM_CLIENT_TEST_KEY"}}, C),
        ?FAKE:script([{ok, 201, [], ?RECEIPT}]),
        {ok, _} = vitnum_client:send(C, event()),
        [{_, Headers, _, _}] = ?FAKE:sent(),
        ?assertEqual(
            {"authorization", "Bearer " ++ binary_to_list(?KEY)},
            lists:keyfind("authorization", 1, Headers)
        ),
        os:unsetenv("VITNUM_CLIENT_TEST_KEY"),
        ?FAKE:script([]),
        ?assertEqual({error, {unavailable, key_unavailable}}, vitnum_client:send(C, event())),
        ?assertEqual([], ?FAKE:sent())
    after
        os:unsetenv("VITNUM_CLIENT_TEST_KEY")
    end.

a_key_outside_latin1_is_refused_without_a_crash_test() ->
    os:putenv("VITNUM_CLIENT_TEST_KEY", "vtn_" ++ [8364]),
    try
        ?assertEqual(
            {error, {invalid_option, key}},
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
            event_hash => ~"e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
            stream => ~"main",
            content_mode => ~"hashed"
        }},
        vitnum_client:send(client(), event())
    ),
    [{Url, Headers, _Body, Opts}] = ?FAKE:sent(),
    ?assertEqual("https://v.example/v1/events", Url),
    ?assertEqual(
        {"authorization", "Bearer " ++ binary_to_list(?KEY)},
        lists:keyfind("authorization", 1, Headers)
    ),
    ?assertEqual(#{timeout => 5000, cacerts => system}, Opts),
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
    ?assertEqual({error, {unavailable, status_503}}, vitnum_client:send(client(), event())),
    ?assertEqual(3, length(?FAKE:sent())).

a_gateway_error_is_retried_test() ->
    {ok, C} = vitnum_client:new(#{url => ~"https://v", key => ?KEY, http => ?FAKE, attempts => 2}),
    ?FAKE:script([{ok, 502, [], ~""}, {error, timeout}]),
    ?assertEqual({error, {unavailable, timeout, timeout}}, vitnum_client:send(C, event())).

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
    ?assertNot(maps:is_key(~"parent_event_id", Body)),
    ?assertNot(maps:is_key(~"commitment_scheme", Body)).

a_commitment_scheme_is_sent_with_its_hash_test() ->
    ?FAKE:script([{ok, 201, [], ?RECEIPT}]),
    {ok, _} = vitnum_client:send(client(), (event())#{commitment_scheme => ~"jcs-hmac-sha256-v1"}),
    ?assertEqual(~"jcs-hmac-sha256-v1", maps:get(~"commitment_scheme", sent_body(1))).

the_commitment_scheme_names_commitment_of_test() ->
    ?assertEqual(~"jcs-hmac-sha256-v1", vitnum_client:commitment_scheme()).

a_commitment_scheme_without_a_hash_is_refused_test() ->
    ?FAKE:script([]),
    Bare = maps:remove(payload_hash, (event())#{commitment_scheme => ~"jcs-hmac-sha256-v1"}),
    ?assertError(badarg, vitnum_client:send(client(), Bare)),
    ?assertError(badarg, vitnum_client:send(client(), Bare#{payload => #{}})),
    ?assertEqual([], ?FAKE:sent()).

commitment_is_hmac_sha256_test() ->
    ?assertEqual(
        ~"60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54",
        vitnum_client:commitment(
            binary:copy(<<16#aa>>, 131), ~"Test Using Larger Than Block-Size Key - Hash Key First"
        )
    ).

a_short_commitment_key_is_refused_test_() ->
    [
        ?_assertError(function_clause, vitnum_client:commitment(binary:copy(~"k", 31), ~"x")),
        ?_assertMatch(<<_:64/binary>>, vitnum_client:commitment(binary:copy(~"k", 32), ~"x"))
    ].

answers_that_are_retried_test_() ->
    Waits = fun(Answer, Reason, Base) ->
        [
            ?_assertMatch({retry, Reason, W} when W > Base andalso W =< Base + 250, Answer)
         || _ <- lists:seq(1, 20)
        ]
    end,
    lists:append([
        Waits(vitnum_client:answer({ok, 502, [], ~""}), {unavailable, status_502}, 250),
        Waits(vitnum_client:answer({ok, 504, [], ~""}), {unavailable, status_504}, 250),
        Waits(vitnum_client:answer({error, closed}), {unavailable, connection, closed}, 250),
        Waits(
            vitnum_client:answer(
                {error, {failed_connect, [{to_address, x}, {inet, [inet], timeout}]}}
            ),
            {unavailable, timeout, {failed_connect, [{to_address, x}, {inet, [inet], timeout}]}},
            250
        ),
        Waits(
            vitnum_client:answer({ok, 503, [{"retry-after", "1"}], ~""}),
            {unavailable, status_503},
            1000
        ),
        Waits(
            vitnum_client:answer({ok, 429, [{"retry-after", "2"}], ~""}),
            {unavailable, status_429},
            2000
        ),
        [
            ?_assertEqual(
                {error, {unavailable, status_503}},
                vitnum_client:answer({ok, 503, [{"retry-after", "3"}], ~""})
            ),
            ?_assertEqual(
                {error, {refused, 505, ~"unknown"}}, vitnum_client:answer({ok, 505, [], ~""})
            ),
            ?_assertEqual(
                {error, {refused, 307, ~"unknown"}}, vitnum_client:answer({ok, 307, [], ~""})
            ),
            ?_assertEqual(
                {error, {unavailable, config, profile_not_started}},
                vitnum_client:answer({error, profile_not_started})
            ),
            ?_assertEqual(
                {error, {unavailable, config, cacerts_unavailable}},
                vitnum_client:answer({error, cacerts_unavailable})
            ),
            ?_assertEqual(
                {error, {unavailable, connection, {unexpected_response, 4}}},
                vitnum_client:answer({error, {unexpected_response, x}})
            ),
            ?_assertMatch(
                {error, {unavailable, tls, {failed_connect, _}}},
                vitnum_client:answer(
                    {error, {failed_connect, [{to_address, x}, {inet, [inet], {tls_alert, x}}]}}
                )
            ),
            ?_assertMatch(
                {retry, {unavailable, connection, {failed_connect, _}}, _},
                vitnum_client:answer(
                    {error, {failed_connect, [{to_address, x}, {inet, [inet], econnrefused}]}}
                )
            )
        ]
    ]).

the_deadline_stops_retries_test() ->
    {ok, C} = vitnum_client:new(#{
        url => ~"https://v", key => ?KEY, http => ?FAKE, attempts => 5, deadline => 800
    }),
    ?FAKE:script(lists:duplicate(5, {ok, 503, [{"retry-after", "1"}], ~""})),
    T0 = erlang:monotonic_time(millisecond),
    ?assertEqual({error, {unavailable, status_503}}, vitnum_client:send(C, event())),
    ?assertEqual(1, length(?FAKE:sent())),
    ?assert(erlang:monotonic_time(millisecond) - T0 < 500).

an_attempt_gets_only_the_time_left_test() ->
    {ok, C} = vitnum_client:new(#{
        url => ~"https://v", key => ?KEY, http => ?FAKE, timeout => 5000, deadline => 1200
    }),
    ?FAKE:script([{ok, 201, [], ?RECEIPT}]),
    {ok, _} = vitnum_client:send(C, event()),
    [{_, _, _, #{timeout := T}}] = ?FAKE:sent(),
    ?assert(T =< 1200 andalso T > 1000).

retry_after_is_read_test_() ->
    [
        ?_assertEqual(Wait, vitnum_client:wait(Headers))
     || {Headers, Wait} <- [
            {[{"retry-after", "0"}], 0},
            {[{"retry-after", "1"}], 1000},
            {[{"retry-after", "2"}], 2000},
            {[{"retry-after", "3"}], 3000},
            {[{"retry-after", "60"}], 60000},
            {[{"retry-after", "-1"}], 1000},
            {[{"retry-after", "soon"}], 1000},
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
    ?FAKE:script([
        {ok, 201, [],
            ~"{\"event_id\":\"e1\",\"sequence_num\":-1,\"event_hash\":\"e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855\"}"}
    ]),
    ?assertEqual({error, {unavailable, malformed_receipt}}, vitnum_client:send(client(), event())),
    ?FAKE:script([
        {ok, 201, [],
            ~"{\"event_id\":\"e1\",\"sequence_num\":0,\"event_hash\":\"e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855\"}"}
    ]),
    ?assertEqual(
        {ok, #{
            event_id => ~"e1",
            sequence_num => 0,
            event_hash => ~"e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        }},
        vitnum_client:send(client(), event())
    ).

key_characters_test_() ->
    New = fun(Key) -> element(1, vitnum_client:new(#{url => ~"https://x", key => Key})) end,
    [
        ?_assertEqual(error, New(<<"vtn_a", 31>>)),
        ?_assertEqual(error, New(<<"vtn_a", 127>>)),
        ?_assertEqual(ok, New(<<"vtn_a", 33, 126>>))
    ].

defaults_test() ->
    ?assertMatch(
        {ok, #{timeout := 5000, attempts := 3, deadline := 10000, cacerts := system}},
        vitnum_client:new(#{url => ~"https://x", key => ?KEY})
    ).

the_smallest_timeout_is_one_test() ->
    ?assertMatch(
        {ok, #{timeout := 1, attempts := 1}},
        vitnum_client:new(#{url => ~"https://x", key => ?KEY, timeout => 1, attempts => 1})
    ).

vectors() ->
    {ok, Bin} = file:read_file(filename:join(filename:dirname(?FILE), "vectors.json")),
    case json:decode(Bin) of
        #{} = Vectors -> Vectors
    end.

canonical_matches_the_shared_vectors_test_() ->
    #{~"jcs" := Cases, ~"jcs_commitment_key_hex" := KeyHex} = vectors(),
    Key = binary:decode_hex(KeyHex),
    [
        ?_assertEqual(
            {Canonical, Commitment},
            {
                vitnum_client:canonical(json:decode(Input)),
                vitnum_client:commitment_of(Key, json:decode(Input))
            }
        )
     || #{~"input" := Input, ~"canonical" := Canonical, ~"commitment" := Commitment} <- Cases
    ].

hmac_matches_the_shared_vectors_test_() ->
    #{~"hmac_sha256" := Cases} = vectors(),
    [
        ?_assertEqual(Hex, vitnum_client:commitment(binary:decode_hex(KeyHex), Data))
     || #{~"key_hex" := KeyHex, ~"data" := Data, ~"hex" := Hex} <- Cases
    ].

occurred_at_matches_the_shared_vectors_test_() ->
    #{~"rfc3339" := Cases} = vectors(),
    [
        ?_test(begin
            ?FAKE:script([{ok, 201, [], ?RECEIPT}]),
            {ok, _} = vitnum_client:send(client(), (event())#{occurred_at => Micros}),
            ?assertEqual(Text, maps:get(~"occurred_at", sent_body(1)))
        end)
     || #{~"unix_micros" := Micros, ~"text" := Text} <- Cases
    ].

canonical_refuses_what_json_cannot_hold_test_() ->
    Refused = [
        9007199254740992,
        -9007199254740992,
        <<16#ff>>,
        <<16#ed, 16#a0, 16#80>>,
        #{<<16#ff>> => 1},
        #{key => 1},
        undefined,
        {1, 2},
        self(),
        erlang:apply(erlang, '++', [[1], 2])
    ],
    [?_assertError(badarg, erlang:apply(vitnum_client, canonical, [Value])) || Value <- Refused].

canonical_writes_numbers_and_strings_like_javascript_test_() ->
    Cases = [
        {0.0, ~"0"},
        {-0.0, ~"0"},
        {4.0, ~"4"},
        {-1.5, ~"-1.5"},
        {1.0e21, ~"1e+21"},
        {1.0e20, ~"100000000000000000000"},
        {1.0e-6, ~"0.000001"},
        {1.0e-7, ~"1e-7"},
        {1.25e-7, ~"1.25e-7"},
        {123.456, ~"123.456"},
        {9007199254740991, ~"9007199254740991"},
        {<<"a\"\\/", 8, 12, 0, 31, 127>>, <<"\"a\\\"\\\\/\\b\\f\\u0000\\u001f", 127, "\"">>},
        {[], ~"[]"},
        {#{}, ~"{}"}
    ],
    [?_assertEqual(Text, vitnum_client:canonical(Value)) || {Value, Text} <- Cases].

payload_and_payload_hash_together_are_refused_test() ->
    ?FAKE:script([]),
    ?assertError(badarg, vitnum_client:send(client(), (event())#{payload => #{}})),
    ?assertEqual([], ?FAKE:sent()).

the_user_agent_carries_the_version_test() ->
    _ = application:load(vitnum_client),
    Vsn =
        case application:get_key(vitnum_client, vsn) of
            {ok, V} when is_list(V) -> V
        end,
    ?FAKE:script([{ok, 201, [], ?RECEIPT}]),
    {ok, _} = vitnum_client:send(client(), event()),
    [{_Url, Headers, _Body, _Opts}] = ?FAKE:sent(),
    ?assertEqual({"user-agent", "vitnum-erlang/" ++ Vsn}, lists:keyfind("user-agent", 1, Headers)).

every_control_character_is_escaped_in_lowercase_test_() ->
    Short = #{8 => ~"\\b", 9 => ~"\\t", 10 => ~"\\n", 12 => ~"\\f", 13 => ~"\\r"},
    [
        ?_assertEqual(
            <<
                $",
                (maps:get(C, Short, <<"\\u00", (binary:encode_hex(<<C>>, lowercase))/binary>>))/binary,
                $"
            >>,
            vitnum_client:canonical(<<C>>)
        )
     || C <- lists:seq(0, 31)
    ].

escapes_between_runs_keep_the_runs_test() ->
    ?assertEqual(
        <<"\"ab\\\"cd\\u0001\\\\ef\"">>,
        vitnum_client:canonical(<<"ab\"cd", 1, "\\ef">>)
    ).

long_strings_are_canonical_in_linear_time_test_() ->
    {timeout, 60, fun() ->
        Ascii = binary:copy(~"a", 10_000_000),
        Control = binary:copy(<<1>>, 1_000_000),
        T0 = erlang:monotonic_time(microsecond),
        Out = vitnum_client:canonical(Ascii),
        T1 = erlang:monotonic_time(microsecond),
        _ = vitnum_client:canonical(Control),
        T2 = erlang:monotonic_time(microsecond),
        ?assertEqual(10_000_002, byte_size(Out)),
        ?assert(T1 - T0 < 1_000_000),
        ?assert(T2 - T1 < 2_000_000)
    end}.

an_unparsable_answer_is_not_retried_and_keeps_its_bytes_out_test() ->
    ?assertEqual(
        {error, {unavailable, connection, {could_not_parse_as_http, 4}}},
        vitnum_client:answer({error, {could_not_parse_as_http, ~"junk"}})
    ).

retry_after_is_whole_seconds_only_test_() ->
    Wait = fun(Value) -> vitnum_client:wait([{"retry-after", Value}]) end,
    [
        ?_assertEqual(1000, Wait("1")),
        ?_assertEqual(2000, Wait(" 2 ")),
        ?_assertEqual(0, Wait("0")),
        ?_assertEqual(1000, Wait("+2")),
        ?_assertEqual(1000, Wait("-0")),
        ?_assertEqual(1000, Wait("1.5")),
        ?_assertEqual(1000, Wait("")),
        ?_assertEqual(1000, Wait("Fri, 19 Dec 2026 10:00:00 GMT"))
    ].

server_text_is_kept_only_as_a_short_label_test_() ->
    Long = binary:copy(~"x", 65),
    Answer = fun(Map) ->
        vitnum_client:answer({ok, 400, [], iolist_to_binary(json:encode(Map))})
    end,
    [
        ?_assertEqual(
            {error, {invalid_event, ~"kind", ~"unknown"}},
            Answer(#{~"error" => ~"invalid_event", ~"field" => ~"kind", ~"code" => ~"bad\ncode"})
        ),
        ?_assertEqual(
            {error, {refused, 400, ~"unknown"}},
            Answer(#{~"error" => ~"invalid_event", ~"field" => Long, ~"code" => ~"c"})
        ),
        ?_assertEqual(
            {error, {invalid_event, binary:copy(~"x", 64), ~"c"}},
            Answer(#{
                ~"error" => ~"invalid_event", ~"field" => binary:copy(~"x", 64), ~"code" => ~"c"
            })
        ),
        ?_assertEqual(
            {error, {refused, 418, ~"unknown"}},
            vitnum_client:answer({ok, 418, [], ~"{\"error\":\"\"}"})
        ),
        ?_assertEqual(
            {error, {refused, 418, ~"unknown"}},
            vitnum_client:answer({ok, 418, [], ~"{\"error\":\"tea pot\"}"})
        )
    ].

nesting_is_limited_to_a_thousand_levels_test_() ->
    [
        ?_assertEqual(
            binary:copy(~"[", 1000), binary:part(vitnum_client:canonical(nest(1000)), 0, 1000)
        ),
        ?_assertError(badarg, vitnum_client:canonical(nest(1001)))
    ].

nest(1) -> [];
nest(Levels) -> [nest(Levels - 1)].

nesting_counts_arrays_and_objects_not_the_value_inside_test_() ->
    [
        ?_assertEqual(
            <<(binary:copy(~"[", 1000))/binary, "1", (binary:copy(~"]", 1000))/binary>>,
            vitnum_client:canonical(arrays(1000, 1))
        ),
        ?_assertError(badarg, vitnum_client:canonical(arrays(1001, 1))),
        ?_assertEqual(
            <<(binary:copy(~"{\"a\":", 1000))/binary, "1", (binary:copy(~"}", 1000))/binary>>,
            vitnum_client:canonical(objects(1000, 1))
        ),
        ?_assertError(badarg, vitnum_client:canonical(objects(1001, 1)))
    ].

arrays(0, Leaf) -> Leaf;
arrays(Levels, Leaf) -> [arrays(Levels - 1, Leaf)].

objects(0, Leaf) -> Leaf;
objects(Levels, Leaf) -> #{~"a" => objects(Levels - 1, Leaf)}.

labels_are_printable_ascii_from_bang_to_tilde_test_() ->
    Answer = fun(Code) ->
        vitnum_client:answer({ok, 418, [], iolist_to_binary(json:encode(#{~"error" => Code}))})
    end,
    [
        ?_assertEqual({error, {refused, 418, ~"!~"}}, Answer(~"!~")),
        ?_assertEqual({error, {refused, 418, ~"unknown"}}, Answer(<<"a", 127>>)),
        ?_assertEqual({error, {refused, 418, ~"unknown"}}, Answer(~" a"))
    ].

a_receipt_must_be_for_the_event_sent_test_() ->
    Receipt = fun(Fields) ->
        Base = #{
            ~"event_id" => ~"e1",
            ~"sequence_num" => 7,
            ~"event_hash" => ~"e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        },
        ?FAKE:script([{ok, 201, [], iolist_to_binary(json:encode(maps:merge(Base, Fields)))}]),
        vitnum_client:send(client(), event())
    end,
    Malformed = {error, {unavailable, malformed_receipt}},
    [
        ?_assertEqual(Malformed, Receipt(#{~"event_id" => ~"e2"})),
        ?_assertEqual(
            Malformed,
            Receipt(#{
                ~"event_hash" => string:uppercase(
                    ~"e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
                )
            })
        ),
        ?_assertEqual(Malformed, Receipt(#{~"event_hash" => binary:copy(~"a", 63)})),
        ?_assertEqual(Malformed, Receipt(#{~"event_hash" => binary:copy(~"a", 65)})),
        ?_assertEqual(Malformed, Receipt(#{~"stream" => <<"ma", 10, "in">>})),
        ?_assertEqual(Malformed, Receipt(#{~"content_mode" => binary:copy(~"x", 65)})),
        ?_assertEqual(Malformed, Receipt(#{~"stream" => 1})),
        ?_assertMatch(
            {ok, #{content_mode := _}}, Receipt(#{~"content_mode" => binary:copy(~"x", 64)})
        ),
        ?_assertEqual(
            {ok, #{
                event_id => ~"e1",
                sequence_num => 7,
                event_hash => ~"e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
            }},
            Receipt(#{~"stream" => null})
        )
    ].

server_bytes_in_a_transport_error_become_a_size_test_() ->
    Version = lists:duplicate(100000, $x),
    [
        ?_assertMatch(
            {retry, {unavailable, connection, {invalid_version, Size}}, _} when is_integer(Size),
            vitnum_client:answer({error, {invalid_version, Version}})
        ),
        ?_assertMatch(
            {retry, {unavailable, connection, unknown}, _},
            vitnum_client:answer({error, Version})
        ),
        ?_assertMatch(
            {error, {unavailable, tls, {failed_connect, _}}},
            vitnum_client:answer(
                {error,
                    {failed_connect, [
                        {to_address, {"v.example", 443}}, {inet, [inet], {tls_alert, x}}
                    ]}}
            )
        )
    ].

an_injected_http_module_keeps_only_the_error_tag_test() ->
    Secret = {headers, [{"authorization", "Bearer " ++ binary_to_list(?KEY)}]},
    ?FAKE:script([
        {error, {econnreset, Secret}}, {error, {econnreset, Secret}}, {error, {econnreset, Secret}}
    ]),
    ?assertEqual(
        {error, {unavailable, connection, econnreset}}, vitnum_client:send(client(), event())
    ),
    ?FAKE:script([{error, "Bearer " ++ binary_to_list(?KEY)} || _ <- lists:seq(1, 3)]),
    ?assertEqual(
        {error, {unavailable, connection, unknown}}, vitnum_client:send(client(), event())
    ).

a_malformed_event_keeps_its_content_out_of_the_stacktrace_test_() ->
    Secret = ~"never-in-a-crash-report",
    Event = maps:remove(payload_hash, (event())#{payload => #{~"ssn" => Secret}}),
    [
        ?_test(begin
            ?FAKE:script([]),
            try vitnum_client:send(client(), maps:remove(Key, Event)) of
                _ -> error(not_refused)
            catch
                error:badarg:Stack ->
                    ?assertEqual(nomatch, binary:match(term_to_binary(Stack), Secret)),
                    ?assertEqual([], ?FAKE:sent())
            end
        end)
     || Key <- [event_id, ai_system, kind, occurred_at]
    ].

a_conflict_names_its_code_test_() ->
    Answer = fun(Body) -> vitnum_client:answer({ok, 409, [], Body}) end,
    [
        ?_assertEqual({error, event_id_conflict}, Answer(~"{\"error\":\"event_id_conflict\"}")),
        ?_assertEqual({error, event_id_conflict}, Answer(~"")),
        ?_assertEqual(
            {error, {refused, 409, ~"source_closed"}}, Answer(~"{\"error\":\"source_closed\"}")
        ),
        ?_assertEqual(
            {error, {refused, 409, ~"source_seq_conflict"}},
            Answer(~"{\"error\":\"source_seq_conflict\"}")
        )
    ].

a_receipt_carries_the_heartbeat_interval_test_() ->
    Receipt = fun(Interval) ->
        Body = #{
            ~"event_id" => ~"e",
            ~"sequence_num" => 1,
            ~"event_hash" => binary:copy(~"ab", 32),
            ~"heartbeat_interval" => Interval
        },
        vitnum_client:answer({ok, 201, [], iolist_to_binary(json:encode(Body))})
    end,
    [
        ?_assertMatch({ok, #{heartbeat_interval := 60}}, Receipt(60)),
        ?_assertMatch({ok, #{heartbeat_interval := 1}}, Receipt(1)),
        ?_assertMatch({ok, #{heartbeat_interval := 86400}}, Receipt(86400)),
        ?_assertMatch({ok, #{heartbeat_interval := null}}, Receipt(null)),
        ?_assertEqual({error, {unavailable, malformed_receipt}}, Receipt(0)),
        ?_assertEqual({error, {unavailable, malformed_receipt}}, Receipt(86401)),
        ?_assertEqual({error, {unavailable, malformed_receipt}}, Receipt(~"60"))
    ].
