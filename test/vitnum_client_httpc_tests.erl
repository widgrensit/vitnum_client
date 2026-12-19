-module(vitnum_client_httpc_tests).
-include_lib("eunit/include/eunit.hrl").
-include_lib("public_key/include/public_key.hrl").

-define(OPTS, #{timeout => 5000, cacerts => system}).
-define(KEY, ~"vtn_0123456789abcdefghijklmnopqrstuvwxyzABCDEFG").

an_event_goes_over_http_test() ->
    {ok, _} = application:ensure_all_started(vitnum_client),
    {ok, Listen} = gen_tcp:listen(0, [binary, {active, false}, {ip, loopback}, {reuseaddr, true}]),
    {ok, Port} = inet:port(Listen),
    Self = self(),
    Server = spawn_link(fun() -> serve(Listen, Self) end),
    Url = iolist_to_binary(["http://127.0.0.1:", integer_to_list(Port)]),
    {ok, Client} = vitnum_client:new(#{url => Url, key => ?KEY}),
    Event = #{
        event_id => ~"e1", ai_system => ~"s", kind => ~"k", occurred_at => ~"2026-12-19T08:00:00Z"
    },
    ?assertMatch({ok, #{sequence_num := 3}}, vitnum_client:send(Client, Event)),
    receive
        {request, Request} ->
            ?assertNotEqual(nomatch, binary:match(Request, ~"POST /v1/events")),
            ?assertNotEqual(nomatch, binary:match(Request, <<"Bearer ", ?KEY/binary>>)),
            ?assertNotEqual(nomatch, binary:match(Request, ~"\"event_id\":\"e1\""))
    after 5000 -> error(no_request)
    end,
    unlink(Server),
    gen_tcp:close(Listen).

serve(Listen, Parent) ->
    {ok, Socket} = gen_tcp:accept(Listen),
    Request = read(Socket, <<>>),
    Parent ! {request, Request},
    Body =
        ~"{\"event_id\":\"e1\",\"sequence_num\":3,\"event_hash\":\"e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855\"}",
    ok = gen_tcp:send(Socket, [
        "HTTP/1.1 201 Created\r\nretry-after: 7\r\ncontent-type: application/json\r\ncontent-length: ",
        integer_to_list(byte_size(Body)),
        "\r\nconnection: close\r\n\r\n",
        Body
    ]),
    gen_tcp:close(Socket).

read(Socket, Acc) ->
    case binary:split(Acc, ~"\r\n\r\n") of
        [Head, Body] ->
            case re:run(Head, "(?i)content-length: *([0-9]+)", [{capture, [1], binary}]) of
                {match, [Len]} when is_binary(Len) ->
                    Need = binary_to_integer(Len) - byte_size(Body),
                    case Need =< 0 of
                        true -> Acc;
                        false -> more(Socket, Acc)
                    end;
                nomatch ->
                    Acc
            end;
        [_] ->
            more(Socket, Acc)
    end.

more(Socket, Acc) ->
    case gen_tcp:recv(Socket, 0, 5000) of
        {ok, Data} when is_binary(Data) -> read(Socket, <<Acc/binary, Data/binary>>)
    end.

the_answer_keeps_status_headers_and_body_test() ->
    {ok, _} = application:ensure_all_started(vitnum_client),
    {ok, Listen} = gen_tcp:listen(0, [binary, {active, false}, {ip, loopback}, {reuseaddr, true}]),
    {ok, Port} = inet:port(Listen),
    Self = self(),
    Server = spawn_link(fun() -> serve(Listen, Self) end),
    Url = "http://127.0.0.1:" ++ integer_to_list(Port) ++ "/v1/events",
    Answer = vitnum_client_httpc:post(Url, [{"content-type", "application/json"}], ~"{}", ?OPTS),
    ?assertMatch({ok, 201, _, <<"{", _/binary>>}, Answer),
    {ok, 201, Headers, _} = Answer,
    ?assertEqual({"retry-after", "7"}, lists:keyfind("retry-after", 1, Headers)),
    unlink(Server),
    gen_tcp:close(Listen).

a_refused_connection_is_an_error_test() ->
    {ok, _} = application:ensure_all_started(vitnum_client),
    {ok, Listen} = gen_tcp:listen(0, [{ip, loopback}]),
    {ok, Port} = inet:port(Listen),
    ok = gen_tcp:close(Listen),
    Url = "http://127.0.0.1:" ++ integer_to_list(Port) ++ "/v1/events",
    ?assertMatch(
        {error, _},
        vitnum_client_httpc:post(Url, [{"content-type", "application/json"}], ~"{}", #{
            timeout => 2000, cacerts => system
        })
    ).

redirects_are_not_followed_test() ->
    {ok, _} = application:ensure_all_started(vitnum_client),
    {ok, Other} = gen_tcp:listen(0, [binary, {active, false}, {ip, loopback}, {reuseaddr, true}]),
    {ok, OtherPort} = inet:port(Other),
    {ok, Listen} = gen_tcp:listen(0, [binary, {active, false}, {ip, loopback}, {reuseaddr, true}]),
    {ok, Port} = inet:port(Listen),
    Location = "http://127.0.0.1:" ++ integer_to_list(OtherPort) ++ "/v1/events",
    Self = self(),
    Server = spawn_link(fun() ->
        {ok, Socket} = gen_tcp:accept(Listen),
        _ = read(Socket, <<>>),
        ok = gen_tcp:send(Socket, [
            "HTTP/1.1 307 Temporary Redirect\r\nlocation: ",
            Location,
            "\r\ncontent-length: 0\r\nconnection: close\r\n\r\n"
        ]),
        gen_tcp:close(Socket)
    end),
    Watcher = spawn_link(fun() ->
        case gen_tcp:accept(Other, 1000) of
            {ok, _} -> Self ! followed;
            {error, timeout} -> Self ! not_followed
        end
    end),
    Url = iolist_to_binary(["http://127.0.0.1:", integer_to_list(Port)]),
    {ok, Client} = vitnum_client:new(#{url => Url, key => ?KEY}),
    Event = #{
        event_id => ~"e1", ai_system => ~"s", kind => ~"k", occurred_at => ~"2026-12-19T08:00:00Z"
    },
    ?assertEqual({error, {refused, 307, ~"unknown"}}, vitnum_client:send(Client, Event)),
    receive
        followed -> error(followed);
        not_followed -> ok
    after 3000 -> error(no_watcher)
    end,
    unlink(Server),
    unlink(Watcher),
    gen_tcp:close(Listen),
    gen_tcp:close(Other).

tls_test_() ->
    {setup, fun tls_setup/0, fun({_, _, Listen}) -> ssl:close(Listen) end, fun({Port, CaCerts, _}) ->
        [
            ?_assertMatch({ok, 201, _, _}, tls_post("localhost", Port, CaCerts)),
            ?_assertMatch(
                {error, {failed_connect, [_, {inet, _, {tls_alert, {unknown_ca, _}}}]}},
                tls_post("localhost", Port, other_ca())
            ),
            ?_assertMatch(
                {error, {failed_connect, [_, {inet, _, {tls_alert, {unknown_ca, _}}}]}},
                tls_post("localhost", Port, system)
            ),
            ?_assertMatch(
                {error, {failed_connect, [_, {inet, _, {tls_alert, {bad_certificate, _}}}]}},
                tls_post("127.0.0.1", Port, CaCerts)
            )
        ]
    end}.

tls_setup() ->
    {ok, _} = application:ensure_all_started(vitnum_client),
    {Server, CaCerts} = chain(),
    {ok, Listen} = ssl:listen(0, [{ip, loopback}, {reuseaddr, true} | Server]),
    {ok, {_, Port}} = ssl:sockname(Listen),
    _ = spawn(fun() -> tls_accept(Listen) end),
    {Port, CaCerts, Listen}.

chain() ->
    Rsa = {rsa, 2048, 17},
    San = #'Extension'{
        extnID = ?'id-ce-subjectAltName', critical = false, extnValue = [{dNSName, "localhost"}]
    },
    #{server_config := Server, client_config := Client} = public_key:pkix_test_data(#{
        server_chain => #{
            root => [{key, Rsa}], intermediates => [], peer => [{key, Rsa}, {extensions, [San]}]
        },
        client_chain => #{root => [{key, Rsa}], intermediates => [], peer => [{key, Rsa}]}
    }),
    {Server, proplists:get_value(cacerts, Client)}.

