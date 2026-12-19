-module(vitnum_gakudan_audit).
-moduledoc """
A gakudan audit sink that records each event in Vitnum.

```erlang
{gakudan, [{default_audit, {vitnum_gakudan_audit, #{
    url => ~"https://vitnum.example.eu",
    key => {env, "VITNUM_KEY"},
    ai_system => ~"claims-triage",
    content => {hashed, {env, "VITNUM_COMMITMENT_KEY"}},
    receipt_file => "/var/lib/agents/vitnum-receipts.jsonl",
    on_error => fail_closed
}}}]}
```

Each gakudan event becomes one Vitnum event of kind `gakudan.<type>`, with the
run id as its trace id. Its event id is derived from the event itself, so a
retry of the same event is never recorded twice.

`content` decides what leaves the agent:

- `none` (the default): only that the event happened.
- `{hashed, Key}`: the HMAC-SHA256 under `Key` of the event as canonical JSON
  (keys sorted, no spaces). Keep `Key` and the events to show later what a
  hash stood for.
- `full`: the event itself. Tool inputs and outputs in `detail` may hold
  personal data, which cannot be erased from the chain later.

`receipt_file` appends each receipt as a JSON line, to keep receipts outside
the Vitnum database.

A failure is returned as `{error, Reason}`, so gakudan's `on_error` decides
whether the run stops or goes on. A send takes at most `timeout` times
`attempts` plus the waits between them.
""".

-include_lib("kernel/include/logger.hrl").

-export([init/1, record/2, payload/1]).

-type content() :: none | full | {hashed, binary()}.
-type state() :: #{
    client := vitnum_client:client(),
    ai_system := binary(),
    content := content(),
    receipt_file := file:filename() | undefined
}.

-spec init(map()) -> {ok, state()} | {error, term()}.
init(Opts) ->
    case vitnum_client:new(maps:with([url, key, timeout, attempts, http], Opts)) of
        {ok, Client} -> settings(Client, Opts);
        {error, _} = Error -> Error
    end.

settings(Client, Opts) ->
    maybe
        {ok, System} ?= ai_system(maps:get(ai_system, Opts, undefined)),
        {ok, Content} ?= content(maps:get(content, Opts, none)),
        {ok, File} ?= receipt_file(maps:get(receipt_file, Opts, undefined)),
        {ok, #{client => Client, ai_system => System, content => Content, receipt_file => File}}
    end.

-spec record(state(), map()) -> ok | {error, term()}.
record(#{client := Client, ai_system := System, content := Content} = State, Event) ->
    #{type := Type, run_id := RunId, timestamp := Millis} = Event,
    Payload = payload(Event),
    Json = canonical(Payload),
    Base = #{
        event_id => event_id(Json),
        ai_system => System,
        kind => <<"gakudan.", (atom_to_binary(Type))/binary>>,
        occurred_at => Millis * 1000,
        trace_id => RunId
    },
    case vitnum_client:send(Client, maps:merge(Base, content(Content, Payload, Json))) of
        {ok, Receipt} -> kept(State, Receipt);
        {error, _} = Error -> Error
    end.

-doc """
The event as the JSON object that `full` sends and `hashed` hashes: atoms
become strings, tuples become lists, and any other term its printed form.
""".
-spec payload(map()) -> map().
payload(Event) ->
    jsonable(maps:with([type, run_id, timestamp, actor, agent_id, turn, detail], Event)).

content(none, _Payload, _Json) -> #{};
content(full, Payload, _Json) -> #{payload => Payload};
content({hashed, Key}, _Payload, Json) -> #{payload_hash => vitnum_client:commitment(Key, Json)}.

event_id(Json) ->
    <<"gk-", (binary:part(binary:encode_hex(crypto:hash(sha256, Json), lowercase), 0, 40))/binary>>.

kept(#{receipt_file := undefined}, _Receipt) ->
    ok;
kept(#{receipt_file := File}, Receipt) ->
    case file:write_file(File, [json:encode(Receipt), $\n], [append]) of
        ok ->
            ok;
        {error, Reason} ->
            ?LOG_WARNING(#{msg => "vitnum receipt not kept", file => File, reason => Reason}),
            ok
    end.

canonical(Term) ->
    iolist_to_binary(json:encode(Term, fun sorted/2)).

sorted(Map, Encode) when is_map(Map) ->
    json:encode_key_value_list(lists:keysort(1, [{K, V} || K := V <- Map]), Encode);
sorted(Other, Encode) ->
    json:encode_value(Other, Encode).

jsonable(Map) when is_map(Map) ->
    #{key(K) => jsonable(V) || K := V <- Map};
jsonable(List) when is_list(List) ->
    case io_lib:printable_unicode_list(List) andalso List =/= [] of
        true -> unicode:characters_to_binary(List);
        false -> [jsonable(E) || E <- List]
    end;
jsonable(Tuple) when is_tuple(Tuple) ->
    [jsonable(E) || E <- tuple_to_list(Tuple)];
jsonable(Atom) when is_boolean(Atom); Atom =:= null ->
    Atom;
jsonable(Atom) when is_atom(Atom) ->
    atom_to_binary(Atom);
jsonable(Bin) when is_binary(Bin) ->
    case unicode:characters_to_binary(Bin) of
        Bin -> Bin;
        _ -> #{~"base64" => base64:encode(Bin)}
    end;
jsonable(N) when is_integer(N), abs(N) < 1 bsl 63 ->
    N;
jsonable(F) when is_float(F) ->
    F;
jsonable(Other) ->
    iolist_to_binary(io_lib:format("~0p", [Other])).

key(K) when is_atom(K) -> atom_to_binary(K);
key(K) when is_binary(K) -> K;
key(K) -> iolist_to_binary(io_lib:format("~0p", [K])).

ai_system(System) when is_binary(System), byte_size(System) > 0, byte_size(System) =< 255 ->
    {ok, System};
ai_system(_) ->
    {error, {invalid_option, ai_system}}.

content(none) ->
    {ok, none};
content(full) ->
    {ok, full};
content({hashed, {env, Name}}) when is_list(Name) ->
    case os:getenv(Name) of
        Value when is_list(Value), length(Value) >= 16 -> {ok, {hashed, list_to_binary(Value)}};
        _ -> {error, {invalid_option, content}}
    end;
content({hashed, Key}) when is_binary(Key), byte_size(Key) >= 16 ->
    {ok, {hashed, Key}};
content(_) ->
    {error, {invalid_option, content}}.

receipt_file(undefined) -> {ok, undefined};
receipt_file(File) when is_list(File); is_binary(File) -> {ok, File};
receipt_file(_) -> {error, {invalid_option, receipt_file}}.
