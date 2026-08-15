# BUILD SPEC

The required contract. `reference/bridge.js` already satisfies all of it —
prefer adapting that file. If you write your own, it must satisfy every rule
here.

---

## 1. Architecture

```
Notion → Cloudflare edge → cloudflared connector → Node bridge (127.0.0.1:PORT) → stdio MCP child
```

- The bridge binds **loopback only**. The tunnel is the sole path in.
- The bridge is **zero-dependency**: `node:http` and other builtins only. No MCP
  SDK, no express, no framework. See `ARCHITECTURE.md` for why.
- The upstream MCP server is a **child process spoken to over stdio pipes**,
  never over TCP.

---

## 2. Endpoint contract

| Method | Path | Auth | Response |
|---|---|---|---|
| GET | `/healthz` | none | 200 + JSON containing a hardcoded **build marker** |
| GET | `/.well-known/oauth-protected-resource` | none | 200 + resource metadata |
| POST | `/mcp` | Bearer | 200 + JSON-RPC result |
| GET | `/mcp` | Bearer | 405 |
| any | anything else | none | 404 |

Unauthenticated `/mcp` → **401** plus:

```
WWW-Authenticate: Bearer realm="mcp-bridge", resource_metadata="https://<host>/.well-known/oauth-protected-resource"
```

`/healthz` is deliberately unauthenticated so the keepalive can check it without
holding a credential. It must expose **no secrets** — status only.

---

## 3. The ten rules

Each one exists because its absence caused a real, hard-to-diagnose outage.

### 1. Exactly one socket write per response
Build the body into a `Buffer`, set an explicit `Content-Length`, then
`writeHead()` once and `end(buf)` once. Never stream a response in multiple
writes.

*Why:* on some stacks a socket written to twice stalls forever on the second
write. Frameworks that write headers and body separately produce a response that
returns 200 but delivers **zero bytes**. No HTTP setting fixes it because the
split is inside the HTTP stack itself.

### 2. Talk to the upstream over stdio pipes, not TCP
Pipes are immune to rule 1's failure mode. Spawn the MCP server as a child and
exchange newline-delimited JSON-RPC over stdin/stdout.

### 3. `Connection: close` and `Cache-Control: no-store`
On every response.

### 4. An origin guard timer that always answers
Cloudflare allows an origin roughly **100 seconds**. Set a guard at ~90s that
fires a 504 if no handler responded, and cap individual tool calls lower (~75s).
Use a single `answered` boolean so the guard and the real handler can never both
send.

*Why:* a request that never gets any response is worse than a slow error — it
wedges the connector.

### 5. `/healthz` must carry a hardcoded build marker
e.g. `"build": "mcp-bridge-v1"`. Bump it whenever the file changes.

*Why:* HTTP 200 only proves *something* is listening on that port. The marker
proves it is **your current code** and not a stale process from a previous run.
Every health check must assert on the marker, never the status code alone.

### 6. Local fallback tools
Serve 2–3 tools (`run_command`, `read_text`, `write_file`) from the bridge
itself, available even when the upstream child is dead.

*Why:* losing the tunnel is survivable. Losing the ability to remotely fix the
machine is not.

### 7. Bearer token from a file outside the repo
Refuse to start if no token is configured and TOFU is disabled — never silently
fall back to serving unauthenticated. Compare in constant time. Never log it.

### 8. Optional trust-on-first-use pinning
Accept the first token presented by a client whose User-Agent matches the
expected client, persist it, and accept only that one thereafter. Only ever pin
when nothing is pinned yet. **Off by default** (`BRIDGE_TOFU=1` to arm).

### 9. Structured JSONL access logging
Log at request **start** and **finish**: timestamp, method, path, status,
duration, byte count, upstream state, and whether an auth header was present —
**never the token itself**. A start with no matching finish is how you spot a
hang. Logging must never throw.

### 10. Upstream child auto-restart
Restart on exit with a backoff and a restart cap. Surface `spawns`, `restarts`,
`ready` and `lastError` in `/healthz`.

---

## 4. Configuration