other_ca() ->
    {_, CaCerts} = chain(),
    CaCerts.

tls_accept(Listen) ->
    case ssl:transport_accept(Listen) of
        {ok, T} ->
            _ = spawn(fun() -> tls_reply(T) end),
            tls_accept(Listen);
        {error, _} ->
            ok
    end.

tls_reply(T) ->
    case ssl:handshake(T, 5000) of
        {ok, S} ->
            _ = ssl:recv(S, 0, 5000),
            ok = ssl:send(
                S, ~"HTTP/1.1 201 Created\r\ncontent-length: 2\r\nconnection: close\r\n\r\n{}"
            ),
            ssl:close(S);
        {error, _} ->
            ok
    end.

tls_post(Host, Port, CaCerts) ->
    Url = "https://" ++ Host ++ ":" ++ integer_to_list(Port) ++ "/v1/events",
    vitnum_client_httpc:post(
        Url, [{"content-type", "application/json"}], ~"{}", #{timeout => 5000, cacerts => CaCerts}
    ).

a_long_retry_after_on_503_fails_at_once_test() ->
    {ok, _} = application:ensure_all_started(vitnum_client),
    {ok, Listen} = gen_tcp:listen(0, [binary, {active, false}, {ip, loopback}, {reuseaddr, true}]),
    {ok, Port} = inet:port(Listen),
    Self = self(),
    Server = spawn(fun() -> busy(Listen, Self) end),
    {ok, C} = vitnum_client:new(#{
        url => iolist_to_binary(["http://127.0.0.1:", integer_to_list(Port)]),
        key => ?KEY,
        timeout => 2000,
        deadline => 4000
    }),
    T0 = erlang:monotonic_time(millisecond),
    Event = #{
        event_id => ~"e1", ai_system => ~"s", kind => ~"k", occurred_at => ~"2026-12-19T08:00:00Z"
    },
    ?assertEqual({error, {unavailable, status_503}}, vitnum_client:send(C, Event)),
    ?assert(erlang:monotonic_time(millisecond) - T0 < 1000),
    ?assertEqual(1, hits(0)),
    exit(Server, kill),
    gen_tcp:close(Listen).

