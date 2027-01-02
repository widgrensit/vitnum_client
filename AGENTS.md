# vitnum_client

Public, MIT. The customer-side client for the Vitnum evidence API
(widgrensit/vitnum, private, PolyForm Perimeter). It runs inside customers'
own releases, so it stays small and dependency-light.

## Rules

- Public repo: no secrets, no lab or personal details, nothing from the
  private vitnum repo except the documented HTTP contract.
- Follow the server's contract (`POST /v1/events`): event ids are stable
  across retries so a retry never records an event twice; content goes as a
  hash by default and never as plain personal data.
- The gakudan sink must never crash or block an agent run longer than its
  configured timeout; failures are returned as `{error, _}` so gakudan's
  `on_error` policy decides.
- No third-party HTTP or JSON libraries: httpc and the OTP json module.
- Every change goes through a PR and the BEAM-lib gate.
