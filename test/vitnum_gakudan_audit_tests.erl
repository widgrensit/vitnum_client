-module(vitnum_gakudan_audit_tests).
-include_lib("eunit/include/eunit.hrl").
-include_lib("kernel/include/file.hrl").

-define(KEY, ~"vtn_0123456789abcdefghijklmnopqrstuvwxyzABCDEFG").
-define(FAKE, vitnum_client_fake_http).
-define(SECRET, ~"0123456789abcdef0123456789abcdef").
-define(RECEIPT,
    ~"{\"event_id\":\"@sent@\",\"sequence_num\":1,\"event_hash\":\"e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855\"}"
).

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
        [{_Url, _Headers, Body, _Opts}] when is_binary(Body) -> json:decode(Body)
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
            ~"event_id" := <<"gk-", _:40/binary>>,
            ~"occurred_at" := _
        },
        Body
    ).

the_event_id_is_random_test() ->
    State = state(#{}),
    Id = fun(Event) ->
        ?FAKE:script([{ok, 201, [], ?RECEIPT}]),
        ok = vitnum_gakudan_audit:record(State, Event),
        maps:get(~"event_id", sent())
    end,
    ?assertNotEqual(Id(event()), Id(event())),
    Canonical = vitnum_gakudan_audit:commitment_input(event()),
    Hex = binary:encode_hex(crypto:hash(sha256, Canonical), lowercase),
    ?assertNotEqual(<<"gk-", (binary:part(Hex, 0, 40))/binary>>, Id(event())).

hashed_content_is_an_hmac_of_canonical_json_test() ->
    ?FAKE:script([{ok, 201, [], ?RECEIPT}]),
    ok = vitnum_gakudan_audit:record(state(#{content => {hashed, ?SECRET}}), event()),
    Canonical =
        ~"{\"detail\":{\"a\":\"x\",\"b\":1},\"run_id\":\"r1\",\"timestamp\":1797667200123,\"type\":\"run_started\"}",
    Body = sent(),
    ?assertEqual(vitnum_client:commitment(?SECRET, Canonical), maps:get(~"payload_hash", Body)),
    ?assertEqual(~"jcs-hmac-sha256-v1", maps:get(~"commitment_scheme", Body)),
    ?assertNot(maps:is_key(~"payload", Body)).

a_commitment_key_is_read_from_the_environment_for_each_event_test() ->
    os:putenv("VITNUM_CLIENT_TEST_SECRET", binary_to_list(base64:encode(?SECRET))),
    try
        Ref = {env, "VITNUM_CLIENT_TEST_SECRET"},
        {ok, State} = vitnum_gakudan_audit:init(opts(#{content => {hashed, Ref}})),
        ?assertMatch(#{content := {hashed, Ref}}, State),
        ?FAKE:script([{ok, 201, [], ?RECEIPT}]),
        ok = vitnum_gakudan_audit:record(State, event()),
        ?assertEqual(
            vitnum_client:commitment(?SECRET, vitnum_gakudan_audit:commitment_input(event())),
            maps:get(~"payload_hash", sent())
        ),
        os:unsetenv("VITNUM_CLIENT_TEST_SECRET"),
        ?FAKE:script([]),
        ?assertEqual(
            {error, {unavailable, commitment_key_unavailable}},
            vitnum_gakudan_audit:record(State, event())
        ),
        ?assertEqual([], ?FAKE:sent())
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
    ),
    ?assertNot(maps:is_key(~"commitment_scheme", sent())).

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
            ~"raw" := #{~"$bytes" := ~"/w=="},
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
    File = temp_file(),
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
    File = temp_file(),
    try
        State = state(#{receipt_file => File}),
        ok = file:change_mode(File, 8#400),
        ?FAKE:script([{ok, 201, [], ?RECEIPT}]),
        ?assertEqual(ok, vitnum_gakudan_audit:record(State, event()))
    after
        file:delete(File)
    end.

a_receipt_file_that_cannot_be_created_is_refused_test() ->
    ?assertEqual(
        {error, {invalid_option, receipt_file}},
        vitnum_gakudan_audit:init(opts(#{receipt_file => "/nonexistent-dir-vitnum/r.jsonl"}))
    ).

a_new_receipt_file_is_private_test() ->
    File = temp_file(),
    try
        _ = state(#{receipt_file => File}),
        {ok, #file_info{mode = Mode}} = file:read_file_info(File),
        true = is_integer(Mode),
        ?assertEqual(8#600, Mode band 8#777)
    after
        file:delete(File)
    end.

temp_file() ->
    File = filename:join(
        filename:basedir(user_cache, "vitnum_client_tests"),
        os:getpid() ++ "-" ++ binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(8))) ++
            ".jsonl"
    ),
    ok = filelib:ensure_dir(File),
    File.

run_ids_must_fit_the_server_test_() ->
    Record = fun(RunId) ->
        ?FAKE:script([{ok, 201, [], ?RECEIPT}]),
        vitnum_gakudan_audit:record(state(#{}), (event())#{run_id => RunId})
    end,
    [
        ?_assertEqual(ok, Record(binary:copy(~"r", 255))),
        ?_assertEqual(ok, Record(~"r")),
        ?_assertEqual(ok, Record(<<"r", 32>>)),
        ?_assertEqual({error, {invalid_event, run_id}}, Record(<<"r", 31>>)),
        ?_assertEqual({error, {invalid_event, run_id}}, Record(binary:copy(~"r", 256))),
        ?_assertEqual({error, {invalid_event, run_id}}, Record(~"")),
        ?_assertEqual({error, {invalid_event, run_id}}, Record(<<"r", 10>>)),
        ?_assertEqual({error, {invalid_event, run_id}}, Record(<<"r", 127>>)),
        ?_assertEqual({error, {invalid_event, run_id}}, Record(r1))
    ].

keys_that_would_collide_are_refused_test_() ->
    Record = fun(Detail) ->
        ?FAKE:script([{ok, 201, [], ?RECEIPT}]),
        vitnum_gakudan_audit:record(state(#{content => full}), (event())#{detail => Detail})
    end,
    [
        ?_assertMatch({error, {ambiguous_event, _}}, Record(#{k => 1, ~"k" => 2})),
        ?_assertMatch({error, {ambiguous_event, _}}, Record(#{~"$bytes" => ~"/w=="})),
        ?_assertEqual(ok, Record(#{k => 1, ~"j" => 2}))
    ].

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
            max => (1 bsl 53) - 1,
            over => 1 bsl 53,
            under => -(1 bsl 53),
            min => 1 - (1 bsl 53)
        }
    }),
    ?assertEqual(
        #{
            ~"Odd key" => ~"Odd value",
            ~"bin" => 1,
            ~"max" => (1 bsl 53) - 1,
            ~"over" => integer_to_binary(1 bsl 53),
            ~"under" => integer_to_binary(-(1 bsl 53)),
            ~"min" => 1 - (1 bsl 53)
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
    Base64 = fun(N) -> binary_to_list(base64:encode(binary:copy(~"k", N))) end,
    [
        ?_assertEqual(error, Init(binary:copy(~"k", 31))),
        ?_assertEqual(ok, Init(binary:copy(~"k", 32))),
        ?_assertEqual(error, Env(Base64(31))),
        ?_assertEqual(ok, Env(Base64(32))),
        ?_assertEqual(error, Env("not base64 at all!")),
        ?_assertEqual(error, Env([8364 | Base64(32)]))
    ].

a_receipt_file_may_be_a_binary_test() ->
    File =
        case unicode:characters_to_binary(temp_file()) of
            Bin when is_binary(Bin) -> Bin
        end,
    try
        ?assertMatch(
            {ok, #{receipt_file := File}},
            vitnum_gakudan_audit:init(opts(#{receipt_file => File}))
        )
    after
        file:delete(File)
    end.

an_existing_receipt_file_is_kept_test() ->
    File = temp_file(),
    ok = file:write_file(File, ~"old\n"),
    try
        ?assertMatch(
            {ok, #{receipt_file := File}}, vitnum_gakudan_audit:init(opts(#{receipt_file => File}))
        ),
        ?assertEqual({ok, ~"old\n"}, file:read_file(File))
    after
        file:delete(File)
    end.

record_never_raises_test_() ->
    Details = [
        #{<<255>> => 1},
        #{reason => improper(~"a", ~"b")},
        #{reason => improper(a, b)},
        #{nested => #{<<16#C3>> => improper(1, 2)}}
    ],
    [
        ?_assertMatch(ok, record_with(Content, Detail))
     || Content <- [none, full, {hashed, ?SECRET}], Detail <- Details
    ].

an_invalid_utf8_run_id_is_refused_test() ->
    ?FAKE:script([{ok, 201, [], ?RECEIPT}]),
    ?assertEqual(
        {error, {invalid_event, run_id}},
        vitnum_gakudan_audit:record(state(#{}), (event())#{run_id => <<"r", 255>>})
    ).

odd_keys_and_lists_are_printed_test() ->
    #{~"detail" := D} = vitnum_gakudan_audit:payload(#{
        detail => #{<<255>> => 1, reason => improper(~"a", ~"b")}
    }),
    ?assertEqual(
        #{
            unicode:characters_to_binary("<<\"\x{ff}\">>") => 1,
            ~"reason" => ~"[<<\"a\">>|<<\"b\">>]"
        },
        D
    ).

record_with(Content, Detail) ->
    ?FAKE:script([{ok, 201, [], ?RECEIPT}]),
    vitnum_gakudan_audit:record(
        state(#{content => Content}), (event())#{type => run_interrupted, detail => Detail}
    ).

improper(Head, Tail) ->
    erlang:apply(erlang, '++', [[Head], Tail]).

an_event_that_breaks_the_mapping_is_an_error_test_() ->
    Record = fun(Event) ->
        ?FAKE:script([{ok, 201, [], ?RECEIPT}]),
        vitnum_gakudan_audit:record(state(#{}), Event)
    end,
    [
        ?_assertEqual(
            {error, {invalid_event, unencodable}}, Record((event())#{timestamp => ~"soon"})
        ),
        ?_assertEqual({error, {invalid_event, unencodable}}, Record((event())#{type => ~"x"}))
    ].

numbers_are_hashed_in_the_shared_canonical_form_test() ->
    ?FAKE:script([{ok, 201, [], ?RECEIPT}]),
    Event = (event())#{detail => #{cost => 1.0e21, ratio => 4.0, big => 1 bsl 60}},
    ok = vitnum_gakudan_audit:record(state(#{content => {hashed, ?SECRET}}), Event),
    Canonical =
        ~"{\"detail\":{\"big\":\"1152921504606846976\",\"cost\":1e+21,\"ratio\":4},\"run_id\":\"r1\",\"timestamp\":1797667200123,\"type\":\"run_started\"}",
    ?assertEqual(Canonical, vitnum_gakudan_audit:commitment_input(Event)),
    ?assertEqual(vitnum_client:commitment(?SECRET, Canonical), maps:get(~"payload_hash", sent())).

an_oversized_event_is_refused_before_sending_test_() ->
    Big = (event())#{detail => #{text => binary:copy(~"a", 1_100_000)}},
    [
        ?_test(begin
            ?FAKE:script([]),
            ?assertEqual(
                {error, {invalid_event, too_large}},
                vitnum_gakudan_audit:record(state(#{content => Content}), Big)
            ),
            ?assertEqual([], ?FAKE:sent())
        end)
     || Content <- [full, {hashed, ?SECRET}]
    ].

an_event_of_exactly_1_mib_is_sent_test() ->
    Empty = (event())#{detail => #{text => ~""}},
    Fill = 1048576 - erlang:external_size(Empty),
    Exact = Empty#{detail => #{text => binary:copy(~"a", Fill)}},
    Over = Empty#{detail => #{text => binary:copy(~"a", Fill + 1)}},
    ?assertEqual(1048576, erlang:external_size(Exact)),
    ?FAKE:script([{ok, 201, [], ?RECEIPT}]),
    ?assertEqual(ok, vitnum_gakudan_audit:record(state(#{content => {hashed, ?SECRET}}), Exact)),
    ?FAKE:script([]),
    ?assertEqual(
        {error, {invalid_event, too_large}},
        vitnum_gakudan_audit:record(state(#{content => {hashed, ?SECRET}}), Over)
    ).

a_source_takes_the_place_of_the_transport_test_() ->
    Opts = #{ai_system => ~"claims", source => claims_source},
    [
        ?_assertMatch(
            {ok, #{client := claims_source, ai_system := ~"claims"}},
            vitnum_gakudan_audit:init(Opts)
        ),
        ?_assertEqual(
            {error, {invalid_option, url}}, vitnum_gakudan_audit:init(Opts#{url => ~"https://v"})
        ),
        ?_assertEqual(
            {error, {invalid_option, http}}, vitnum_gakudan_audit:init(Opts#{http => ?FAKE})
        ),
        ?_assertEqual(
            {error, {invalid_option, source}}, vitnum_gakudan_audit:init(Opts#{source => undefined})
        ),
        ?_assertEqual(
            {error, {invalid_option, source}}, vitnum_gakudan_audit:init(Opts#{source => ~"x"})
        )
    ].

a_source_that_is_not_running_is_closed_test() ->
    {ok, Sink} = vitnum_gakudan_audit:init(#{ai_system => ~"claims", source => no_such_source}),
    ?assertEqual({error, {unavailable, source_closed}}, vitnum_gakudan_audit:record(Sink, event())).

a_source_for_another_system_is_refused_test() ->
    {ok, Client} = vitnum_client:new(#{url => ~"https://v", key => ?KEY, http => ?FAKE}),
    {ok, Source} = vitnum_client_source:start_link(#{client => Client, ai_system => ~"other"}),
    unlink(Source),
    true = register(other_source, Source),
    {ok, Sink} = vitnum_gakudan_audit:init(#{ai_system => ~"claims", source => other_source}),
    Recorded = vitnum_gakudan_audit:record(Sink, event()),
    exit(Source, kill),
    ?assertEqual({error, {invalid_option, source}}, Recorded).
