# Auth: logging in as the default admin

Upstream ships a local Thunder identity provider with a default admin. No
browser is needed to log in: the whole OAuth2 authorization-code flow can be
driven with curl. Proven by `tests/acceptance/02-smoke.sh`.

## Endpoints and credentials

- Thunder (IdP): `http://thunder.openchoreo.localhost:8080`
- Console: `http://openchoreo.localhost:8080`; API: `http://api.openchoreo.localhost:8080` (health at `/health`)
- OAuth client: `openchoreo-backstage-client` / `backstage-portal-secret`
- Default admin: `admin@openchoreo.dev` / `Admin@123`
- Redirect URI (what the console registers): `http://openchoreo.localhost:8080/api/auth/openchoreo-auth/handler/frame`

## The flow (5 steps, two of them flow-engine round trips)

1. `GET /oauth2/authorize?client_id&response_type=code&redirect_uri&scope=openid&state`
   → 302 to `/gate/signin?...&authId=..&executionId=..`. Both ids are needed later.
2. `POST /flow/execute` with `{executionId}` → `INCOMPLETE` response: a VIEW
   with `challengeToken` and `data.actions[]`. Pick the action whose
   `nextNode` is `credentials_auth` (`action_001`).
3. `POST /flow/execute` with `{executionId, action, challengeToken,
   inputs:{username, password}}` → `COMPLETE` with an `assertion` JWT.
   Gotchas: omitting `action` leaves the flow INCOMPLETE; omitting
   `challengeToken` gives `ICS-1002 challenge_token_invalid`.
4. `POST /oauth2/auth/callback` with `{authId, assertion}` → JSON whose body
   contains the redirect URI with `?code=...`. Extract the code.
5. `POST /oauth2/token` (form-encoded: `grant_type=authorization_code`, code,
   client id/secret, same redirect_uri) → JSON with `access_token`.

Thunder's flow engine is stateful. Login is a two-round-trip exchange (get
the challenge, then answer it), not a single credentials POST.

## Test shape

`wait_http` retries console and API up to 30×2 s for 2xx/3xx. Steps 1–5 above
run with curl + jq only. Failure paths print a truncated flow response and
decode the `errorAssertion` JWT payload for diagnosis.