# START HERE

You are building a **self-hosted MCP bridge** that lets Notion's "Custom MCP
server" connector reach an MCP server running on your own machine — no cloud VM,
no port forwarding, no inbound firewall rules.

This kit is derived from a **working production deployment**, not from theory.
Every rule in here exists because its absence caused a real outage.

---

## For the human: what to do

1. Read `SECURITY.md` first and decide **what you are willing to expose**. This
   is the only decision a machine cannot make for you.
2. Make sure you have the four prerequisites (below).
3. Paste the prompt in the next section into Devin.
4. When Devin says it is done, check every box in `CHECKLIST.md` yourself.

### Prerequisites

| Need | Why | Check |
|---|---|---|
| A domain on Cloudflare | The tunnel needs a hostname to route | Domain's nameservers point at Cloudflare |
| `cloudflared` installed | The connector | `cloudflared --version` |
| Node.js installed | Runs the bridge | `node --version` |
| An MCP server to expose | The actual capability | It must speak **stdio** |

No MCP server yet? The bridge ships three built-in fallback tools and runs fine
with no upstream at all. Start there, add an upstream later.

---

## For the human: the prompt to paste into Devin

Everything between the lines below is the prompt. Give Devin this whole
folder too — it references the files by name.

---

> I want you to build and deploy a self-hosted MCP bridge so that Notion's
> custom MCP connector can reach an MCP server on this machine.
>
> I am giving you a handoff kit. **Read these files before writing any code:**
>
> - `BUILD-SPEC.md` — the required contract. Follow it exactly.
> - `ARCHITECTURE.md` — why each decision exists. Do not "improve" past these.
> - `SECURITY.md` — hard constraints. Non-negotiable.
> - `TROUBLESHOOTING.md` — decode any error you hit against this first.
> - `reference/bridge.js` — a complete, working, zero-dependency reference
>   implementation. **Prefer adapting this over writing your own.** It passes a
>   31-check self-test end to end. If you write your own, it must satisfy every
>   rule in `BUILD-SPEC.md`.
> - `reference/selftest.ps1` — run this **first**, before any Cloudflare work.
> - `reference/keepalive.ps1`, `reference/verify.ps1`,
>   `reference/register-task.ps1`, `reference/make-token.ps1`,
>   `reference/config.yml.template`, `reference/gitignore.template` — adapt the
>   CONFIG blocks at the top of each; do not rewrite the logic.
>
> **Your job, in order:**
>
> 1. Confirm all four prerequisites actually exist on this machine. Report what
>    you find. Do not assume any of them.
> 2. Ask me for: the hostname I want to use, and which MCP server (if any) to
>    expose as the upstream. Do not guess these.
> 3. Run `reference/selftest.ps1` and paste the output. This proves the bridge
>    logic works on this machine **before** Cloudflare is involved. Debugging
>    the bridge and the tunnel simultaneously wastes hours — do not skip this.
> 4. Set up the Cloudflare **named** tunnel (not a quick tunnel — the URL must
>    be stable). Verify the current `cloudflared` subcommand syntax against
>    `cloudflared tunnel --help` before running anything; do not rely on
>    remembered syntax.
> 5. Install the bridge, generate a fresh token with `make-token.ps1`, and wire
>    up the config.
> 6. Install the keepalive on a schedule and **prove the scheduled task actually
>    fires** — not merely that it registered.
> 7. Run `verify.ps1` and paste its **complete raw output**.
>
> **Rules for how you work:**
>
> - Never claim something works because a command exited 0. Read the artifact
>   back and quote the line that proves it.
> - A 200 from `/healthz` proves nothing on its own — assert on the build
>   marker string, because a stale process from a previous run also returns 200.
> - Back up any file before you modify it, to a timestamped path, and tell me
>   that path.
> - Never print, log, echo or commit the bearer token, the tunnel credentials
>   JSON, or `cert.pem`. Refer to them by path only.
> - If something fails, decode it against `TROUBLESHOOTING.md` before changing
>   anything. Most failures here are one specific status code with one specific
>   cause.
> - Tell me before you do anything destructive.
>
> **Definition of done:** every box in `CHECKLIST.md` is ticked, with pasted
> evidence for each, and Notion connects successfully.

---

## What is in this kit

```
mcp-bridge-handoff/
├─ START-HERE.md              you are here — orientation + the Devin prompt
├─ BUILD-SPEC.md              the contract: endpoints, rules, deliverables
├─ ARCHITECTURE.md            how it works and why each decision exists
├─ TROUBLESHOOTING.md         error decoder — read this before debugging
├─ SECURITY.md                threat model and hard constraints
├─ CHECKLIST.md               tick-box definition of done
└─ reference/
   ├─ bridge.js               working zero-dependency bridge (31-check tested)
   ├─ selftest.ps1            proves the bridge before Cloudflare is involved
   ├─ selftest-upstream.js    fake stdio MCP server used by the self-test
   ├─ keepalive.ps1           idempotent self-healing supervisor
   ├─ verify.ps1              the five mandatory proofs (needs the tunnel)
   ├─ register-task.ps1       scheduled task + proof it fires
   ├─ make-token.ps1          safe token generation
   ├─ config.yml.template     cloudflared ingress config
   └─ gitignore.template      keeps credentials out of git
```

**Order of operations:** `selftest.ps1` (no tunnel needed) → set up the tunnel →
`verify.ps1` (tests the public edge) → `register-task.ps1` → `CHECKLIST.md`.

## The 60-second version

```
Notion → Cloudflare edge → cloudflared connector → bridge :8766 → stdio MCP child
```

The bridge is one Node file with **zero dependencies**. It terminates bearer
auth, speaks MCP JSON-RPC over HTTP, and forwards to a real MCP server over
stdio pipes. The keepalive script watches all of it and heals it. The whole
system's weakest link is the keepalive's **scheduler** — if that stops firing,
everything eventually dies quietly. Verify it.
