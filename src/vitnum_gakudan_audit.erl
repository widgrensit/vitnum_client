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
run id as its trace id and a random event id. A retry of a send reuses the same
body, so the event is still recorded once. Run ids are sent in the clear and
cannot be erased: never put names or customer numbers in them.

`content` decides what leaves the agent:

- `none` (the default): only that the event happened.
- `{hashed, Key}`: the HMAC-SHA256 under `Key` of `commitment_input/1`, the
  event as canonical JSON. `Key` is `{env, Name}` holding at least 32 bytes in
  base64 (recommended, so the key is read for each event and kept out of the
  run's state), or a binary of at least 32 bytes. Keep the key and the events
  to show later what a hash stood for.
- `full`: the event itself. Tool inputs and outputs in `detail` may hold
  personal data, which cannot be erased from the chain later.

`receipt_file` appends each receipt as a JSON line, to keep receipts outside
the Vitnum database. A new file is created readable by its owner only; rotate
it like any log.

A failure is returned as `{error, Reason}`, so gakudan's `on_error` decides
whether the run stops or goes on. A send takes at most `deadline`
milliseconds, 10000 by default. Pass keys as `{env, Name}`, never as literals
in a run's config: gakudan keeps the run config and the sink's state.
""".

-include_lib("kernel/include/logger.hrl").

-define(BYTES, ~"$bytes").
-define(MIN_KEY, 32).

-export([init/1, record/2, payload/1, commitment_input/1]).

-type content() :: none | full | {hashed, binary() | {env, string()}}.
-type state() :: #{
    client := vitnum_client:client(),
    ai_system := binary(),
    content := content(),
    receipt_file := file:filename_all() | undefined
}.

-spec init(map()) -> {ok, state()} | {error, term()}.
init(Opts) ->
    case
        vitnum_client:new(maps:with([url, key, timeout, attempts, deadline, cacerts, http], Opts))
    of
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
    try
        Base = #{
            event_id => event_id(),
            ai_system => System,
            kind => <<"gakudan.", (atom_to_binary(Type))/binary>>,
            occurred_at => Millis * 1000,
            trace_id => run_id(RunId)
        },
        maps:merge(Base, content(Content, Event))
    of
        Body ->
            case vitnum_client:send(Client, Body) of
                {ok, Receipt} -> kept(State, Receipt);
                {error, _} = Error -> Error
            end
    catch
        throw:{invalid_event, _} = Invalid -> {error, Invalid};
        throw:{ambiguous_event, _} = Ambiguous -> {error, Ambiguous};
        throw:{invalid_option, content} -> {error, {unavailable, commitment_key_unavailable}};
        error:_ -> {error, {invalid_event, unencodable}}
    end.

-doc """
The event as the JSON object that `full` sends and `hashed` hashes: atoms
become strings, tuples become lists, and any other term its printed form.
""".
-spec payload(map()) -> map().
payload(Event) ->
    jsonable(maps:with([type, run_id, timestamp, actor, agent_id, turn, detail], Event)).

-doc """
The bytes that `{hashed, Key}` signs: `payload/1` as JSON with object keys
sorted by their UTF-8 bytes and no spaces. To check a hash later, recompute
`HMAC-SHA256(Key, commitment_input(Event))` and compare it, as lowercase hex,
with the chain's `payload_hash`. Terms that JSON has no form for (pids,
references, funs) are in their printed form, which may change between OTP
releases: keep this binary next to the event if `detail` holds such terms.
Numbers are in the OTP `json` form, which for floats (`1.0`, `1.0e21`)
differs from JavaScript and RFC 8785, so to check a hash outside Erlang
keep this binary rather than re-encoding the event.
""".
-spec commitment_input(map()) -> binary().
commitment_input(Event) ->
    iolist_to_binary(json:encode(payload(Event), fun sorted/2)).

content(none, _Event) ->
    #{};
content(full, Event) ->
    #{payload => payload(Event)};
content({hashed, Ref}, Event) ->
    #{payload_hash => vitnum_client:commitment(commitment_key(Ref), commitment_input(Event))}.

event_id() ->
    <<"gk-", (binary:encode_hex(crypto:strong_rand_bytes(20), lowercase))/binary>>.

run_id(RunId) when is_binary(RunId), byte_size(RunId) > 0, byte_size(RunId) =< 255 ->
    Control = [C || <<C>> <= RunId, C < 32 orelse C =:= 127],
    case Control =:= [] andalso unicode:characters_to_binary(RunId) =:= RunId of
        true -> RunId;
        false -> throw({invalid_event, run_id})
    end;
run_id(_) ->
    throw({invalid_event, run_id}).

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

sorted(Map, Encode) when is_map(Map) ->
    json:encode_key_value_list(lists:keysort(1, [{K, V} || K := V <- Map]), Encode);
sorted(Other, Encode) ->
    json:encode_value(Other, Encode).

jsonable(Map) when is_map(Map) ->
    Pairs = [{key(K), jsonable(V)} || K := V <- Map],
    Object = maps:from_list(Pairs),
    case map_size(Object) =:= length(Pairs) andalso not is_map_key(?BYTES, Object) of
        true -> Object;
        false -> throw({ambiguous_event, [K || {K, _} <- Pairs]})
    end;
jsonable(List) when is_list(List) ->
    case proper(List) of
        false -> printed(List);
        true -> list(List)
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
        _ -> #{?BYTES => base64:encode(Bin)}
    end;
jsonable(N) when is_integer(N), abs(N) < 1 bsl 63 ->
    N;
jsonable(F) when is_float(F) ->
    F;
jsonable(Other) ->
    printed(Other).

list(List) ->
    case io_lib:printable_unicode_list(List) andalso List =/= [] of
        true -> unicode:characters_to_binary(List);
        false -> [jsonable(E) || E <- List]
    end.

proper([_ | Tail]) -> proper(Tail);
proper([]) -> true;
proper(_) -> false.

printed(Term) ->
    unicode:characters_to_binary(io_lib:format("~0tp", [Term])).

key(K) when is_atom(K) ->
    atom_to_binary(K);
key(K) when is_binary(K) ->
    case unicode:characters_to_binary(K) of
        K -> K;
        _ -> printed(K)
    end;
key(K) ->
    printed(K).

ai_system(System) when is_binary(System), byte_size(System) > 0, byte_size(System) =< 255 ->
    {ok, System};
ai_system(_) ->
    {error, {invalid_option, ai_system}}.

content(none) ->
    {ok, none};
content(full) ->
    {ok, full};
content({hashed, {env, Name} = Ref}) when is_list(Name) ->
    try commitment_key(Ref) of
        _ -> {ok, {hashed, Ref}}
    catch
        throw:{invalid_option, content} = Invalid -> {error, Invalid}
    end;
content({hashed, Key}) when is_binary(Key), byte_size(Key) >= ?MIN_KEY ->
    {ok, {hashed, Key}};
content(_) ->
    {error, {invalid_option, content}}.

commitment_key({env, Name}) ->
    try base64:decode(os:getenv(Name, "")) of
        Key when byte_size(Key) >= ?MIN_KEY -> Key;
        _ -> throw({invalid_option, content})
    catch
        error:_ -> throw({invalid_option, content})
    end;
commitment_key(Key) ->
    Key.

receipt_file(undefined) ->
    {ok, undefined};
receipt_file(File) when is_list(File); is_binary(File) ->
    case filelib:is_regular(File) of
        true ->
            {ok, File};
        false ->
            maybe
                ok ?= file:write_file(File, ~"", [append]),
                ok ?= file:change_mode(File, 8#600),
                {ok, File}
            else
                {error, _} -> {error, {invalid_option, receipt_file}}
            end
    end;
receipt_file(_) ->
    {error, {invalid_option, receipt_file}}.
