-module(vitnum_client_fake_http).
-moduledoc "Answers posts from a script kept in the calling process.".
-behaviour(vitnum_client).

-export([post/4, script/1, sent/0]).

script(Answers) ->
    put({?MODULE, answers}, Answers),
    put({?MODULE, sent}, []),
    ok.

sent() ->
    lists:reverse(list(sent)).

list(Name) ->
    case get({?MODULE, Name}) of
        L when is_list(L) -> L;
        _ -> []
    end.

post(Url, Headers, Body, Opts) ->
    put({?MODULE, sent}, [{Url, Headers, Body, Opts} | list(sent)]),
    [Answer | Rest] = list(answers),
    put({?MODULE, answers}, Rest),
    echo(Answer, Body).

%% `@sent@` in a scripted body stands for the event_id that was posted.
echo({ok, Status, Headers, Answer}, Body) when is_binary(Answer) ->
    case json:decode(Body) of
        #{~"event_id" := Id} when is_binary(Id) ->
            {ok, Status, Headers, binary:replace(Answer, ~"@sent@", Id, [global])};
        _ ->
            {ok, Status, Headers, Answer}
    end;
echo(Answer, _Body) ->
    Answer.
