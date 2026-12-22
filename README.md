# vitnum_client

Erlang client for [Vitnum](https://vitnum.eu)'s evidence API: send AI events,
keep the receipts, and record gakudan agent runs in a verifiable chain.

Pre-release. The API follows the Vitnum server and may change before 1.0.

## Send an event

Add `vitnum_client` to your release and to your application's
`applications`, so its HTTP profile is started.

```erlang
{ok, Client} = vitnum_client:new(#{url => ~"https://vitnum.example.eu", key => {env, "VITNUM_KEY"}}),
{ok, #{sequence_num := Seq, event_hash := Hash}} = vitnum_client:send(Client, #{
    event_id => ~"claims-42-step-3",
    ai_system => ~"claims-triage",
    kind => ~"model.call",
    occurred_at => erlang:system_time(microsecond),
    payload_hash => vitnum_client:commitment_of(CommitmentKey, Content),
    commitment_scheme => vitnum_client:commitment_scheme()
}).
```

`commitment_scheme` names how `payload_hash` was made, so a verifier knows how
to recompute it; it needs a Vitnum server from 62102fa on, which accepts the
field.

Busy answers, timeouts and lost connections are retried with the same body,
so an event is never recorded twice, until `deadline` (10 s by default) runs
out. Redirects are not followed. The URL must be `https` except on loopback;
`cacerts` takes a private CA. With `{env, Name}` the key is read for each send
and never kept in process state.

`commitment_of/2` hashes the RFC 8785 canonical JSON of `Content` (a map as
`json:decode/1` returns it), which the Python, TypeScript, Go and Rust
clients write byte for byte the same, so a commitment can be checked from a
copy of the content in any of them. When the server cannot be reached, the
error is `{unavailable, Reason}` or `{unavailable, Reason, Cause}`, with the
same `Reason` names as those clients.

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
agent. `{hashed, Key}` sends an HMAC of `vitnum_gakudan_audit:commitment_input/1`
under a key of at least 32 bytes (in the environment as base64); `full` sends
the event itself. Event ids are random. Run ids are sent in the clear, so keep
names and customer numbers out of them. Pass keys as `{env, Name}`, never as
literals in a run's config, since gakudan keeps the run config.

## Licence

MIT. The Vitnum server is a separate product with its own licence.
