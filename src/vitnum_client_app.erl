-module(vitnum_client_app).
-moduledoc false.
-behaviour(application).

-export([start/2, stop/1]).

-spec start(application:start_type(), term()) -> {ok, pid()} | {error, term()}.
start(_Type, _Args) ->
    case inets:start(httpc, [{profile, vitnum_client}]) of
        {ok, _} -> supervised();
        {error, {already_started, _}} -> supervised();
        {error, _} = Error -> Error
    end.

supervised() ->
    case vitnum_client_sup:start_link() of
        {ok, Pid} -> {ok, Pid};
        ignore -> {error, ignore};
        {error, _} = Error -> Error
    end.

-spec stop(term()) -> ok.
stop(_State) ->
    _ = inets:stop(httpc, vitnum_client),
    ok.
