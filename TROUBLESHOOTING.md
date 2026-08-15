# TROUBLESHOOTING

Read this **before** changing anything. Almost every failure in this system is
one specific status code with one specific cause. Decode first, act second.

---

## The decoder

Run this and read the number:

```powershell
curl.exe -i https://YOUR-HOST/healthz
```

| Code | Which link broke | Cause | Fix |
|---|---|---|---|
| **530** (`error code: 1033`) | Cloudflare → connector | The connector is not running, or cannot reach the edge | Start `cloudflared`. Nothing to do with the client, the token, or MCP. |
| **502** | connector → bridge | Connector is up; **nothing is listening** on the configured origin port | Start the bridge. Check the port in `config.yml` matches `BRIDGE_PORT`. |
| **404** | reached the bridge | Path is wrong, or an ingress rule sent you to the wrong origin | Check the path. Check `config.yml` hostname matches. |
| **401** | reached the bridge | Auth gate working, token mismatch | Expected when testing unauthenticated. **This is a good sign.** |
| **405** | reached the bridge | You used GET on `/mcp` | Use POST. |
| **504** `origin_guard` | bridge → upstream | Nothing answered within the guard window | Upstream is hung. Check `/healthz` → `upstream.lastError`. |
| **200** | whole chain works | — | — |

**Key insight:** 530 and 502 are *different failures*. 530 means Cloudflare
never reached your machine. 502 means it reached your machine and found nothing
home. Do not debug the bridge when you have a 530 — the bridge is not involved.

---

## "Notion says: SSE error: Non-200 status code (530)"

Not a Notion problem. Not a token problem. Not an MCP protocol problem.

Your connector is down. Cloudflare could not reach your machine at all, so it
returned its own error page before anything of yours ran. Notion is faithfully
reporting what it received.

```powershell
Get-Process cloudflared          # is it even running?
Get-NetTCPConnection -LocalPort 8766 -State Listen   # is the bridge up?
```

Then run the keepalive script. That is exactly what it is for.

---

## `-32700 Parse error` when testing with curl

**This is almost always a shell bug, not a server bug.**

PowerShell and cmd mangle quoting in inline JSON. The server receives malformed
JSON and correctly reports a parse error, which sends you hunting a phantom bug
in your request handler.

Wrong:
```powershell
curl.exe -X POST ... --data '{"jsonrpc":"2.0",...}'
```

Right:
```powershell
$body = Join-Path $env:TEMP 'init.json'
Set-Content -Path $body -NoNewline -Encoding ascii -Value '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"v","version":"1"}}}'
curl.exe -X POST ... --data-binary "@$body"
```

---

## Health check passes but behaviour is stale/wrong

You are talking to a **stale process**. A previous instance still holds the port
and your restart silently did nothing.

```powershell
curl.exe -s http://127.0.0.1:8766/healthz
```

Check the `build` field against the `BUILD` constant in your `bridge.js`. If
they differ, kill the port holder:

```powershell
Get-NetTCPConnection -LocalPort 8766 -State Listen |
  ForEach-Object { Get-Process -Id $_.OwningProcess }
```

This is precisely why the build marker exists. Never assert on status code alone.

---

## Intermittent, random failures

Almost always **two connectors** running against one hostname.

```powershell
Get-Process cloudflared
```

More than one? Kill all but one. Requests were being split between connectors,
one of which pointed somewhere stale. The keepalive enforces exactly one.

---

## It worked for days, then died and never came back

The classic. Two independent failures:

1. The keepalive **scheduler stopped firing** (invisible — nothing alerts)
2. Later, the connector was terminated (sleep, logoff, reboot)

With no keepalive, nothing restarted it.

```powershell
Get-ScheduledTaskInfo -TaskName 'MCP Bridge Keepalive'
```

Look at `LastRunTime`. If it is hours old, the trigger is dead — that is your
root cause, not the connector. Re-register it and check back in 15 minutes to
confirm `LastRunTime` advances.

Confirm the shutdown cause in the connector log:
```
Initiating graceful shutdown due to signal terminated
```
That is an external kill (sleep/logoff), not a crash.

---

## Upstream child never becomes ready

```powershell
curl.exe -s http://127.0.0.1:8766/healthz
```

Read `upstream.lastError`, `upstream.spawns`, `upstream.restarts`.

- `spawns: 0` → `BRIDGE_CHILD_CMD` is empty or the executable path is wrong
- `restarts` climbing → it starts then immediately dies; run the child command
  manually in a terminal and read its stderr
- `initialize failed` → it started but does not speak MCP over stdio, or it
  prints non-JSON banner text to **stdout**. Anything an MCP stdio server writes
  to stdout must be JSON-RPC; diagnostics belong on stderr.

Meanwhile the `bridge_*` fallback tools still work — use them to debug.

---

## Tunnel connects, but the hostname 404s

Your `config.yml` `hostname:` does not match the DNS record you routed, or the
catch-all is not last.

```yaml
ingress:
  - hostname: mcp.example.com     # must match the routed DNS name exactly
    service: http://127.0.0.1:8766
  - service: http_status:404      # MUST be last
```

Also confirm the DNS record actually points at the tunnel and is proxied
(orange cloud), not a grey-cloud A record.

---

## Cannot tell whether DNS is even pointing at Cloudflare

```powershell
nslookup your-host.example.com
```

Cloudflare-proxied names resolve to Cloudflare ranges (e.g. `104.x`, `172.67.x`,
or IPv6 `2606:4700::/32`). If you see your home IP, the record is not proxied.

---

## Useful one-liners

```powershell
# What is holding the port?
Get-NetTCPConnection -LocalPort 8766 -State Listen | ForEach-Object { Get-Process -Id $_.OwningProcess }

# Tail the connector log
Get-Content .\logs\cloudflared-err.log -Tail 30

# Tail structured access log
Get-Content .\logs\access.jsonl -Tail 20

# Requests that started but never finished (hangs)
Get-Content .\logs\access.jsonl | ConvertFrom-Json |
  Group-Object t | Where-Object { $_.Count -eq 1 }

# Full self-heal
powershell -ExecutionPolicy Bypass -File .\keepalive.ps1

# Full re-verification
powershell -ExecutionPolicy Bypass -File .\verify.ps1
```
