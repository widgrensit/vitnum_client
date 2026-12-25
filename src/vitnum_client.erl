-module(vitnum_client).
-moduledoc """
Send AI events to a Vitnum server and get receipts back.

```erlang
{ok, Client} = vitnum_client:new(#{
    url => ~"https://vitnum.example.eu",
    key => {env, "VITNUM_KEY"}
}),
{ok, Receipt} = vitnum_client:send(Client, #{
    event_id => ~"claims-42-step-3",
    ai_system => ~"claims-triage",
    kind => ~"model.call",
    occurred_at => erlang:system_time(microsecond),
    payload_hash => vitnum_client:commitment(CommitmentKey, Bytes)
}).
```

A 503 or 429 that asks for a short wait, a 502, 504, timeout or lost
connection is retried with the same body, so the same `event_id` is sent each
time and the server never records the event twice. `retry-after` counts
only as whole seconds; any other form means one second. Retries stop at
`deadline`. Anything else is returned as it is; redirects are not followed.
An answer whose body is over 64 KiB is not read further and gives
`{unavailable, malformed_receipt, Cause}`, whatever its status: httpc drops
the status when it refuses a body by size. httpc limits neither the status
line nor a body that has no length and no chunks and ends when the server
closes, so those are bounded only by `timeout` until httpc does. Error codes
and field names from the server are kept only when they are 1 to 64
printable ASCII characters, and are `<<"unknown">>` otherwise.

A 200 or 201 is a receipt only when its `event_id` is the one sent, its
`event_hash` is 64 lowercase hex digits and any `stream` or `content_mode`
is a short printable label; anything else is
`{unavailable, malformed_receipt}`.

When the event cannot be stored for now, the error is `{unavailable, Reason}`
or, for a transport failure, `{unavailable, Reason, Cause}`, with `Reason`
one of the names every Vitnum client uses (`t:reason/0`). `Cause` is the
httpc error with any server bytes replaced by their size; from an `http`
module of your own only its tag is kept, since it may hold the request. A
TLS 1.3 server that refuses a client certificate shows as `connection`,
since TLS 1.3 reports that only after the handshake.

Give the key as `{env, Name}`: the client then keeps only the name and reads
the variable for each send, so the key is not in any process state that a
crash report or `sys:get_status/1` prints.

An event holds at most one of `payload` (a map, sent as it is) and
`payload_hash` (64 lowercase hex digits); giving both raises `badarg`. With
neither, only the fact that the event happened is recorded. With
`payload_hash`, `commitment_scheme` names how it was made, such as
`commitment_scheme/0` for `commitment_of/2`, so a verifier later knows how to
recompute it; it is bound into the event hash and needs a server from
62102fa on. `commitment_scheme` without `payload_hash` raises `badarg`; the
server refuses a scheme that does not match `^[a-z0-9][a-z0-9.-]{0,63}$` with
`{invalid_event, <<"commitment_scheme">>, <<"invalid_scheme">>}`. Never put personal data in `event_id`, `kind`, `trace_id`,
`parent_event_id` or `commitment_scheme`: they are hashed into the chain in
the clear.

Requests go through the `vitnum_client` httpc profile, which the application
starts, so the host application's httpc settings do not apply. List
`vitnum_client` in your application's `applications`.

To let the server tell a lost event from one that never happened, send
through a numbered source (`m:vitnum_client_source`): `send/2` and
`close/1` take one in place of a client. A kind starting `vitnum.` is the
source's own and raises `badarg`. A 409 for anything but a reused
`event_id` is `{refused, 409, Code}`, such as `source_closed`.
""".

-export([new/1, send/2, close/1, commitment/2, canonical/1, commitment_of/2, commitment_scheme/0]).
-export([fields/1, send_numbered/3, deadline/1, own_kind/1, client/1]).

-ifdef(TEST).
-export([answer/1, wait/1]).
-endif.

-export_type([client/0, event/0, receipt/0, error/0, reason/0, answer/0]).

-doc "What a transport's `post/4` returns: `{ok, Status, Headers, Body}` or `{error, Reason}`.".
-type answer() ::
    {ok, pos_integer(), [{string(), string()}], binary()} | {error, term()}.

