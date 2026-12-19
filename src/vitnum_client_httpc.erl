-module(vitnum_client_httpc).
-moduledoc false.
-behaviour(vitnum_client).

-export([post/4]).

-define(PROFILE, vitnum_client).
-define(MAX_BODY, 65536).

-spec post(string(), [{string(), string()}], binary(), #{
    timeout := pos_integer(), cacerts := [binary()] | system
}) -> vitnum_client:answer().
post(Url, Headers, Body, #{timeout := Timeout, cacerts := CaCerts}) ->
    {ContentType, Rest} = take("content-type", Headers),
    Request = {Url, Rest, ContentType, Body},
    try
        HttpOpts = [
            {timeout, Timeout},
            {connect_timeout, Timeout},
            {autoredirect, false},
            {autoretry, 0},
            {ssl, tls(CaCerts)}
        ],
        httpc:request(
            post, Request, HttpOpts, [{body_format, binary}, {max_body_size, ?MAX_BODY}], ?PROFILE
        )
    of
        {ok, {{_Version, Status, _Reason}, RespHeaders, RespBody}} when
            is_integer(Status), Status > 0, is_list(RespHeaders), is_binary(RespBody)
        ->
            {ok, Status, [{text(K), text(V)} || {K, V} <- RespHeaders, is_list(K), is_list(V)],
                RespBody};
        {ok, Other} ->
            {error, {unexpected_response, Other}};
        {error, Reason} ->
            {error, Reason}
    catch
        error:{failed_load_cacerts, _} -> {error, cacerts_unavailable};
        exit:{noproc, _} -> {error, profile_not_started}
    end.

text(Chars) ->
    [C || C <- Chars, is_integer(C), C >= 0, C =< 16#10FFFF].

take(Name, Headers) ->
    {value, {_, Value}, Rest} = lists:keytake(Name, 1, Headers),
    {Value, Rest}.

tls(CaCerts) ->
    [
        {verify, verify_peer},
        {cacerts, trusted(CaCerts)},
        {customize_hostname_check, [{match_fun, public_key:pkix_verify_hostname_match_fun(https)}]}
    ].

trusted(system) -> public_key:cacerts_get();
trusted(Certs) -> Certs.
