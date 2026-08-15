# SECURITY

Read this before you build. It contains the one decision a machine cannot make
for you.

---

## What you are actually building

**A remote-control surface for your personal computer, exposed to the public
internet, protected by a single bearer token.**

That is not hyperbole. If the reference fallback tools are enabled, anyone
holding that token can run arbitrary shell commands and write arbitrary files as
your user. The tunnel does not reduce this — it is the delivery mechanism for
it.

This is a legitimate and useful thing to build. It is also genuinely dangerous
if you are careless. The difference is entirely in the decisions below.

---

## The decision only you can make

**What tool surface do you expose?**

| Surface | Risk | When it is appropriate |
|---|---|---|
| Read-only tools (search, read files) | Data exfiltration if the token leaks | Most use cases |
| Full shell + file write | Total machine compromise if the token leaks | You genuinely need remote repair |

The reference implementation ships **shell and file-write fallback tools
enabled**, because it was built for remote machine administration where losing
repair capability was the worse failure. **That may be the wrong default for
you.**

Disable them with `BRIDGE_LOCAL_TOOLS=0` if you do not need them. Expose the
narrowest useful set. Do not reflexively expose everything because the reference
does.

---

## Non-negotiable rules

### 1. Never create an unauthenticated endpoint that executes anything

Not temporarily. Not "just for debugging". Not behind an obscure path.

This is not hypothetical. The deployment this kit came from once carried an
unauthenticated `/hook` endpoint that executed shell commands, live on a public
hostname. It was found and removed. The `config.yml` still carries the warning:

> That origin was not running and is not the production bridge. The rule stayed
> routed with a dead origin, so anyone who started that script would have
> published it to the internet immediately. Until removal that script also
> carried an unauthenticated `/hook` endpoint that executed shell commands.

Obscurity is not authentication. Assume every path you expose will be scanned.

### 2. Never leave a routed ingress rule pointing at a dead port

A hostname routed to a port with nothing on it returns 502 — harmless *today*.
But the moment anyone starts anything on that port, it is instantly public with
no auth. **Delete the ingress rule**, do not merely stop the service.

### 3. Bind the origin to loopback only

`BRIDGE_HOST=127.0.0.1`. The tunnel is the only path in. Binding `0.0.0.0`
exposes you to your entire LAN and to any firewall misconfiguration.

### 4. Fresh, random, high-entropy token

32 bytes from a CSPRNG. Use `reference/make-token.ps1`. Never reuse a token from
another machine, a chat log, a screenshot, or this kit.

### 5. Never print, log, echo or commit credentials

Applies to the bearer token, the tunnel credentials JSON
(`<uuid>.json` — that file **is** a credential), and `cert.pem`. Reference them
by path. Use `reference/gitignore.template`. Never paste a token to an AI
assistant, including to "verify" it.

### 6. Refuse to start unauthenticated

If no token is configured and TOFU is not armed, the bridge must **exit**, not
serve. A bridge that silently degrades to open access is worse than one that
fails loudly.

---

## Strongly recommended: Cloudflare Access

A single bearer token is one secret away from total compromise. **Cloudflare
Access** puts an identity layer in front of the hostname — the request must pass
Access *before* it ever reaches your connector.

Benefits:
- A leaked bearer token alone is no longer sufficient
- Revoke by identity without rotating the token
- An audit log of who connected

It is free for small numbers of users. If you are exposing shell access, treat
this as close to mandatory.

Note: if your MCP client cannot complete an interactive Access login, use an
Access **service token** for that client rather than disabling Access.

---

## Token rotation

Rotating invalidates the connector config in Notion — plan for brief downtime.

1. Generate a new token to a new path
2. Point `BRIDGE_TOKEN_FILE` at it
3. Delete the pin file if TOFU was used (a stale pin keeps the old token valid)
4. Restart the bridge, confirm `knownTokens` in `/healthz`
5. Update the token in the Notion connector

**Rotate immediately if:** the token appeared in a chat, a screenshot, a commit,
a log file, or a shared terminal.

---

## What the access log must and must not contain

**Must:** timestamp, method, path, status, duration, byte count, upstream state,
whether an `Authorization` header was present.

**Must not:** the token value, request bodies containing secrets, full
environment dumps.

The reference logs `authorization: "present" | "absent"` — never the value.

---

## Threat model in one line

The bearer token is the only thing between the public internet and your user
account. Treat its confidentiality as equivalent to your login password, add
Cloudflare Access as a second layer, and expose the smallest tool surface that
does the job.
