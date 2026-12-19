-module(vitnum_client_fake_http).
-moduledoc "Answers posts from a script kept in the calling process.".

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

post(Url, Headers, Body, Timeout) ->
    put({?MODULE, sent}, [{Url, Headers, Body, Timeout} | list(sent)]),
    [Answer | Rest] = list(answers),
    put({?MODULE, answers}, Rest),
    Answer.
