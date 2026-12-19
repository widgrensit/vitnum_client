-module(vitnum_client_app).
-moduledoc false.
-behaviour(application).

-export([start/2, stop/1]).

start(_Type, _Args) ->
    case inets:start(httpc, [{profile, vitnum_client}]) of
        {ok, _} -> vitnum_client_sup:start_link();
        {error, {already_started, _}} -> vitnum_client_sup:start_link();
        {error, _} = Error -> Error
    end.

stop(_State) ->
    _ = inets:stop(httpc, vitnum_client),
    ok.
