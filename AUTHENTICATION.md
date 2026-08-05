# Authentication

UI authentication and OTLP authentication are separate. UI OIDC
authentication is implemented. OTLP bearer authentication is planned.

## UI authentication

The UI supports two modes:

| Mode | Behavior |
| --- | --- |
| `none` | Signalpond does not authenticate UI requests. |
| `oidc` | Signalpond authenticates UI requests with OpenID Connect. |

The default mode is `none`. In this mode, a deployment can keep the UI private
or use a reverse proxy for authentication. Signalpond does not consume an identity
header from the proxy.

Select OIDC authentication with:

```sh
--ui-auth oidc
```

OIDC mode uses these environment variables:

| Variable | Requirement | Purpose |
| --- | --- | --- |
| `SIGNALPOND_PUBLIC_URL` | Required | Sets the external base URL of Signalpond. |
| `SIGNALPOND_OIDC_AUTHORITY` | Required | Sets the complete OIDC issuer URL used for discovery. |
| `SIGNALPOND_OIDC_CLIENT_ID` | Required | Identifies Signalpond to the OIDC provider. |
| `SIGNALPOND_OIDC_CLIENT_SECRET` | Optional | Sets the secret for a confidential client. |

`SIGNALPOND_PUBLIC_URL` includes the scheme, host, optional port, and optional path
prefix. Signalpond does not construct security-sensitive URLs from the HTTP `Host`
header or forwarded headers.

The OIDC callback path is fixed:

```text
/auth/oidc/callback
```

For example, this public URL:

```text
https://signalpond.example.com
```

produces this callback URL:

```text
https://signalpond.example.com/auth/oidc/callback
```

The callback URL must exactly match a redirect URI registered for the OIDC
client.

In OIDC mode, every UI request first requires a valid session cookie. This
includes requests for static assets and live updates. Signalpond does not render or
return UI content before authentication.

If the request does not have a valid session and is not for the callback path,
Signalpond generates the OIDC state and PKCE values. It then redirects the browser
to the OIDC provider. A separate login route is not necessary.

The callback route processes the response from the OIDC provider. After a
successful code exchange and token validation, Signalpond creates the session and
redirects the browser to its original UI location.

The implementation does not provide a logout route. Sessions expire
according to their configured lifetime. A logout route can be added later if
the UI needs explicit local or provider logout.

The reverse proxy terminates public TLS and forwards all UI requests,
including the callback, to Signalpond.

The implementation uses these fixed protocol choices:

- Authorization Code flow
- PKCE with the `S256` challenge method
- `openid offline_access` scopes, with an `openid` fallback when the provider
  rejects `offline_access`
- `/auth/oidc/callback` callback path

A public-client registration uses PKCE without a client secret. A confidential
client reads its secret from `SIGNALPOND_OIDC_CLIENT_SECRET`. Signalpond does
not accept the secret as a command-line value.

The initial authorization rule permits every identity that the OIDC provider
allows to use the Signalpond client. A later version can add a required claim if a
deployment needs a narrower rule.

The temporary flow cookie contains the OIDC state, PKCE verifier, nonce,
original request target, and expiry. Signalpond encrypts and authenticates this
cookie. The cookie expires after five minutes.

The authenticated session is also an encrypted cookie. Its lifetime is the
token response's `expires_in` value, capped at eight hours. Signalpond requires a
positive `expires_in` value. It does not inspect the access token to find an
expiry. Signalpond generates a new cookie key at startup. A restart therefore
invalidates all sessions and unfinished authentication flows.

Signalpond validates an ID token, including its `exp` claim, when the provider
returns that token during initial authentication or refresh. Requests with an
existing Signalpond session validate only the expiry stored in the encrypted
session cookie. They do not validate the ID token again.

Cookies keep UI authentication stateless. Authentication does not create a
server-side session table or increase memory use when more users sign in.

## Planned OTLP authentication

OTLP ingestion is unauthenticated when no OTLP authentication option is
present. This mode is intended for a loopback listener or another trusted
network boundary.

Enable bearer authentication with:

```sh
--otlp-auth bearer
```

Bearer mode reads the token from this environment variable:

```text
SIGNALPOND_OTLP_AUTH_TOKEN
```

Signalpond fails during startup if bearer mode is selected and the variable is
absent or empty. This prevents a missing secret from silently disabling
authentication.

Signalpond does not accept the bearer token as a command-line value. It does not
print the token in startup output or diagnostics.

An OTLP client supplies the token in the standard HTTP header:

```http
Authorization: Bearer <token>
```

Most OTLP exporters can set this header through `OTEL_EXPORTER_OTLP_HEADERS` or
through their programmatic header configuration.

Signalpond returns `401 Unauthorized` when the header is absent, malformed, or has
the wrong token. The response includes this header:

```http
WWW-Authenticate: Bearer
```

Bearer authentication does not encrypt the token. Use it over loopback, or
put the OTLP listener behind TLS when telemetry crosses a network.

Mutual TLS and OAuth client-credential acquisition are not part of the initial
plan. A TLS proxy can terminate mutual TLS without adding TLS code to Signalpond.
The OTLP clients must still supply their client certificates.

## OIDC session renewal

OIDC session renewal uses these steps.

### Step 1: Reauthenticate background requests (implemented)

Return `401 Unauthorized` from an unauthenticated partial request when Signalpond
does not have a usable refresh token. Do not redirect the partial request to
the OIDC provider.

When `app.js` receives this response, it pauses polling and changes the live
update control to a sign-in button. The button opens
`/auth/oidc/reauthenticate` in a popup. This endpoint starts a new
authorization-code flow as a browser navigation. The reauthentication request
is separate from the partial request, so an HTML response from the OIDC
provider cannot be inserted into a telemetry list or table.

Permit only one reauthentication popup at a time. After successful
reauthentication, the popup sends a same-origin completion message to the
original page and closes itself. Resume polling without reloading the original
page. If reauthentication does not complete, keep polling paused and keep the
current page unchanged.

### Step 2: Request a refresh token (implemented)

Request the `openid offline_access` scopes during the authorization flow. Do
not inspect `scopes_supported` from the discovery document.

If the provider returns `invalid_scope`, restart the authorization flow once
with only the `openid` scope. Prevent another fallback so that the request
cannot enter a loop.

Keep a global variable and set it after the first `invalid_scope` response.
The retry and all future authorization requests then use only `openid`. The
provider is fixed at startup, and request handling does not need
synchronization for this variable.

Accept a successful authentication response without a refresh token. Store a
returned refresh token in an encrypted, `HttpOnly` browser-session cookie. A
session without a refresh token uses the Step 1 reauthentication flow when it
expires.

### Step 3: Refresh the session in the backend (implemented)

When the local Signalpond session has expired and a usable refresh token is
present, refresh it through the provider's token endpoint before handling the
requested UI route.

Use the refresh response's `expires_in` value, capped at eight hours, for the
new local session. Do not inspect the access token or refresh token for expiry
information. Validate a returned ID token once, including its `exp` claim. A
refresh response is permitted to omit the ID token.

If the refresh succeeds, create a new local session, rotate the refresh token
when the provider returns a replacement, add the updated cookies to the
original response, and continue handling the original request. For a polled
partial route, return the requested partial normally. Do not return `401`.

If the refresh token is absent, expired, revoked, or rejected, delete unusable
authentication cookies and return `401` for a partial request. `app.js` then
uses the Step 1 reauthentication flow.
