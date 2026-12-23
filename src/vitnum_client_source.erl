-module(vitnum_client_source).
-moduledoc """
A numbered source: one sending process, from start to stop, that numbers
every event it sends for one AI system, so the Vitnum server and its
verifier can tell an event that never arrived from one that never happened
(ADR 0003 of the server).

```erlang
{ok, Client} = vitnum_client:new(#{url => Url, key => {env, "VITNUM_KEY"}}),
{ok, Source} = vitnum_client_source:start_link(#{
    client => Client, ai_system => ~"claims-triage", name => claims_source
}),
{ok, Receipt} = vitnum_client:send(claims_source, Event),
ok = vitnum_client:close(claims_source).
```

Put it in your own supervision tree with `child_spec/1`. It makes a random
`source` when it starts, so a restarted source is a new one, and gives
each event the next `source_seq`. An event sent again with the same
`event_id`, after `{unavailable, _}`, keeps its number, so the server stores
it once; a number is kept for at most 10,000 events awaiting a retry.

A number the server refused the event for (any 4xx answer but
`source_seq_conflict`) never reached the chain, so the source sends a
`vitnum.heartbeat` with it instead, and the source shows no gap for an
event that was refused rather than lost.

Each receipt carries the AI system's `heartbeat_interval`. While it is set,
the source sends a `vitnum.heartbeat` whenever it has numbered nothing for
that many seconds, so a loss after its last event shows within one
interval. `vitnum_client:close/1`, or a supervisor stopping it, sends
`vitnum.source_closed` last; a source that crashes sends none, and the
server reports it silent.

Sends run in the caller's process; the source only hands out numbers, so it
never holds a send up.
""".
-behaviour(gen_server).

