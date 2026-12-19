-module(vitnum_client_httpc_tests).
-include_lib("eunit/include/eunit.hrl").

-define(KEY, ~"vtn_0123456789abcdefghijklmnopqrstuvwxyzABCDEFG").

an_event_goes_over_http_test() ->
    {ok, _} = application:ensure_all_started([inets, ssl]),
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
    Body = ~"{\"event_id\":\"e1\",\"sequence_num\":3,\"event_hash\":\"ab\"}",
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
    {ok, _} = application:ensure_all_started([inets, ssl]),
    {ok, Listen} = gen_tcp:listen(0, [binary, {active, false}, {ip, loopback}, {reuseaddr, true}]),
    {ok, Port} = inet:port(Listen),
    Self = self(),
    Server = spawn_link(fun() -> serve(Listen, Self) end),
    Url = "http://127.0.0.1:" ++ integer_to_list(Port) ++ "/v1/events",
    Answer = vitnum_client_httpc:post(Url, [{"content-type", "application/json"}], ~"{}", 5000),
    ?assertMatch({ok, 201, _, <<"{", _/binary>>}, Answer),
    {ok, 201, Headers, _} = Answer,
    ?assertEqual({"retry-after", "7"}, lists:keyfind("retry-after", 1, Headers)),
    unlink(Server),
    gen_tcp:close(Listen).

a_refused_connection_is_an_error_test() ->
    {ok, _} = application:ensure_all_started([inets, ssl]),
    {ok, Listen} = gen_tcp:listen(0, [{ip, loopback}]),
    {ok, Port} = inet:port(Listen),
    ok = gen_tcp:close(Listen),
    Url = "http://127.0.0.1:" ++ integer_to_list(Port) ++ "/v1/events",
    ?assertMatch(
        {error, _},
        vitnum_client_httpc:post(Url, [{"content-type", "application/json"}], ~"{}", 2000)
    ).

https_checks_the_server_certificate_test() ->
    {ok, _} = application:ensure_all_started([inets, ssl]),
    {ok, Listen} = ssl:listen(0, [{ip, loopback}, {reuseaddr, true} | self_signed()]),
    {ok, {_, Port}} = ssl:sockname(Listen),
    Acceptor = spawn_link(fun() ->
        {ok, T} = ssl:transport_accept(Listen),
        _ = ssl:handshake(T, 5000)
    end),
    Url = "https://localhost:" ++ integer_to_list(Port) ++ "/v1/events",
    Answer = vitnum_client_httpc:post(Url, [{"content-type", "application/json"}], ~"{}", 5000),
    ?assertMatch({error, _}, Answer),
    unlink(Acceptor),
    ssl:close(Listen).

self_signed() ->
    #{cert := Cert, key := Key} = public_key:pkix_test_root_cert("vitnum test", []),
    [{cert, Cert}, {key, {'ECPrivateKey', public_key:der_encode('ECPrivateKey', Key)}}].