busy(Listen, Parent) ->
    busy(Listen, Parent, "60").

busy(Listen, Parent, Wait) ->
    case gen_tcp:accept(Listen) of
        {ok, S} ->
            _ = spawn(fun() -> busy_reply(S, Parent, Wait) end),
            busy(Listen, Parent, Wait);
        {error, _} ->
            ok
    end.

busy_reply(S, Parent, Wait) ->
    case gen_tcp:recv(S, 0, 10000) of
        {ok, _} ->
            Parent ! hit,
            ok = gen_tcp:send(S, [
                "HTTP/1.1 503 Service Unavailable\r\nretry-after: ",
                Wait,
                "\r\ncontent-length: 0\r\n\r\n"
            ]),
            busy_reply(S, Parent, Wait);
        {error, _} ->
            gen_tcp:close(S)
    end.

hits(N) ->
    receive
        hit -> hits(N + 1)
    after 200 -> N
    end.

the_application_starts_and_stops_its_profile_test() ->
    {ok, _} = application:ensure_all_started(vitnum_client),
    ?assert(running(vitnum_client)),
    ok = application:stop(vitnum_client),
    ?assertNot(running(vitnum_client)),
    ?assertEqual(
        {error, profile_not_started},
        vitnum_client_httpc:post(
            "http://127.0.0.1:1/v1/events",
            [{"content-type", "application/json"}],
            ~"{}",
            #{timeout => 1000, cacerts => system}
        )
    ),
    {ok, _} = application:ensure_all_started(vitnum_client).

running(Profile) ->
    case inets:services_info() of
        Services when is_list(Services) ->
            lists:member(
                {profile, Profile}, lists:append([I || {httpc, _, I} <- Services, is_list(I)])
            );
        _ ->
            false
    end.

a_short_503_is_retried_by_the_client_only_test() ->
    {ok, _} = application:ensure_all_started(vitnum_client),
    {ok, Listen} = gen_tcp:listen(0, [binary, {active, false}, {ip, loopback}, {reuseaddr, true}]),
    {ok, Port} = inet:port(Listen),
    Self = self(),
    Server = spawn(fun() -> busy(Listen, Self, "1") end),
    {ok, C} = vitnum_client:new(#{
        url => iolist_to_binary(["http://127.0.0.1:", integer_to_list(Port)]),
        key => ?KEY,
        attempts => 2,
        timeout => 3000,
        deadline => 8000
    }),
    Event = #{
        event_id => ~"e1", ai_system => ~"s", kind => ~"k", occurred_at => ~"2026-12-19T08:00:00Z"
    },
    ?assertEqual({error, {unavailable, status_503}}, vitnum_client:send(C, Event)),
    ?assertEqual(2, hits(0)),
    exit(Server, kill),
    gen_tcp:close(Listen).