-export([start_link/1, child_spec/1, send/2, close/1, id/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-export_type([source/0]).

-define(PENDING, 10000).
-define(ALPHABET, ~"abcdefghijklmnopqrstuvwxyz234567").
-define(HEARTBEAT, ~"vitnum.heartbeat").
-define(CLOSED, ~"vitnum.source_closed").

-type source() :: pid() | atom().

-doc """
Start a source.

- `client`: a client from `vitnum_client:new/1`.
- `ai_system`: the slug of the one AI system it sends for.
- `name`: an atom to register it under, so callers need no pid.
""".
-spec start_link(map()) -> gen_server:start_ret().
start_link(#{client := Client, ai_system := System} = Opts) when
    is_map(Client), is_binary(System)
->
    case maps:get(name, Opts, undefined) of
        undefined ->
            gen_server:start_link(?MODULE, {Client, System}, []);
        Name when is_atom(Name) ->
            gen_server:start_link({local, Name}, ?MODULE, {Client, System}, [])
    end.

-doc """
A worker child spec for `start_link/1`. Its shutdown leaves the close the
client's `deadline` and a second more.
""".
-spec child_spec(map()) -> supervisor:child_spec().
child_spec(#{client := Client} = Opts) ->
    #{
        id => maps:get(name, Opts, ?MODULE),
        start => {?MODULE, start_link, [Opts]},
        shutdown => vitnum_client:deadline(Client) + 1000
    }.

-doc false.
-spec send(source(), vitnum_client:event()) ->
    {ok, vitnum_client:receipt()} | {error, vitnum_client:error()}.
send(Source, #{event_id := EventId, ai_system := System, kind := Kind} = Event) when
    is_binary(EventId)
->
    ok = vitnum_client:own_kind(Kind),
    case number(Source, {number, EventId, System}) of
        {ok, Client, _System, Id, Seq} ->
            Result = vitnum_client:send_numbered(Client, Event, #{source => Id, source_seq => Seq}),
            gen_server:cast(Source, {sent, EventId, Seq, outcome(Result)}),
            Result;
        {error, _} = Error ->
            Error;
        wrong_system ->
            error(badarg)
    end;
send(_Source, _Event) ->
    error(badarg).

-doc false.
-spec close(source()) -> ok | {error, vitnum_client:error()}.
close(Source) ->
    case number(Source, close) of
        {ok, Client, System, Id, Seq} -> last(Client, System, Id, Seq);
        {error, _} = Error -> Error;
        wrong_system -> error(badarg)
    end.

last(Client, System, Id, Seq) ->
    case
        vitnum_client:send_numbered(Client, own(System, ?CLOSED), #{source => Id, source_seq => Seq})
    of
        {ok, _} -> ok;
        {error, _} = Error -> Error
    end.

-doc "The source's random id, as the chain shows it.".
-spec id(source()) -> binary().
id(Source) ->
    case gen_server:call(Source, id) of
        Id when is_binary(Id) -> Id
    end.

-spec number(source(), term()) ->
    {ok, vitnum_client:client(), binary(), binary(), pos_integer()}
    | wrong_system
    | {error, {unavailable, source_closed}}.
number(Source, Request) ->
    try gen_server:call(Source, Request) of
        {ok, Client, System, Id, Seq} when
            is_binary(System), is_binary(Id), is_integer(Seq), Seq > 0
        ->
            {ok, vitnum_client:client(Client), System, Id, Seq};
        wrong_system ->
            wrong_system
    catch
        exit:{noproc, _} -> {error, {unavailable, source_closed}};
        exit:{normal, _} -> {error, {unavailable, source_closed}}
    end.

%% Whether the server stored the event: a receipt says yes, a 4xx says no,
%% and anything else may be either.
outcome({ok, Receipt}) ->
    {stored, maps:get(heartbeat_interval, Receipt, undefined)};
outcome({error, {refused, 409, ~"source_seq_conflict"}}) ->
    unknown;
outcome({error, {refused, Status, _}}) when Status < 500 ->
    refused;
outcome({error, {invalid_event, _, _}}) ->
    refused;
outcome({error, unauthorized}) ->
    refused;
outcome({error, event_id_conflict}) ->
    refused;
outcome({error, _}) ->
    unknown.

-doc false.
init({Client, System}) ->
    process_flag(trap_exit, true),
    {ok, #{
        client => Client,
        ai_system => System,
        id => random_id(),
        next => 1,
        pending => #{},
        interval => undefined,
        last => now_ms(),
        beating => #{},
        timer => undefined,
        closed => false
    }}.

-doc false.
handle_call({number, EventId, System}, _From, #{ai_system := System} = State) ->
    #{client := Client, id := Id, pending := Pending} = State,
    case Pending of
        #{EventId := Seq} ->
            {reply, {ok, Client, System, Id, Seq}, State};
        #{} ->
            {Seq, State1} = take(State),
            {reply, {ok, Client, System, Id, Seq}, State1#{pending := held(EventId, Seq, Pending)}}
    end;
handle_call({number, _EventId, _System}, _From, State) ->
    {reply, wrong_system, State};
handle_call(id, _From, #{id := Id} = State) ->
    {reply, Id, State};
handle_call(close, _From, #{client := Client, ai_system := System, id := Id} = State) ->
    {Seq, State1} = take(State),
    {stop, normal, {ok, Client, System, Id, Seq}, State1#{closed := true}};
handle_call(_Request, _From, State) ->
    {reply, {error, unknown_call}, State}.

-doc false.
handle_cast({sent, EventId, Seq, Outcome}, #{pending := Pending} = State) ->
    State1 =
        case Pending of
            #{EventId := Seq} when Outcome =/= unknown ->
                State#{pending := maps:remove(EventId, Pending)};
            #{} ->
                State
        end,
    {noreply, settled(Seq, Outcome, State1)};
handle_cast(_Msg, State) ->
    {noreply, State}.

-doc false.
handle_info(beat, State) ->
    {noreply, scheduled(beat(State#{timer := undefined}))};
handle_info({'DOWN', Ref, process, _Pid, _Reason}, #{beating := Beating} = State) ->
    {noreply, State#{beating := maps:remove(Ref, Beating)}};
handle_info({'EXIT', _Pid, Reason}, State) when Reason =/= normal ->
    {stop, Reason, State};
handle_info(_Info, State) ->
    {noreply, State}.

-doc false.
terminate(Reason, #{closed := false, client := Client, ai_system := System, id := Id} = State) when
    Reason =:= normal; Reason =:= shutdown; element(1, Reason) =:= shutdown
->
    {Seq, _} = take(State),
    _ = last(Client, System, Id, Seq),
    ok;
terminate(_Reason, _State) ->
    ok.

%% A heartbeat is due when nothing has been numbered for one interval.
beat(#{interval := Interval, last := Last} = State) when is_integer(Interval) ->
    case now_ms() - Last >= Interval * 1000 of
        true ->
            {Seq, State1} = take(State),
            filler(Seq, State1);
        false ->
            State
    end;
beat(State) ->
    State.

settled(_Seq, {stored, Interval}, State) ->
    scheduled(State#{interval := interval(Interval)});
settled(Seq, refused, State) ->
    filler(Seq, State);
settled(_Seq, _Outcome, State) ->
    State.

interval(N) when is_integer(N), N > 0 -> N;
interval(_) -> undefined.

%% Sends a heartbeat with `Seq` from a process of its own; its outcome comes
%% back as any send's, but a refused heartbeat is not replaced.
filler(Seq, #{client := Client, ai_system := System, id := Id, beating := Beating} = State) ->
    Self = self(),
    {_Pid, Ref} = spawn_monitor(fun() ->
        Result = vitnum_client:send_numbered(
            Client, own(System, ?HEARTBEAT), #{source => Id, source_seq => Seq}
        ),
        case outcome(Result) of
            refused -> ok;
            Outcome -> gen_server:cast(Self, {sent, none, Seq, Outcome})
        end
    end),
    State#{beating := Beating#{Ref => Seq}}.

own(System, Kind) ->
    #{
        event_id => iolist_to_binary([
            ~"vitnum-", binary:encode_hex(crypto:strong_rand_bytes(16), lowercase)
        ]),
        ai_system => System,
        kind => Kind,
        occurred_at => os:system_time(microsecond)
    }.

take(#{next := Seq} = State) ->
    {Seq, scheduled(State#{next := Seq + 1, last := now_ms()})}.

%% At most ?PENDING numbers wait for a retry; past that the lowest is let go.
held(EventId, Seq, Pending) when map_size(Pending) < ?PENDING ->
    Pending#{EventId => Seq};
held(EventId, Seq, Pending) ->
    {Oldest, _} = maps:fold(
        fun
            (Id, S, {_, Low}) when S < Low -> {Id, S};
            (_Id, _S, Acc) -> Acc
        end,
        {none, Seq},
        Pending
    ),
    (maps:remove(Oldest, Pending))#{EventId => Seq}.

scheduled(#{interval := undefined, timer := Timer} = State) ->
    cancel(Timer),
    State#{timer := undefined};
scheduled(#{interval := Interval, last := Last, timer := Timer} = State) when
    is_integer(Interval), is_integer(Last)
->
    cancel(Timer),
    Wait =
        case Last + Interval * 1000 - now_ms() of
            Left when Left > 0 -> Left;
            _Due -> 0
        end,
    State#{timer := erlang:send_after(Wait, self(), beat)}.

cancel(undefined) ->
    ok;
cancel(Timer) ->
    _ = erlang:cancel_timer(Timer),
    ok.

%% 26 characters of lowercase base32, 130 random bits.
random_id() ->
    <<Bits:130, _:6>> = crypto:strong_rand_bytes(17),
    <<<<(binary:at(?ALPHABET, (Bits bsr (5 * (25 - I))) band 31))>> || I <- lists:seq(0, 25)>>.

-spec now_ms() -> integer().
now_ms() ->
    erlang:monotonic_time(millisecond).