-doc "The transport `new/1`'s `http` option names; `vitnum_client_httpc` by default.".
-callback post(string(), [{string(), string()}], binary(), #{
    timeout := pos_integer(), cacerts := [binary()] | system
}) -> answer().

-define(TIMEOUT, 5000).
-define(ATTEMPTS, 3).
-define(DEADLINE, 10000).
-define(MAX_WAIT, 2000).
-define(JITTER, 250).
-define(MIN_KEY, 32).
-define(MAX_SAFE, 9007199254740991).
-define(MAX_DEPTH, 1000).
-define(LABELS, [{~"stream", stream}, {~"content_mode", content_mode}]).
-define(CONTROL, {
    ~"\\u0000",
    ~"\\u0001",
    ~"\\u0002",
    ~"\\u0003",
    ~"\\u0004",
    ~"\\u0005",
    ~"\\u0006",
    ~"\\u0007",
    ~"\\b",
    ~"\\t",
    ~"\\n",
    ~"\\u000b",
    ~"\\f",
    ~"\\r",
    ~"\\u000e",
    ~"\\u000f",
    ~"\\u0010",
    ~"\\u0011",
    ~"\\u0012",
    ~"\\u0013",
    ~"\\u0014",
    ~"\\u0015",
    ~"\\u0016",
    ~"\\u0017",
    ~"\\u0018",
    ~"\\u0019",
    ~"\\u001a",
    ~"\\u001b",
    ~"\\u001c",
    ~"\\u001d",
    ~"\\u001e",
    ~"\\u001f"
}).

-type key() :: binary() | {env, string()}.

-doc "A client, made by `new/1`.".
-opaque client() :: #{
    url := string(),
    key := key(),
    timeout := pos_integer(),
    attempts := pos_integer(),
    deadline := pos_integer(),
    cacerts := [binary()] | system,
    http := module()
}.

-doc "One event to send. `payload`, `payload_hash` and `commitment_scheme` are described in the module doc.".
-type event() :: #{
    event_id := binary(),
    ai_system := binary(),
    kind := binary(),
    occurred_at := binary() | integer(),
    trace_id => binary(),
    parent_event_id => binary(),
    payload => map(),
    payload_hash => binary(),
    commitment_scheme => binary()
}.

-doc "The server's receipt for a stored event.".
-type receipt() :: #{
    event_id := binary(),
    sequence_num := non_neg_integer(),
    event_hash := binary(),
    stream => binary(),
    content_mode => binary(),
    heartbeat_interval => pos_integer() | null
}.

-doc "Why a send did not store the event.".
-type error() ::
    unauthorized
    | event_id_conflict
    | {invalid_event, Field :: binary(), Code :: binary()}
    | {refused, Status :: pos_integer(), Code :: binary()}
    | {unavailable, reason()}
    | {unavailable, reason(), Cause :: term()}.

-doc "Why an event cannot be stored for now, by the name every Vitnum client uses.".
-type reason() ::
    status_429
    | status_502
    | status_503
    | status_504
    | timeout
    | connection
    | tls
    | config
    | malformed_receipt
    | key_unavailable
    | source_closed.

-doc """
Make a client.

- `url`: the server's base URL. It must be `https`, except for a loopback
  host, and carry no user, query or fragment.
- `key`: `{env, Name}` (recommended) or the `vtn_` key itself.
- `timeout`: milliseconds for one attempt, 5000 by default.
- `attempts`: 3 by default.
- `deadline`: milliseconds for the whole send including waits, 10000 by
  default. No attempt starts after it.
- `cacerts`: DER certificates to trust instead of the system store, for a
  server with a private CA.
""".
-spec new(map()) -> {ok, client()} | {error, {invalid_option, atom()}}.
new(Opts) when is_map(Opts) ->
    try
        Url = url(maps:get(url, Opts, undefined)),
        Key = key(maps:get(key, Opts, undefined)),
        {ok, #{
            url => Url,
            key => Key,
            timeout => positive(timeout, maps:get(timeout, Opts, ?TIMEOUT)),
            attempts => positive(attempts, maps:get(attempts, Opts, ?ATTEMPTS)),
            deadline => positive(deadline, maps:get(deadline, Opts, ?DEADLINE)),
            cacerts => cacerts(Url, maps:get(cacerts, Opts, system)),
            http => module(maps:get(http, Opts, vitnum_client_httpc))
        }}
    catch
        throw:{invalid_option, _} = Invalid -> {error, Invalid}
    end.

