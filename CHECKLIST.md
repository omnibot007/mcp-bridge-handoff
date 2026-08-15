# CHECKLIST — definition of done

Every box needs **pasted evidence**, not an assertion. "It works" is not
evidence. A command exiting 0 is not evidence. The evidence is the output you
read back.

---

## Prerequisites

- [ ] Domain's DNS is managed by Cloudflare — evidence: `nslookup <host>` resolves to a Cloudflare range
- [ ] `cloudflared` installed — evidence: `cloudflared --version` output
- [ ] Node.js installed — evidence: `node --version` output
- [ ] Upstream MCP server identified, or a conscious decision to run local-tools-only
- [ ] `SECURITY.md` read, and a **deliberate decision made** about tool surface

## Tunnel

- [ ] Named tunnel created (not a quick tunnel) — evidence: tunnel list output
- [ ] DNS hostname routed to the tunnel — evidence: route command output
- [ ] `config.yml` written with the catch-all `http_status:404` **last**
- [ ] No ingress rule points at a port with no service on it
- [ ] Credentials JSON and `cert.pem` are gitignored

## Bridge

- [ ] **`selftest.ps1` passes with 0 failures** — paste full output. Do this
      before any Cloudflare work; debugging bridge and tunnel at once wastes hours
- [ ] Bridge installed and binds **loopback only** (`127.0.0.1`)
- [ ] Fresh token generated with `make-token.ps1` — evidence: length reported, value never printed
- [ ] Bridge refuses to start with no token — evidence: paste the refusal message
- [ ] `BUILD` marker in `bridge.js` matches the marker in `keepalive.ps1` and `verify.ps1`
- [ ] `.gitignore` in place from `gitignore.template`

## The five proofs

- [ ] **1.** Loopback `/healthz` returns the **build marker** — paste full JSON
- [ ] **2.** Public `/mcp` unauthenticated → **401** (not 530, not 502) — paste code
- [ ] **3.** Public `/mcp` authenticated `initialize` → **200** with real `result.serverInfo` — paste body
- [ ] **4.** Public `/mcp` `tools/list` → expected tool count — paste names
- [ ] **5.** Kill the bridge, run keepalive, confirm it returns — paste before/after

`verify.ps1` automates 1–5. Paste its **complete raw output**.

## Keepalive and scheduling

- [ ] Keepalive runs clean when everything is already healthy (idempotent) — paste log
- [ ] Keepalive restores the bridge when it is killed — paste log
- [ ] Keepalive enforces exactly one connector
- [ ] Keepalive checks the **public edge**, not just local processes
- [ ] Scheduled task registered — evidence: `Get-ScheduledTaskInfo` output
- [ ] Task **actually executed** — evidence: `LastTaskResult` = 0
- [ ] **Checked back ≥15 min later and `LastRunTime` advanced** — paste both readings

> That last box is the one people skip, and it is the one that caused a 16-hour
> outage in the deployment this kit came from. Registration is not execution,
> and executing once is not executing forever.

## Client

- [ ] Notion custom MCP connector configured with the public `/mcp` URL
- [ ] Bearer token entered with the correct prefix
- [ ] Notion connects successfully
- [ ] A tool call actually round-trips — paste the result

## Resilience

- [ ] Reboot the machine; confirm the bridge comes back **unattended**
- [ ] Sleep/wake the machine; confirm it recovers
- [ ] Kill `cloudflared`; confirm the keepalive restarts it within one interval

## Handover

- [ ] README written: architecture, env vars, endpoint table, error decoder, verification commands
- [ ] Log rotation confirmed working
- [ ] Owner knows the three commands that matter:
  - `curl.exe -s http://127.0.0.1:PORT/healthz` — is my code live?
  - `.\keepalive.ps1` — fix it
  - `.\verify.ps1` — prove it

---

## Do not report success if

- Any check asserted only on HTTP 200 instead of the build marker
- Any "before" value was reported without actually reading it
- The scheduled task was registered but never observed to fire twice
- A token was printed, logged, or pasted anywhere
- An ingress rule points at a port with nothing on it
- `-32700 Parse error` was worked around instead of understood (it is a shell
  quoting bug — write JSON to a file and use `--data-binary @file`)
