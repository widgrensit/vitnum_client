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
each event the next `source_seq` once the event is known to be well formed.
An event sent again with the same `event_id`, after `{unavailable, _}`, keeps
its number, so the server stores it once; a number is kept for at most
10,000 events awaiting a retry. A source that does not answer within a
second gives `{unavailable, timeout}`, and one that has stopped
`{unavailable, source_closed}`; neither raises.

A number the server refused the event for (any 4xx answer but
`source_seq_conflict`) never reached the chain, so a `vitnum.refused` event
is sent with it instead: the chain shows that an event was refused there,
not lost, and not what it held.

Each receipt carries the AI system's `heartbeat_interval`. While it is set,
the source sends a `vitnum.heartbeat` whenever it has numbered nothing for
that many seconds, so a loss after its last event shows within one
interval. A heartbeat that does not arrive is sent again, with the same
body, every five seconds and at the next interval, until it is stored;
while one waits, the source takes no new number for another, so an outage
leaves no run of missing numbers. At most 64 are in flight at once.

`vitnum_client:close/1`, or a supervisor stopping it, sends any heartbeat
still waiting, then `vitnum.source_closed` last; a source that crashes
sends none, and the server reports it silent.

Sends run in the caller's process; the source only hands out numbers, so it
never holds a send up. Its state, and so its crash reports, show the client
as `redacted`.
""".
-behaviour(gen_server).

-export([start_link/1, child_spec/1, send/2, close/1, id/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, format_status/1]).

-export_type([source/0]).

-define(PENDING, 10000).
-define(UNSENT, 1000).
-define(IN_FLIGHT, 64).
-define(CALL_MS, 1000).
-define(RETRY_MS, 5000).
-define(ALPHABET, ~"abcdefghijklmnopqrstuvwxyz234567").
-define(HEARTBEAT, ~"vitnum.heartbeat").
-define(CLOSED, ~"vitnum.source_closed").
-define(REFUSED, ~"vitnum.refused").

-type source() :: pid() | atom().

-doc """
Start a source.

