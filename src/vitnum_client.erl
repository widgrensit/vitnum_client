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

A 503, 429, timeout or lost connection is retried with the same body, so the
same `event_id` is sent each time and the server never records the event
twice. Anything else is returned as it is.

An event holds at most one of `payload` (a map, sent as it is) and
`payload_hash` (64 lowercase hex digits). With neither, only the fact that
the event happened is recorded. Never put personal data in `event_id`,
`kind`, `trace_id` or `parent_event_id`: they are hashed into the chain in
the clear.
""".

-export([new/1, send/2, commitment/2]).

-ifdef(TEST).
-export([answer/1, wait/1]).
-endif.

-export_type([client/0, event/0, receipt/0, error/0]).

-define(TIMEOUT, 5000).
-define(ATTEMPTS, 3).
-define(MAX_WAIT, 2000).

-type client() :: #{
    url := string(),
    key := binary(),
    timeout := pos_integer(),
    attempts := pos_integer(),
    http := module()
}.

-type event() :: #{
    event_id := binary(),
    ai_system := binary(),
    kind := binary(),
    occurred_at := binary() | integer(),
    trace_id => binary(),
    parent_event_id => binary(),
    payload => map(),
    payload_hash => binary()
}.

-type receipt() :: #{
    event_id := binary(),
    sequence_num := non_neg_integer(),
    event_hash := binary(),
    stream => binary(),
    content_mode => binary()
}.

-type error() ::
    unauthorized
    | event_id_conflict
    | {invalid_event, Field :: binary(), Code :: binary()}
    | {refused, Status :: pos_integer(), Code :: binary()}
    | {unavailable, term()}.

-doc """
Make a client. `url` is the server's base URL, `key` its bearer key or
`{env, Name}` to read it from the environment. `timeout` (milliseconds, 5000
by default) bounds each attempt and `attempts` (3) how many are made.
""".
-spec new(map()) -> {ok, client()} | {error, {invalid_option, atom()}}.
new(Opts) when is_map(Opts) ->
    try
        {ok, #{
            url => url(maps:get(url, Opts, undefined)),
            key => key(maps:get(key, Opts, undefined)),
            timeout => positive(timeout, maps:get(timeout, Opts, ?TIMEOUT)),
            attempts => positive(attempts, maps:get(attempts, Opts, ?ATTEMPTS)),
            http => module(maps:get(http, Opts, vitnum_client_httpc))
        }}
    catch
        throw:{invalid_option, _} = Invalid -> {error, Invalid}
    end.

-doc """
Send one event. Returns its receipt, the same one for a retry of a stored
event.
""".
-spec send(client(), event()) -> {ok, receipt()} | {error, error()}.
send(#{url := Url, key := Key} = Client, Event) ->
    Body = iolist_to_binary(json:encode(body(Event))),
    Headers = [
        {"authorization", "Bearer " ++ binary_to_list(Key)},
        {"content-type", "application/json"}
    ],
    attempt(Client, Url ++ "/v1/events", Headers, Body, 1).

-doc """
The HMAC-SHA256 of `Content` under `Key`, as `payload_hash` wants it. Use a
key you keep, so that a short or guessable content cannot be confirmed by
hashing guesses.
""".
-spec commitment(binary(), iodata()) -> binary().
commitment(Key, Content) when is_binary(Key) ->
    binary:encode_hex(crypto:mac(hmac, sha256, Key, Content), lowercase).

attempt(#{attempts := Max, timeout := Timeout, http := Http} = Client, Url, Headers, Body, N) ->
    case answer(Http:post(Url, Headers, Body, Timeout)) of
        {retry, Reason, _Wait} when N >= Max ->
            {error, {unavailable, Reason}};
        {retry, _Reason, Wait} ->
            timer:sleep(Wait),
            attempt(Client, Url, Headers, Body, N + 1);
        Done ->
            Done
    end.

answer({ok, Status, _Headers, Body}) when Status =:= 200; Status =:= 201 ->
    receipt(decoded(Body));
answer({ok, 401, _Headers, _Body}) ->
    {error, unauthorized};
answer({ok, 409, _Headers, _Body}) ->
    {error, event_id_conflict};
answer({ok, 400, _Headers, Body}) ->
    case decoded(Body) of
        #{~"error" := ~"invalid_event", ~"field" := Field, ~"code" := Code} ->
            {error, {invalid_event, Field, Code}};
        Other ->
            {error, {refused, 400, code(Other)}}
    end;
answer({ok, Status, Headers, _Body}) when Status =:= 429; Status =:= 503 ->
    {retry, {status, Status}, wait(Headers)};
answer({ok, Status, _Headers, _Body}) when Status =:= 502; Status =:= 504 ->
    {retry, {status, Status}, 250};
answer({ok, Status, _Headers, Body}) ->
    {error, {refused, Status, code(decoded(Body))}};
answer({error, Reason}) ->
    {retry, Reason, 250}.

receipt(#{~"event_id" := Id, ~"sequence_num" := Seq, ~"event_hash" := Hash} = Body) when
    is_binary(Id), is_integer(Seq), Seq >= 0, is_binary(Hash)
->
    Labels = labels(Body),
    {ok, Labels#{event_id => Id, sequence_num => Seq, event_hash => Hash}};
receipt(_Other) ->
    {error, {unavailable, malformed_receipt}}.

labels(Body) ->
    #{
        Key => V
     || {Name, Key} <- [{~"stream", stream}, {~"content_mode", content_mode}],
        V <- [maps:get(Name, Body, undefined)],
        is_binary(V)
    }.

decoded(Body) ->
    try json:decode(Body) of
        Map when is_map(Map) -> Map;
        _ -> #{}
    catch
        error:_ -> #{}
    end.

code(#{~"error" := Code}) when is_binary(Code) -> Code;
code(_) -> ~"unknown".

wait(Headers) ->
    case lists:keyfind("retry-after", 1, Headers) of
        {_, Value} when is_list(Value) ->
            case string:to_integer([C || C <- Value, is_integer(C), C >= 0]) of
                {Seconds, _} when is_integer(Seconds), Seconds >= 0 ->
                    min(Seconds * 1000, ?MAX_WAIT);
                _ ->
                    1000
            end;
        _ ->
            1000
    end.

body(#{event_id := Id, ai_system := System, kind := Kind, occurred_at := At} = Event) ->
    Optional = maps:with([trace_id, parent_event_id, payload, payload_hash], Event),
    Optional#{event_id => Id, ai_system => System, kind => Kind, occurred_at => rfc3339(At)}.

rfc3339(At) when is_binary(At) ->
    At;
rfc3339(Micros) when is_integer(Micros) ->
    Text = calendar:system_time_to_rfc3339(Micros, [{unit, microsecond}, {offset, "Z"}]),
    unicode:characters_to_binary(Text).

url(Url) when is_binary(Url) ->
    case uri_string:parse(Url) of
        #{scheme := Scheme, host := Host} when
            (Scheme =:= ~"https" orelse Scheme =:= ~"http"), Host =/= ~""
        ->
            string:trim(binary_to_list(Url), trailing, "/");
        _ ->
            throw({invalid_option, url})
    end;
url(_) ->
    throw({invalid_option, url}).

key({env, Name}) when is_list(Name) ->
    case os:getenv(Name) of
        false -> throw({invalid_option, key});
        Value -> key(list_to_binary(Value))
    end;
key(<<"vtn_", _/binary>> = Key) ->
    case [C || <<C>> <= Key, C =< 32 orelse C >= 127] of
        [] -> Key;
        _ -> throw({invalid_option, key})
    end;
key(_) ->
    throw({invalid_option, key}).

positive(_Name, N) when is_integer(N), N > 0 -> N;
positive(Name, _) -> throw({invalid_option, Name}).

module(Mod) when is_atom(Mod) -> Mod;
module(_) -> throw({invalid_option, http}).
