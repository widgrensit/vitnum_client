-module(vitnum_client_httpc).
-moduledoc false.

-export([post/4]).

-spec post(string(), [{string(), string()}], binary(), pos_integer()) ->
    {ok, pos_integer(), [{string(), string()}], binary()} | {error, term()}.
post(Url, Headers, Body, Timeout) ->
    {ContentType, Rest} = take("content-type", Headers),
    Request = {Url, Rest, ContentType, Body},
    HttpOpts = [{timeout, Timeout}, {connect_timeout, Timeout}, {ssl, tls()}],
    case httpc:request(post, Request, HttpOpts, [{body_format, binary}]) of
        {ok, {{_Version, Status, _Reason}, RespHeaders, RespBody}} when
            is_integer(Status), Status > 0, is_list(RespHeaders), is_binary(RespBody)
        ->
            {ok, Status, [{text(K), text(V)} || {K, V} <- RespHeaders, is_list(K), is_list(V)],
                RespBody};
        {ok, Other} ->
            {error, {unexpected_response, Other}};
        {error, Reason} ->
            {error, Reason}
    end.

text(Chars) ->
    [C || C <- Chars, is_integer(C), C >= 0, C =< 16#10FFFF].

take(Name, Headers) ->
    {value, {_, Value}, Rest} = lists:keytake(Name, 1, Headers),
    {Value, Rest}.

tls() ->
    [
        {verify, verify_peer},
        {cacerts, public_key:cacerts_get()},
        {customize_hostname_check, [{match_fun, public_key:pkix_verify_hostname_match_fun(https)}]}
    ].
