# ARCHITECTURE

Why this thing is shaped the way it is. Read before "improving" anything.

---

## The chain

```
┌────────┐   HTTPS    ┌────────────┐   tunnel    ┌─────────────┐   pipes   ┌──────────────┐
│ Notion │ ─────────▶ │ Cloudflare │ ──────────▶ │ cloudflared │ ────────▶ │ Node bridge  │
└────────┘            │    edge    │             │  connector  │  HTTP     │  :8766       │
                      └────────────┘             └─────────────┘           └──────┬───────┘
                                                                                  │ stdio
                                                                                  ▼
                                                                          ┌──────────────┐
                                                                          │  MCP server  │
                                                                          │   (child)    │
                                                                          └──────────────┘
```

Four links. **Each one fails differently, and each has its own status code.**
Learning to read which link broke is most of the operational skill here — see
`TROUBLESHOOTING.md`.

---

## Why a tunnel instead of port forwarding

- No inbound firewall rule, no open port on a home router
- Works behind CGNAT
- Free TLS, stable hostname
- The origin binds **loopback only** — the tunnel is the sole path in, so a
  misconfigured firewall cannot accidentally expose it

The tradeoff: you have added a dependency on Cloudflare and on a local
connector process staying alive. That connector is the single most fragile part
of the system. Hence the keepalive.

---

## Why zero dependencies

The bridge uses `node:http` and nothing else. This is not minimalism for its own
sake.

**The bug that forced it:** on the reference machine, a socket that is written
to twice stalls forever on the second write. Standard HTTP stacks (uvicorn/h11
among them) write response headers and response body as **two separate socket
writes**. The result was a server that would accept a request, compute a
correct answer, return HTTP 200 — and deliver **zero bytes of body**. The
client hung until timeout.

No HTTP configuration fixes this, because the split lives inside the HTTP stack.
The only fix is to control the write yourself:

```js
const buf = Buffer.from(JSON.stringify(payload), "utf8");
res.writeHead(status, { "Content-Length": String(buf.length), ... });
res.end(buf);
```

One buffer. One `writeHead`. One `end`. Every framework you might add back is a
chance for something to re-split that write.

**Corollary:** the upstream MCP server is spoken to over **stdio pipes**, not
TCP, because pipes are not affected by this at all. That is the entire reason
the bridge proxies stdio rather than just reverse-proxying an HTTP MCP server.

---

## Why an origin guard timer

Cloudflare gives an origin roughly 100 seconds to respond. Three outcomes:

| Origin behaviour | Result |
|---|---|
| Responds quickly | Fine |
| Responds slowly, under the limit | Fine |
| **Never responds** | Connector wedges; subsequent requests degrade |

A request that hangs forever is strictly worse than one that fails fast. So the
bridge arms a timer at ~90s (just under Cloudflare's limit) that guarantees
*something* is sent, and caps individual tool calls at ~75s so a slow tool
produces a clean tool-level error rather than tripping the guard.

The `answered` boolean is what makes this safe: the guard and the real handler
race, and exactly one wins. Without it you get "headers already sent" crashes.

---

## Why the build marker in `/healthz`

This is the single most valuable operational trick in the kit.

A health check that asserts on HTTP 200 tells you *something is listening on
that port*. It does **not** tell you:

- whether it is your current code or a stale process from three deploys ago
- whether a completely unrelated service grabbed the port
- whether your restart actually took effect

So `/healthz` returns a hardcoded string — `"build": "mcp-bridge-v1"` — and
every check asserts on **that string**, never the status code. Bump it whenever
you change the file. A restart that "succeeded" but still reports the old marker
means your restart did not take.

---

## Why local fallback tools

The bridge serves `bridge_run_command`, `bridge_read_text` and
`bridge_write_file` itself, independent of the upstream child.

The reasoning is asymmetric risk: **losing the tunnel is survivable, but losing
the ability to fix the machine remotely is not.** If the upstream MCP server
crashes and the only tools were upstream tools, you have a remote box you can
reach but cannot repair. The fallback tools mean the bridge can always be used
to diagnose and restart its own upstream.

They are also why the bridge answers `initialize` itself rather than proxying
it: a client must be able to connect and list tools even while the child is
still booting or permanently broken.

---

## Why TOFU pinning exists (and is off by default)

Copying a 43-character token by hand between a terminal and a web form is
error-prone. Trust-on-first-use lets the bridge accept the first token a
matching client presents and pin it permanently.

The tradeoff is real: during the pinning window, **anyone who reaches the
endpoint with a plausible User-Agent can claim it**. That is why it is off by
default, gated on a User-Agent pattern, and only ever pins once.

If you arm it: arm it, connect immediately, then confirm `"pinned": true` in
`/healthz`. Do not leave it armed and unclaimed.

---

## Why the keepalive checks the public edge, not just the process

Three things can be true simultaneously:

- the bridge process is alive
- the connector process is alive
- **the public URL still returns 530**

Connectors can be running but deregistered, holding stale connections, or
duplicated. The only proof the system works is an actual HTTPS request to the
actual public hostname, cache-busted. That is why step 4 of the keepalive exists
and why it recycles the connector on failure rather than trusting process state.

**Exactly one connector.** Two connectors serving one hostname produce random,
intermittent failures that look like network flakiness and waste hours.

---

## The real weak point

Not the bridge. Not the tunnel. **The scheduler that runs the keepalive.**

In the deployment this kit came from, the whole system ran fine for weeks. Then
the scheduled trigger silently stopped firing. Nothing noticed. Hours later the
connector received a terminate signal (machine sleep), and with no keepalive
running, nothing brought it back. The service was down for ~16 hours and the
only symptom was a 530 in someone else's UI.

The logs told the story exactly:

```
04:33  bridge OK on loopback      ← last keepalive run, everything healthy
04:33  edge healthz = 200
       ...nothing...              ← scheduler stopped firing here
11:38  Initiating graceful shutdown due to signal terminated   ← connector dies
11:38  no more connections active and exiting
                                  ← nobody left to restart it
```

Two independent failures, sixteen hours apart, and only the second one was
visible. So: **verify the schedule fires, and check back later that
`LastRunTime` is still advancing.** Registration is not execution, and execution
once is not execution forever.