Every value via environment variable, no hardcoded paths in logic:

| Variable | Default | Purpose |
|---|---|---|
| `BRIDGE_PORT` | `8766` | Listen port |
| `BRIDGE_HOST` | `127.0.0.1` | Bind address — keep on loopback |
| `BRIDGE_TOKEN_FILE` | — | Path to the bearer token |
| `BRIDGE_TOKEN` | — | Token via env (file preferred) |
| `BRIDGE_PIN_FILE` | — | Where TOFU persists the pinned token |
| `BRIDGE_LOG_FILE` | — | JSONL access log path |
| `BRIDGE_TOFU` | `0` | `1` arms trust-on-first-use |
| `BRIDGE_TOFU_UA` | `notion` | UA regex allowed to pin |
| `BRIDGE_GUARD_MS` | `90000` | Origin guard |
| `BRIDGE_TOOL_MS` | `75000` | Per-tool-call cap |
| `BRIDGE_CWD` | homedir | Default working directory |
| `BRIDGE_LOCAL_TOOLS` | on | `0` disables fallback tools |
| `BRIDGE_CHILD_CMD` | — | Upstream executable |
| `BRIDGE_CHILD_ARGS` | `[]` | JSON array of args |
| `BRIDGE_CHILD_CWD` | `BRIDGE_CWD` | Upstream working dir |
| `BRIDGE_CHILD_INIT_MS` | `60000` | Upstream handshake timeout |

---

## 5. Cloudflare tunnel

Use a **named tunnel**. Quick tunnels get a random URL that changes on every
restart; a remote MCP client needs a stable URL.

Verify subcommand syntax against `cloudflared tunnel --help` before running
anything. The flow: login → create named tunnel → route DNS hostname → write
`~/.cloudflared/config.yml` → run.

See `reference/config.yml.template` for the verified config structure.

---

## 6. Keepalive

Idempotent — safe to run every 10 minutes forever, acts only when something is
broken:

1. Rotate any log over ~20 MB.
2. `GET 127.0.0.1:PORT/healthz`; healthy **only if the body contains the build
   marker**. If not: kill the port holder, restart, re-verify.
3. Ensure **exactly one** connector process. Two connectors on one hostname
   cause random failures that look like intermittent network faults.
4. Hit the **public HTTPS URL** with a cache-busting param and require 200. A
   live local process plus a live connector process still does not prove the
   edge works. On failure, recycle the connector and re-check.
5. Append every decision to a timestamped boot log.

Schedule it every ~10 minutes **and** at logon. Then **prove the schedule
fires** — see rule below.

---

## 7. Verification — mandatory

### Step zero: `reference/selftest.ps1`

Run this **before** any Cloudflare work. It starts the bridge on spare loopback
ports with a throwaway token, exercises the full endpoint contract, the stdio
upstream proxy and child auto-restart, then cleans up. No tunnel, no domain and
no real MCP server required.

If it fails, fix the bridge before involving the tunnel. Debugging two layers
simultaneously is how days get lost.

### Then the five public proofs

Do not report success without pasting real output for each:

1. Loopback `/healthz` contains the build marker
2. Public `/mcp` unauthenticated → **401** (not 530, not 502)
3. Public `/mcp` authenticated `initialize` → **200** with real `result.serverInfo`
4. Public `/mcp` `tools/list` → expected tool count
5. Kill the bridge, run the keepalive, confirm it returns

`reference/verify.ps1` automates 1–5.

**Write JSON bodies to a file and use `curl --data-binary @file`.** Passing JSON
inline through a shell mangles the quoting and produces a misleading
`-32700 Parse error` that looks like a server bug but is a shell bug.

Then separately: confirm the scheduled task's `LastRunTime` actually advances
after ~15 minutes. Registration is not execution.

---

## 8. Deliverables

1. The bridge (single Node file, zero dependencies)
2. The keepalive script
3. Scheduled task registration **with proof it fires**
4. A short README: architecture, env vars, endpoint table, error decoder, and
   the exact verification commands
5. Pasted output of all five verification steps