- `client`: a client from `vitnum_client:new/1`.
- `ai_system`: the slug of the one AI system it sends for.
- `name`: an atom to register it under, so callers need no pid.
""".
-spec start_link(map()) -> gen_server:start_ret().
start_link(#{client := Client, ai_system := System} = Opts) when is_binary(System) ->
    case maps:get(name, Opts, undefined) of
        undefined ->
            gen_server:start_link(?MODULE, {Client, System}, []);
        Name when is_atom(Name) ->
            gen_server:start_link({local, Name}, ?MODULE, {Client, System}, [])
    end.

-doc """
A worker child spec for `start_link/1`. Its shutdown leaves the close the
client's `deadline` twice over and a second more: once for heartbeats still
waiting, once for the close.
""".
-spec child_spec(map()) -> supervisor:child_spec().
child_spec(#{client := Client} = Opts) ->
    #{
        id => maps:get(name, Opts, ?MODULE),
        start => {?MODULE, start_link, [Opts]},
        shutdown => 2 * vitnum_client:deadline(Client) + 1000
    }.

-doc false.
-spec send(source(), vitnum_client:event()) ->
    {ok, vitnum_client:receipt()} | {error, vitnum_client:error()}.
send(Source, #{event_id := EventId, ai_system := System, kind := Kind} = Event) when
    is_binary(EventId)
->
    ok = vitnum_client:own_kind(Kind),
    Fields = vitnum_client:fields(Event),
    case number(Source, {number, EventId, System}) of
        {ok, Client, _System, Id, Seq} ->
            Numbering = #{source => Id, source_seq => Seq},
            Result = vitnum_client:send_numbered(Client, Fields, Numbering),
            Outcome = outcome(Result),
            gen_server:cast(Source, {sent, EventId, Seq, Outcome}),
            _ =
                case Outcome of
                    refused -> spawn(fun() -> fill(Source, Client, System, Numbering) end);
                    _ -> ok
                end,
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
        {ok, Client, System, Id, Seq, Unsent} -> last(Client, System, Id, Seq, Unsent);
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
    | {ok, vitnum_client:client(), binary(), binary(), pos_integer(), [map()]}
    | wrong_system
    | {error, {unavailable, source_closed | timeout}}.
number(Source, Request) ->
    try gen_server:call(Source, Request, ?CALL_MS) of
        {ok, Client, System, Id, Seq} when
            is_binary(System), is_binary(Id), is_integer(Seq), Seq > 0
        ->
            {ok, vitnum_client:client(Client), System, Id, Seq};
        {ok, Client, System, Id, Seq, Unsent} when
            is_binary(System), is_binary(Id), is_integer(Seq), Seq > 0, is_list(Unsent)
        ->
            {ok, vitnum_client:client(Client), System, Id, Seq, [E || E <- Unsent, is_map(E)]};
        wrong_system ->
            wrong_system;
        _Other ->
            {error, {unavailable, source_closed}}
    catch
        exit:{timeout, _} -> {error, {unavailable, timeout}};
        exit:_ -> {error, {unavailable, source_closed}}
    end.

%% Sends what is still waiting, while the deadline allows, then the close.
last(Client, System, Id, Seq, Unsent) ->
    Until = erlang:monotonic_time(millisecond) + vitnum_client:deadline(Client),
    _ = [
        vitnum_client:send_numbered(Client, Event, #{source => Id, source_seq => N})
     || #{source_seq := N} = Event <- Unsent,
        erlang:monotonic_time(millisecond) < Until
    ],
    Fields = vitnum_client:fields(own(System, ?CLOSED)),
    case vitnum_client:send_numbered(Client, Fields, #{source => Id, source_seq => Seq}) of
        {ok, _} -> ok;
        {error, _} = Error -> Error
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

%% A `vitnum.refused` in place of a refused event, sent from the caller's
%% side so that a close in the meantime cannot lose it; the source, if it
%% still runs, sends it again should it not arrive.
fill(Source, Client, System, Numbering) ->
    Fields = vitnum_client:fields(own(System, ?REFUSED)),
    Outcome = outcome(vitnum_client:send_numbered(Client, Fields, Numbering)),
    gen_server:cast(Source, {filled, maps:merge(Fields, Numbering), Outcome}).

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
        unsent => #{},
        flying => #{},
        timer => undefined,
        retry => undefined,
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
handle_call(close, _From, State) ->
    #{client := Client, ai_system := System, id := Id, unsent := Unsent} = State,
    {Seq, State1} = take(State),
    Reply = {ok, Client, System, Id, Seq, waiting(Unsent)},
    {stop, normal, Reply, State1#{closed := true}};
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
    {noreply, learned(Outcome, State1)};
handle_cast({filled, #{source_seq := Seq} = Event, Outcome}, #{unsent := Unsent} = State) ->
    State1 =
        case Outcome of
            unknown -> State#{unsent := kept(Seq, Event, Unsent)};
            _ -> State#{unsent := maps:remove(Seq, Unsent)}
        end,
    {noreply, retried(learned(Outcome, State1))};
handle_cast(_Msg, State) ->
    {noreply, State}.

-doc false.
handle_info(beat, State) ->
    {noreply, scheduled(beat(State#{timer := undefined}))};
handle_info(retry, State) ->
    {noreply, retried(pumped(State#{retry := undefined}))};
handle_info({'DOWN', Ref, process, _Pid, _Reason}, #{flying := Flying} = State) ->
    {noreply, State#{flying := maps:remove(Ref, Flying)}};
handle_info({'EXIT', _Pid, Reason}, State) when Reason =/= normal ->
    {stop, Reason, State};
handle_info(_Info, State) ->
    {noreply, State}.

-doc false.
terminate(Reason, #{closed := false} = State) when
    Reason =:= normal; Reason =:= shutdown; element(1, Reason) =:= shutdown
->
    #{client := Client, ai_system := System, id := Id, unsent := Unsent} = State,
    {Seq, _} = take(State),
    _ = last(vitnum_client:client(Client), System, Id, Seq, waiting(Unsent)),
    ok;
terminate(_Reason, _State) ->
    ok.

-doc false.
format_status(#{state := State} = Status) when is_map(State) ->
    Status#{state := State#{client => redacted}};
format_status(Status) ->
    Status.

%% A heartbeat is due when nothing has been numbered for one interval. One
%% still waiting is sent again instead of taking a new number.
beat(#{interval := Interval, last := Last, unsent := Unsent} = State) when
    is_integer(Interval), is_integer(Last)
->
    case now_ms() - Last >= Interval * 1000 of
        true when map_size(Unsent) > 0 ->
            pumped(State#{last := now_ms()});
        true ->
            #{ai_system := System, id := Id} = State,
            {Seq, State1} = take(State),
            Event = maps:merge(
                vitnum_client:fields(own(System, ?HEARTBEAT)), #{source => Id, source_seq => Seq}
            ),
            pumped(State1#{unsent := kept(Seq, Event, Unsent)});
        false ->
            State
    end;
beat(State) ->
    State.

learned({stored, Interval}, State) ->
    scheduled(State#{interval := interval(Interval)});
learned(_Outcome, State) ->
    State.

interval(N) when is_integer(N), N > 0 -> N;
interval(_) -> undefined.

%% Sends the waiting heartbeats not already in flight, at most ?IN_FLIGHT
%% at once, each from a process of its own.
pumped(#{unsent := Unsent, flying := Flying, client := Client} = State) ->
    Busy = maps:values(Flying),
    Room =
        case ?IN_FLIGHT - map_size(Flying) of
            Free when Free > 0 -> Free;
            _Full -> 0
        end,
    Due = lists:sublist(
        [E || Seq := E <- maps:iterator(Unsent, ordered), not lists:member(Seq, Busy)], Room
    ),
    Self = self(),
    Started = maps:from_list([
        begin
            {_Pid, Ref} = spawn_monitor(fun() ->
                Outcome = outcome(
                    vitnum_client:send_numbered(vitnum_client:client(Client), Event, #{})
                ),
                gen_server:cast(Self, {filled, Event, Outcome})
            end),
            {Ref, Seq}
        end
     || #{source_seq := Seq} = Event <- Due
    ]),
    State#{flying := maps:merge(Flying, Started)}.

retried(#{unsent := Unsent, retry := undefined} = State) when map_size(Unsent) > 0 ->
    State#{retry := erlang:send_after(?RETRY_MS, self(), retry)};
retried(State) ->
    State.

%% At most ?UNSENT heartbeats wait; past that the lowest is given up.
kept(Seq, Event, Unsent) when map_size(Unsent) < ?UNSENT ->
    Unsent#{Seq => Event};
kept(Seq, Event, Unsent) ->
    (maps:remove(lists:min(maps:keys(Unsent)), Unsent))#{Seq => Event}.

waiting(Unsent) ->
    [E || _Seq := E <- maps:iterator(Unsent, ordered)].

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
