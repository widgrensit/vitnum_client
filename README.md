# vitnum_client

Erlang client for [Vitnum](https://vitnum.eu)'s evidence API: send AI events,
keep the receipts, and record gakudan agent runs in a verifiable chain.

Pre-release. The API follows the Vitnum server and may change before 1.0.

## Send an event

```erlang
{ok, Client} = vitnum_client:new(#{url => ~"https://vitnum.example.eu", key => {env, "VITNUM_KEY"}}),
{ok, #{sequence_num := Seq, event_hash := Hash}} = vitnum_client:send(Client, #{
    event_id => ~"claims-42-step-3",
    ai_system => ~"claims-triage",
    kind => ~"model.call",
    occurred_at => erlang:system_time(microsecond),
    payload_hash => vitnum_client:commitment(CommitmentKey, Bytes)
}).
```

Busy answers, timeouts and lost connections are retried with the same body,
so an event is never recorded twice.

## Record gakudan runs

```erlang
{gakudan, [{default_audit, {vitnum_gakudan_audit, #{
    url => ~"https://vitnum.example.eu",
    key => {env, "VITNUM_KEY"},
    ai_system => ~"claims-triage",
    content => {hashed, {env, "VITNUM_COMMITMENT_KEY"}},
    receipt_file => "/var/lib/agents/vitnum-receipts.jsonl"
}}}]}
```

`content` is `none` by default: only that each event happened leaves the
agent. `{hashed, Key}` sends an HMAC of the event, `full` the event itself.

## Licence

MIT. The Vitnum server is a separate product with its own licence.