-doc """
Send one event, with a client or through a numbered source
(`m:vitnum_client_source`). Returns its receipt, the same one for a retry
of a stored event, but for its `heartbeat_interval`, which is the AI
system's now.
""".
-spec send(client() | vitnum_client_source:source(), event()) ->
    {ok, receipt()} | {error, error()}.
send(Source, Event) when is_pid(Source); is_atom(Source) ->
    vitnum_client_source:send(Source, Event);
send(Client, #{kind := Kind} = Event) ->
    ok = own_kind(Kind),
    sent(Client, body(Event), Event);
send(_Client, _Event) ->
    error(badarg).

-doc """
Close a numbered source: it sends `vitnum.source_closed` with its last
number and stops. `ok` once the server has stored the close.
""".
-spec close(vitnum_client_source:source()) -> ok | {error, error()}.
close(Source) ->
    vitnum_client_source:close(Source).

-doc false.
-spec fields(event()) -> map().
fields(Event) ->
    Fields = body(Event),
    try json:encode(Fields) of
        _ -> Fields
    catch
        error:_ -> error(badarg)
    end.

-doc false.
-spec send_numbered(client(), map(), #{source => binary(), source_seq => pos_integer()}) ->
    {ok, receipt()} | {error, error()}.
send_numbered(Client, Fields, Numbering) ->
    sent(Client, maps:merge(Fields, Numbering), Fields).

%% The source keeps the client in its state and hands it back from a call,
%% so its type is lost on the way; it is the client `new/1` made.
-doc false.
-spec client(dynamic()) -> client().
client(Client) ->
    Client.

-doc false.
-spec deadline(client()) -> pos_integer().
deadline(#{deadline := Deadline}) -> Deadline.

-doc false.
-spec own_kind(term()) -> ok.
own_kind(<<"vitnum.", _/binary>>) -> error(badarg);
own_kind(_Kind) -> ok.

sent(#{url := Url, key := Ref, deadline := Deadline} = Client, Fields, Event) ->
    try bearer(Ref) of
        Key ->
            Body = iolist_to_binary(json:encode(Fields)),
            Headers = [
                {"authorization", "Bearer " ++ binary_to_list(Key)},
                {"content-type", "application/json"},
                {"user-agent", user_agent()}
            ],
            Until = erlang:monotonic_time(millisecond) + Deadline,
            matched(attempt(Client, Url ++ "/v1/events", Headers, Body, Until, 1), Event)
    catch
        throw:{invalid_option, key} -> {error, {unavailable, key_unavailable}}
    end.

-doc """
The HMAC-SHA256 of `Content` under `Key`, as `payload_hash` wants it. `Key`
must be at least 32 bytes and kept by you, so that a short or guessable
content cannot be confirmed by hashing guesses.

```erlang
1> vitnum_client:commitment(binary:copy(~"k", 32), ~"hello").
<<"b77dedb81d7deb352f617552af07a682c4267366ef53870025bc48b701c8a76d">>
```
""".
-spec commitment(binary(), iodata()) -> binary().
commitment(Key, Content) when is_binary(Key), byte_size(Key) >= ?MIN_KEY ->
    binary:encode_hex(crypto:mac(hmac, sha256, Key, Content), lowercase).

-doc """
`Value` as RFC 8785 canonical JSON: object keys sorted by UTF-16 code units,
no spaces, numbers as JavaScript writes them. Every Vitnum client gives the
same bytes for the same value, so a commitment made here can be checked from
a copy of the content in any language.

`Value` is what `json:decode/1` returns: maps with binary keys, lists, UTF-8
binaries, numbers, `true`, `false` and `null`. An integer beyond 2^53 - 1,
which JSON numbers cannot hold exactly, raises `badarg`, as does any other
term, and so does nesting deeper than 1,000 levels. An integer and a float
of the same value, such as `1` and `1.0`, give the same bytes. The work is
linear in the size of `Value`; cap what you pass.

Commitments made before 0.2.0 used a different encoding: check those with
0.1.0's `vitnum_gakudan_audit:commitment_input/1`.

```erlang
1> vitnum_client:canonical(#{~"b" => [1, 2.0, null], ~"a" => ~"x"}).
<<"{\"a\":\"x\",\"b\":[1,2,null]}">>
```
""".
-spec canonical(json:decode_value()) -> binary().
canonical(Value) ->
    iolist_to_binary(jcs(Value, 0)).

-doc "`commitment/2` of `canonical/1` of `Value`.".
-spec commitment_of(binary(), json:decode_value()) -> binary().
commitment_of(Key, Value) ->
    commitment(Key, canonical(Value)).

-doc """
The `commitment_scheme` that names a `commitment_of/2` hash.

```erlang
1> vitnum_client:commitment_scheme().
<<"jcs-hmac-sha256-v1">>
```
""".
-spec commitment_scheme() -> binary().
commitment_scheme() ->
    ~"jcs-hmac-sha256-v1".

jcs(Map, Depth) when is_map(Map), Depth < ?MAX_DEPTH ->
    Pairs = lists:keysort(1, [{utf16(K), K, V} || K := V <- Map]),
    [${, lists:join($,, [[quoted(K), $:, jcs(V, Depth + 1)] || {_, K, V} <- Pairs]), $}];
jcs(List, Depth) when is_list(List), Depth < ?MAX_DEPTH, length(List) >= 0 ->
    [$[, lists:join($,, [jcs(V, Depth + 1) || V <- List]), $]];
jcs(Value, _Depth) when is_map(Value); is_list(Value) ->
    error(badarg);
jcs(Value, _Depth) ->
    jcs(Value).

jcs(Bin) when is_binary(Bin) ->
    quoted(Bin);
jcs(true) ->
    ~"true";
jcs(false) ->
    ~"false";
jcs(null) ->
    ~"null";
jcs(N) when is_integer(N), abs(N) =< ?MAX_SAFE ->
    integer_to_binary(N);
jcs(F) when is_float(F) ->
    number(F);
jcs(_) ->
    error(badarg).

utf16(Key) when is_binary(Key) ->
    case unicode:characters_to_binary(Key, utf8, utf16) of
        Units when is_binary(Units) -> Units;
        _ -> error(badarg)
    end;
utf16(_) ->
    error(badarg).

quoted(Bin) ->
    case unicode:characters_to_binary(Bin) of
        Bin -> [$", escaped(Bin, 0, 0, Bin, <<>>), $"];
        _ -> error(badarg)
    end.

%% Copies each run of bytes that need no escape as one sub-binary.
escaped(<<C, Rest/binary>>, Start, Len, Bin, Acc) when C >= 16#20, C =/= $", C =/= $\\ ->
    escaped(Rest, Start, Len + 1, Bin, Acc);
escaped(<<C, Rest/binary>>, Start, Len, Bin, Acc) ->
    Run = binary:part(Bin, Start, Len),
    Escape = escape(C),
    escaped(Rest, Start + Len + 1, 0, Bin, <<Acc/binary, Run/binary, Escape/binary>>);
escaped(<<>>, Start, Len, Bin, Acc) ->
    <<Acc/binary, (binary:part(Bin, Start, Len))/binary>>.

escape($") -> ~"\\\"";
escape($\\) -> ~"\\\x{5C}";
escape(C) -> element(C + 1, ?CONTROL).

%% ECMAScript Number::toString from the shortest round-trip digits: the value
%% is 0.Digits * 10^Point.
number(F) when F == 0 ->
    ~"0";
number(F) when F < 0 ->
    [$-, number(-F)];
number(F) ->
    {Mantissa, Exp} =
        case binary:split(float_to_binary(F, [short]), ~"e") of
            [M, E] -> {M, binary_to_integer(E)};
            [M] -> {M, 0}
        end,
    [Int, Frac] = [binary_to_list(Part) || Part <- binary:split(Mantissa, ~".")],
    Zero = fun(C) -> C =:= $0 end,
    All = Int ++ Frac,
    Significant = lists:dropwhile(Zero, All),
    Point = length(Int) + Exp - (length(All) - length(Significant)),
    layout(lists:reverse(lists:dropwhile(Zero, lists:reverse(Significant))), Point).

layout(Digits, Point) ->
    layout(Digits, length(Digits), Point).

layout(Digits, K, Point) when K =< Point, Point =< 21 ->
    Digits ++ lists:duplicate(Point - K, $0);
layout(Digits, _K, Point) when 0 < Point, Point =< 21 ->
    {Int, Frac} = lists:split(Point, Digits),
    Int ++ "." ++ Frac;
layout(Digits, _K, Point) when -6 < Point, Point =< 0 ->
    "0." ++ lists:duplicate(-Point, $0) ++ Digits;
layout([First], _K, Point) ->
    [First | exponent(Point - 1)];
layout([First | Rest], _K, Point) ->
    [First, $. | Rest] ++ exponent(Point - 1).

exponent(E) when E < 0 -> "e-" ++ integer_to_list(-E);
exponent(E) -> "e+" ++ integer_to_list(E).

attempt(Client, Url, Headers, Body, Until, N) ->
    #{attempts := Max, timeout := Timeout, http := Http, cacerts := CaCerts} = Client,
    Left = Until - erlang:monotonic_time(millisecond),
    Opts = #{timeout => max(1, min(Timeout, Left)), cacerts => CaCerts},
    case injected(Http, answer(Http:post(Url, Headers, Body, Opts))) of
        {retry, Unavailable, Wait} ->
            case N < Max andalso erlang:monotonic_time(millisecond) + Wait < Until of
                true ->
                    timer:sleep(Wait),
                    attempt(Client, Url, Headers, Body, Until, N + 1);
                false ->
                    {error, Unavailable}
            end;
        Done ->
            Done
    end.

-doc false.
-spec answer(answer()) -> {ok, receipt()} | {error, error()} | {retry, error(), pos_integer()}.
answer({ok, Status, _Headers, Body}) when Status =:= 200; Status =:= 201 ->
    receipt(decoded(Body));
answer({ok, 401, _Headers, _Body}) ->
    {error, unauthorized};
answer({ok, 409, _Headers, Body}) ->
    case code(decoded(Body)) of
        Code when Code =:= ~"event_id_conflict"; Code =:= ~"unknown" -> {error, event_id_conflict};
        Code -> {error, {refused, 409, Code}}
    end;
answer({ok, 400, _Headers, Body}) ->
    case decoded(Body) of
        #{~"error" := ~"invalid_event", ~"field" := Field, ~"code" := Code} when
            is_binary(Field), is_binary(Code)
        ->
            case label(Field) of
                true -> {error, {invalid_event, Field, safe(Code)}};
                false -> {error, {refused, 400, ~"unknown"}}
            end;
        Other ->
            {error, {refused, 400, code(Other)}}
    end;
answer({ok, Status, Headers, _Body}) when Status =:= 429; Status =:= 503 ->
    case wait(Headers) of
        Wait when Wait =< ?MAX_WAIT -> {retry, {unavailable, status(Status)}, Wait + jitter()};
        _Longer -> {error, {unavailable, status(Status)}}
    end;
answer({ok, Status, _Headers, _Body}) when Status =:= 502; Status =:= 504 ->
    {retry, {unavailable, status(Status)}, 250 + jitter()};
answer({ok, Status, _Headers, Body}) ->
    {error, {refused, Status, code(decoded(Body))}};
answer({error, Cause}) ->
    case transport(Cause) of
        {lasting, Reason} -> {error, {unavailable, Reason, cause(Cause)}};
        Reason -> {retry, {unavailable, Reason, cause(Cause)}, 250 + jitter()}
    end.

%% A receipt for another event, from a faulty server or a cache, is no proof
%% that this event was stored.
matched({ok, #{event_id := Id}} = Ok, #{event_id := Id}) -> Ok;
matched({ok, _Other}, _Event) -> {error, {unavailable, malformed_receipt}};
matched(Error, _Event) -> Error.

%% A caller's own HTTP module may put the request, and so the key, in its
%% errors: keep only the tag.
injected(vitnum_client_httpc, Result) ->
    Result;
injected(_Http, {error, {unavailable, Reason, Cause}}) ->
    {error, {unavailable, Reason, tag(Cause)}};
injected(_Http, {retry, {unavailable, Reason, Cause}, Wait}) ->
    {retry, {unavailable, Reason, tag(Cause)}, Wait};
injected(_Http, Result) ->
    Result.

tag({Tag, _Detail}) -> Tag;
tag(Cause) -> Cause.

status(429) -> status_429;
status(502) -> status_502;
status(503) -> status_503;
status(504) -> status_504.

transport(profile_not_started) -> {lasting, config};
transport(cacerts_unavailable) -> {lasting, config};
transport({unexpected_response, _}) -> {lasting, connection};
transport({could_not_parse_as_http, _}) -> {lasting, connection};
transport(body_too_big) -> {lasting, malformed_receipt};
transport({body_too_long, _}) -> {lasting, malformed_receipt};
transport({failed_connect, [_, {_, _, {tls_alert, _}}]}) -> {lasting, tls};
transport({failed_connect, [_, {_, _, timeout}]}) -> timeout;
transport(timeout) -> timeout;
transport(_) -> connection.

%% Keeps the server's bytes out of the error, which callers may log.
cause({could_not_parse_as_http, Data}) when is_binary(Data) ->
    {could_not_parse_as_http, byte_size(Data)};
cause(Cause) when is_atom(Cause) ->
    Cause;
cause({failed_connect, _} = Cause) ->
    Cause;
cause({Tag, Detail}) when is_atom(Tag) ->
    {Tag, erlang:external_size(Detail)};
cause(_Cause) ->
    unknown.

user_agent() ->
    case application:get_key(vitnum_client, vsn) of
        {ok, Vsn} when is_list(Vsn) -> "vitnum-erlang/" ++ Vsn;
        _ -> "vitnum-erlang"
    end.

jitter() ->
    rand:uniform(?JITTER).

receipt(#{~"event_id" := Id, ~"sequence_num" := Seq, ~"event_hash" := Hash} = Body) when
    is_binary(Id), is_integer(Seq), Seq >= 0, byte_size(Hash) =:= 64
->
    Found = [{Key, maps:get(Name, Body, null)} || {Name, Key} <- ?LABELS],
    Interval = maps:get(~"heartbeat_interval", Body, null),
    case
        hex(Hash) andalso lists:all(fun({_, V}) -> V =:= null orelse label(V) end, Found) andalso
            interval(Interval)
    of
        true ->
            Labels = #{Key => V || {Key, V} <- Found, V =/= null},
            Beat = #{heartbeat_interval => Interval || is_map_key(~"heartbeat_interval", Body)},
            {ok,
                maps:merge(Labels, Beat#{event_id => Id, sequence_num => Seq, event_hash => Hash})};
        false ->
            {error, {unavailable, malformed_receipt}}
    end;
receipt(_Other) ->
    {error, {unavailable, malformed_receipt}}.

interval(null) -> true;
interval(N) -> is_integer(N) andalso N >= 1 andalso N =< 86400.

hex(Hash) ->
    lists:all(
        fun(C) -> (C >= $0 andalso C =< $9) orelse (C >= $a andalso C =< $f) end,
        binary_to_list(Hash)
    ).

decoded(Body) ->
    try json:decode(Body) of
        Map when is_map(Map) -> Map;
        _ -> #{}
    catch
        error:_ -> #{}
    end.

code(#{~"error" := Code}) when is_binary(Code) -> safe(Code);
code(_) -> ~"unknown".

safe(Code) ->
    case label(Code) of
        true -> Code;
        false -> ~"unknown"
    end.

%% Text from the server reaches callers' logs, so only short printable labels.
label(Text) when is_binary(Text), byte_size(Text) >= 1, byte_size(Text) =< 64 ->
    lists:all(fun(C) -> C >= 33 andalso C =< 126 end, binary_to_list(Text));
label(_) ->
    false.

-doc false.
-spec wait([{string(), string()}]) -> non_neg_integer().
wait(Headers) ->
    case [Value || {"retry-after", Value} <- Headers] of
        [Value | _] ->
            seconds(spaceless(Value));
        [] ->
            1000
    end.

seconds([C | _] = Text) when C >= $0, C =< $9 -> seconds(Text, 0);
seconds(_Text) -> 1000.

seconds([C | Rest], Sum) when C >= $0, C =< $9 ->
    seconds(Rest, Sum * 10 + C - $0);
seconds(Rest, Sum) ->
    case spaceless(Rest) of
        [] -> Sum * 1000;
        _ -> 1000
    end.

-spec spaceless(string()) -> string().
spaceless([$\s | Rest]) -> spaceless(Rest);
spaceless(Text) -> Text.

body(#{payload := _, payload_hash := _}) ->
    error(badarg);
body(#{commitment_scheme := _} = Event) when not is_map_key(payload_hash, Event) ->
    error(badarg);
body(#{event_id := Id, ai_system := System, kind := Kind, occurred_at := At} = Event) ->
    Optional = maps:with(
        [trace_id, parent_event_id, payload, payload_hash, commitment_scheme], Event
    ),
    Optional#{event_id => Id, ai_system => System, kind => Kind, occurred_at => rfc3339(At)};
body(_Event) ->
    error(badarg).

rfc3339(At) when is_binary(At) ->
    At;
rfc3339(Micros) when is_integer(Micros) ->
    Text = calendar:system_time_to_rfc3339(Micros, [{unit, microsecond}, {offset, "Z"}]),
    unicode:characters_to_binary(Text).

url(Url) when is_binary(Url) ->
    case uri_string:parse(Url) of
        #{scheme := Scheme, host := Host} = Parts when is_binary(Host), Host =/= ~"" ->
            Extra = [K || K <- [userinfo, query, fragment], is_map_key(K, Parts)],
            Secure = Scheme =:= ~"https" orelse (Scheme =:= ~"http" andalso loopback(Host)),
            case Extra =:= [] andalso Secure of
                true -> string:trim(binary_to_list(Url), trailing, "/");
                false -> throw({invalid_option, url})
            end;
        _ ->
            throw({invalid_option, url})
    end;
url(_) ->
    throw({invalid_option, url}).

loopback(Host) ->
    lists:member(Host, [~"localhost", ~"127.0.0.1", ~"::1", ~"[::1]"]).

key({env, Name} = Ref) when is_list(Name) ->
    case io_lib:printable_unicode_list(Name) of
        true ->
            _ = env_key(Name),
            Ref;
        false ->
            throw({invalid_option, key})
    end;
key(Key) when is_binary(Key) ->
    checked(Key);
key(_) ->
    throw({invalid_option, key}).

bearer({env, Name}) -> env_key(Name);
bearer(Key) -> Key.

env_key(Name) ->
    case os:getenv(Name) of
        Value when is_list(Value) -> checked(unicode:characters_to_binary(Value));
        _ -> throw({invalid_option, key})
    end.

checked(<<"vtn_", _/binary>> = Key) ->
    case [C || <<C>> <= Key, C =< 32 orelse C >= 127] of
        [] -> Key;
        _ -> throw({invalid_option, key})
    end;
checked(_) ->
    throw({invalid_option, key}).

cacerts(_Url, [_ | _] = Certs) ->
    case lists:all(fun erlang:is_binary/1, Certs) of
        true -> Certs;
        false -> throw({invalid_option, cacerts})
    end;
cacerts("https" ++ _, system) ->
    try public_key:cacerts_get() of
        [_ | _] -> system;
        _ -> throw({invalid_option, cacerts})
    catch
        error:_ -> throw({invalid_option, cacerts})
    end;
cacerts(_Url, system) ->
    system;
cacerts(_Url, _) ->
    throw({invalid_option, cacerts}).

positive(_Name, N) when is_integer(N), N > 0 -> N;
positive(Name, _) -> throw({invalid_option, Name}).

module(Mod) when is_atom(Mod) ->
    case code:ensure_loaded(Mod) of
        {module, Mod} ->
            case erlang:function_exported(Mod, post, 4) of
                true -> Mod;
                false -> throw({invalid_option, http})
            end;
        _ ->
            throw({invalid_option, http})
    end;
module(_) ->
    throw({invalid_option, http}).