an_oversized_answer_is_not_read_or_retried_test() ->
    {ok, _} = application:ensure_all_started(vitnum_client),
    {ok, Listen} = gen_tcp:listen(0, [binary, {active, false}, {ip, loopback}, {reuseaddr, true}]),
    {ok, Port} = inet:port(Listen),
    Self = self(),
    Server = spawn_link(fun() -> large(Listen, Self, 2, length) end),
    Url = iolist_to_binary(["http://127.0.0.1:", integer_to_list(Port)]),
    {ok, Client} = vitnum_client:new(#{url => Url, key => ?KEY}),
    Event = #{
        event_id => ~"e1", ai_system => ~"s", kind => ~"k", occurred_at => ~"2026-12-19T08:00:00Z"
    },
    ?assertMatch(
        {error, {unavailable, malformed_receipt, body_too_big}}, vitnum_client:send(Client, Event)
    ),
    served(Server, Listen).

a_chunked_oversized_answer_is_cut_off_test() ->
    {ok, _} = application:ensure_all_started(vitnum_client),
    {ok, Listen} = gen_tcp:listen(0, [binary, {active, false}, {ip, loopback}, {reuseaddr, true}]),
    {ok, Port} = inet:port(Listen),
    Self = self(),
    Server = spawn_link(fun() -> large(Listen, Self, 2, chunked) end),
    Url = iolist_to_binary(["http://127.0.0.1:", integer_to_list(Port)]),
    {ok, Client} = vitnum_client:new(#{url => Url, key => ?KEY}),
    Event = #{
        event_id => ~"e1", ai_system => ~"s", kind => ~"k", occurred_at => ~"2026-12-19T08:00:00Z"
    },
    ?assertMatch(
        {error, {unavailable, malformed_receipt, {body_too_long, _}}},
        vitnum_client:send(Client, Event)
    ),
    served(Server, Listen).

served(Server, Listen) ->
    receive
        {served, 1} -> ok
    after 5000 -> error(not_served)
    end,
    receive
        {served, 2} -> error(retried)
    after 300 -> ok
    end,
    unlink(Server),
    exit(Server, kill),
    gen_tcp:close(Listen).

large(_Listen, _Parent, 0, _Framing) ->
    ok;
large(Listen, Parent, Left, Framing) ->
    {ok, Socket} = gen_tcp:accept(Listen),
    _ = read(Socket, <<>>),
    _ = gen_tcp:send(Socket, oversized(Framing)),
    Parent ! {served, 3 - Left},
    gen_tcp:close(Socket),
    large(Listen, Parent, Left - 1, Framing).

oversized(length) ->
    [
        "HTTP/1.1 201 Created\r\ncontent-type: application/json\r\ncontent-length: 1000000\r\n",
        "connection: close\r\n\r\n",
        binary:copy(~" ", 1000000)
    ];
oversized(chunked) ->
    Chunk = binary:copy(~" ", 100000),
    [
        "HTTP/1.1 201 Created\r\ncontent-type: application/json\r\ntransfer-encoding: chunked\r\n",
        "connection: close\r\n\r\n",
        [["186A0\r\n", Chunk, "\r\n"] || _ <- lists:seq(1, 10)],
        "0\r\n\r\n"
    ].

an_answer_of_exactly_64_kib_is_read_test() ->
    {ok, _} = application:ensure_all_started(vitnum_client),
    {ok, Listen} = gen_tcp:listen(0, [binary, {active, false}, {ip, loopback}, {reuseaddr, true}]),
    {ok, Port} = inet:port(Listen),
    Server = spawn_link(fun() -> sized(Listen, [65536, 65537]) end),
    Url = iolist_to_binary(["http://127.0.0.1:", integer_to_list(Port)]),
    {ok, Client} = vitnum_client:new(#{url => Url, key => ?KEY}),
    Event = #{
        event_id => ~"e1", ai_system => ~"s", kind => ~"k", occurred_at => ~"2026-12-19T08:00:00Z"
    },
    ?assertEqual({error, {unavailable, malformed_receipt}}, vitnum_client:send(Client, Event)),
    ?assertEqual(
        {error, {unavailable, malformed_receipt, body_too_big}}, vitnum_client:send(Client, Event)
    ),
    unlink(Server),
    exit(Server, kill),
    gen_tcp:close(Listen).

sized(_Listen, []) ->
    ok;
sized(Listen, [Len | Rest]) ->
    {ok, Socket} = gen_tcp:accept(Listen),
    _ = read(Socket, <<>>),
    _ = gen_tcp:send(Socket, [
        "HTTP/1.1 201 Created\r\ncontent-type: application/json\r\ncontent-length: ",
        integer_to_list(Len),
        "\r\nconnection: close\r\n\r\n",
        binary:copy(~" ", Len)
    ]),
    gen_tcp:close(Socket),
    sized(Listen, Rest).
