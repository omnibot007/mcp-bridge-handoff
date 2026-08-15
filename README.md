# MCP Bridge Handoff Kit

Everything needed to build a **self-hosted MCP bridge** that lets Notion's
"Custom MCP server" connector reach an MCP server running on your own machine —
no cloud VM, no port forwarding, no inbound firewall rules.

Derived from a working production deployment. Every rule in here exists because
its absence caused a real outage.

```
Notion → Cloudflare edge → cloudflared connector → Node bridge (127.0.0.1:PORT) → stdio MCP child
```

## Quick start

1. **Read [`SECURITY.md`](SECURITY.md) first.** Make the one decision a machine
   can't make for you: what tool surface to expose.
2. **Read [`START-HERE.md`](START-HERE.md).** It contains the exact prompt to
   paste into Devin (or any coding agent) to build and deploy this.
3. **Run `reference/selftest.ps1`** before any Cloudflare work — it proves the
   bridge logic on spare loopback ports with no tunnel, no domain, and no MCP
   server required. 31 checks. If it fails, fix the bridge before touching the
   tunnel.
4. Tick every box in [`CHECKLIST.md`](CHECKLIST.md) with pasted evidence.

## What's in here

| File | Purpose |
|---|---|
| [`START-HERE.md`](START-HERE.md) | Orientation + the Devin prompt |
| [`BUILD-SPEC.md`](BUILD-SPEC.md) | The contract: endpoints, 10 rules, env vars |
| [`ARCHITECTURE.md`](ARCHITECTURE.md) | How it works and why each decision exists |
| [`TROUBLESHOOTING.md`](TROUBLESHOOTING.md) | Error decoder (530 vs 502 vs 404 vs 401) |
| [`SECURITY.md`](SECURITY.md) | Threat model + hard constraints |
| [`CHECKLIST.md`](CHECKLIST.md) | Tick-box definition of done |
| `reference/bridge.js` | Working zero-dependency bridge (31-check tested) |
| `reference/selftest.ps1` | Proves the bridge before Cloudflare is involved |
| `reference/selftest-upstream.js` | Fake stdio MCP server used by the self-test |
| `reference/keepalive.ps1` | Idempotent self-healing supervisor |
| `reference/verify.ps1` | The five public-edge proofs (needs the tunnel) |
| `reference/register-task.ps1` | Scheduled task + proof it actually fires |
| `reference/make-token.ps1` | Token generation that never prints the token |
| `reference/config.yml.template` | cloudflared ingress config |
| `reference/gitignore.template` | Keeps credentials out of git |

## Platform note

`bridge.js` is pure Node and runs anywhere. The `.ps1` scripts are
Windows/PowerShell — on macOS or Linux, translate them to bash + systemd or
launchd. The logic and the rules carry over unchanged.

## Status of the reference implementation

`reference/bridge.js` passes a 31-check self-test end to end:

- Refuses to start with no token (won't silently become an open relay)
- `/healthz` build marker, 401 + `WWW-Authenticate`, 405 on GET, 404, clean
  `-32700` on bad JSON without crashing
- Authenticated `initialize` → 200 with `serverInfo`
- Access log never contains the token (explicitly asserted)
- stdio upstream proxy works: `tools/list` merges upstream + fallback tools,
  `tools/call` round-trips over pipes
- Auto-restart works: killing the child respawns it; proxy still works after

## License

This kit is for personal use. No warranty. Read `SECURITY.md` before deploying —
you are exposing a remote-control surface to the public internet.
