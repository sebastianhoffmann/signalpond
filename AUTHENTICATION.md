# Authentication

Signalpond controls UI authentication and OTLP authentication separately.

## UI authentication

The UI has these authentication modes:

| Mode | Function |
| --- | --- |
| `none` | Signalpond does not authenticate UI requests. |
| `oidc` | Signalpond authenticates UI requests with OpenID Connect (OIDC). |

The default mode is `none`. In this mode, anyone who can connect to the UI can
use it. Prevent access from untrusted networks, or use a reverse proxy that
authenticates each request.

Use this option to enable OIDC authentication:

```sh
--ui-auth oidc
```

Set these environment variables for OIDC authentication:

| Variable | Requirement | Function |
| --- | --- | --- |
| `SIGNALPOND_PUBLIC_URL` | Required | Specifies the external URL of Signalpond. |
| `SIGNALPOND_OIDC_AUTHORITY` | Required | Specifies the OIDC issuer URL. |
| `SIGNALPOND_OIDC_CLIENT_ID` | Required | Specifies the OIDC client ID. |
| `SIGNALPOND_OIDC_CLIENT_SECRET` | Optional | Specifies the secret for a confidential client. |

`SIGNALPOND_PUBLIC_URL` must contain the scheme and host. It can also contain
a port and a path prefix.

The OIDC callback path is:

```text
/auth/oidc/callback
```

Register the complete callback URL with the OIDC provider. For example, if
`SIGNALPOND_PUBLIC_URL` is `https://signalpond.example.com`, register this
URL:

```text
https://signalpond.example.com/auth/oidc/callback
```

OIDC mode protects all UI requests. This protection includes static files and
partial updates. The OIDC provider controls which identities can use
Signalpond.

Signalpond stores authentication data in encrypted cookies. The cookies are
`HttpOnly` and `SameSite=Lax`. Signalpond also sets `Secure` when
`SIGNALPOND_PUBLIC_URL` uses HTTPS.

The local session lifetime is the `expires_in` value from the token response.
The maximum lifetime is eight hours. Signalpond creates a new cookie key at
startup. A restart ends all current sessions.

Signalpond requests a refresh token. If the provider returns one, Signalpond
uses it to renew an expired local session. The original UI request continues
after a successful renewal.

The refresh token is optional. If Signalpond cannot renew the session, a
partial request returns `401 Unauthorized`. The UI stops polling and shows a
sign-in button. The sign-in window does not reload the current page.

Signalpond does not provide a logout endpoint.

## OTLP authentication

OTLP ingestion does not use authentication by default.

Use this option to require a bearer token:

```sh
--otlp-auth bearer
```

Set the token in this environment variable:

```text
SIGNALPOND_OTLP_AUTH_TOKEN
```

Signalpond does not start if this variable is absent or empty. Signalpond does
not accept the token as a command-line value. Signalpond does not write the
token to startup output.

The OTLP client must send this header:

```http
Authorization: Bearer <token>
```

If the header is absent, malformed, or incorrect, Signalpond returns
`401 Unauthorized` with this header:

```http
WWW-Authenticate: Bearer
```

Bearer authentication does not encrypt the token. Use a protected connection
when the OTLP client and Signalpond are on different hosts.
