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
  event as canonical JSON, sent with `commitment_scheme`
  `jcs-hmac-sha256-v1`. `Key` is `{env, Name}` holding at least 32 bytes in
  base64 (recommended, so the key is read for each event and kept out of the
  run's state), or a binary of at least 32 bytes. Keep the key and the events
  to show later what a hash stood for.
- `full`: the event itself. Tool inputs and outputs in `detail` may hold
  personal data, which cannot be erased from the chain later.

With `hashed` or `full`, an event larger than 1 MiB (as `erlang:external_size/1`
counts it) is not sent and gives `{error, {invalid_event, too_large}}`.

`source` names a numbered source (`m:vitnum_client_source`) started for
`ai_system` in your own supervision tree; each event is then numbered, so
the server can tell an event the sink lost from one that never happened.
The source's client then sends, so the sink takes none of `url`, `key`,
`timeout`, `attempts`, `deadline`, `cacerts` or `http`, and a send takes
at most a second for the source to answer and the source client's
`deadline`. A source for another AI system, one that is not running and
one that does not answer fail the event with
`{error, {invalid_option, source}}`, `{error, {unavailable, source_closed}}`
and `{error, {unavailable, timeout}}`.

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
-define(MAX_CONTENT, 1048576).
-define(TRANSPORT, [url, key, timeout, attempts, deadline, cacerts, http]).

-export([init/1, record/2, payload/1, commitment_input/1]).

-doc "The `content` option: what of each event leaves the agent.".
-type content() :: none | full | {hashed, binary() | {env, string()}}.
-type state() :: #{
    client := vitnum_client:client() | atom(),
    ai_system := binary(),
    content := content(),
    receipt_file := file:filename_all() | undefined
}.

-doc false.
-spec init(map()) -> {ok, state()} | {error, term()}.
init(#{source := Name} = Opts) when is_atom(Name), Name =/= undefined ->
    case maps:keys(maps:with(?TRANSPORT, Opts)) of
        [] -> settings(Name, Opts);
        [Option | _] -> {error, {invalid_option, Option}}
    end;
init(#{source := _}) ->
    {error, {invalid_option, source}};
init(Opts) ->
    case vitnum_client:new(maps:with(?TRANSPORT, Opts)) of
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

-doc false.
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
            try vitnum_client:send(Client, Body) of
                {ok, Receipt} -> kept(State, Receipt);
                {error, _} = Error -> Error
            catch
                error:badarg when is_atom(Client) -> {error, {invalid_option, source}}
            end
    catch
        throw:{invalid_event, _} = Invalid -> {error, Invalid};
        throw:{ambiguous_event, _} = Ambiguous -> {error, Ambiguous};
        throw:{invalid_option, content} -> {error, {unavailable, commitment_key_unavailable}};
        error:_ -> {error, {invalid_event, unencodable}}
    end.

-doc """
The event as the JSON object that `full` sends and `hashed` hashes: atoms
become strings, tuples become lists, and any other term, including an
integer beyond 2^53 - 1 that JSON cannot hold exactly, its printed form. A
hash covers this JSON, not the original term, so terms with the same JSON
(`{a, b}` and `[a, b]`, `x` and `~"x"`, `1` and `1.0`) share a hash.
""".
-spec payload(map()) -> map().
payload(Event) ->
    jsonable(maps:with([type, run_id, timestamp, actor, agent_id, turn, detail], Event)).

-doc """
The bytes that `{hashed, Key}` signs: `payload/1` as RFC 8785 canonical JSON
(`vitnum_client:canonical/1`), which every Vitnum client writes the same way.
To check a hash later, recompute `HMAC-SHA256(Key, commitment_input(Event))`
and compare it, as lowercase hex, with the chain's `payload_hash`; for events
recorded before 0.2.0, use 0.1.0's `commitment_input/1`. Terms that
JSON has no form for (pids, references, funs) are in their printed form,
which may change between OTP releases: keep this binary next to the event if
`detail` holds such terms.
""".
-spec commitment_input(map()) -> binary().
commitment_input(Event) ->
    vitnum_client:canonical(payload(Event)).

content(none, _Event) ->
    #{};
content(full, Event) ->
    #{payload => payload(sized(Event))};
content({hashed, Ref}, Event) ->
    #{
        payload_hash => vitnum_client:commitment(
            commitment_key(Ref), commitment_input(sized(Event))
        ),
        commitment_scheme => vitnum_client:commitment_scheme()
    }.

%% Bounds the work of encoding and hashing content the model may control.
sized(Event) ->
    case erlang:external_size(Event) =< ?MAX_CONTENT of
        true -> Event;
        false -> throw({invalid_event, too_large})
    end.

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
jsonable(N) when is_integer(N), abs(N) < 1 bsl 53 ->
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
