-module(vitnum_client_fake_server).
-moduledoc """
A fake Vitnum server any process can post to: `start/1` takes a fun from the
posted event to `{Status, Body}`, and `posted/0` lists the events in the
order they came.
""".
-behaviour(vitnum_client).

-export([start/1, stop/0, posted/0, answer/1, receipt/1, post/4]).

start(Answer) ->
    stop(),
    Pid = spawn(fun() -> loop(Answer, []) end),
    true = register(?MODULE, Pid),
    ok.

stop() ->
    case whereis(?MODULE) of
        undefined ->
            ok;
        Pid when is_pid(Pid) ->
            Ref = monitor(process, Pid),
            exit(Pid, kill),
            receive
                {'DOWN', Ref, process, Pid, _} -> ok
            end
    end.

posted() ->
    call(posted).

answer(Answer) ->
    call({answer, Answer}).

%% A 201 receipt for `Event`, with the heartbeat interval given.
receipt(Interval) ->
    fun(#{~"event_id" := Id}) ->
        {201, #{
            ~"event_id" => Id,
            ~"sequence_num" => 1,
            ~"event_hash" => binary:copy(~"ab", 32),
            ~"heartbeat_interval" => Interval
        }}
    end.

post(_Url, _Headers, Body, _Opts) ->
    {Status, Answer} = call({post, json:decode(Body)}),
    {ok, Status, [], iolist_to_binary(json:encode(Answer))}.

call(Request) ->
    Ref = make_ref(),
    ?MODULE ! {Request, self(), Ref},
    receive
        {Ref, Reply} -> Reply
    after 5000 -> error(fake_server_timeout)
    end.

loop(Answer, Posted) ->
    receive
        {{post, Event}, From, Ref} ->
            From ! {Ref, Answer(Event)},
            loop(Answer, [Event | Posted]);
        {posted, From, Ref} ->
            From ! {Ref, lists:reverse(Posted)},
            loop(Answer, Posted);
        {{answer, New}, From, Ref} ->
            From ! {Ref, ok},
            loop(New, Posted)
    end.
