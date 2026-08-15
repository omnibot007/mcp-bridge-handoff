"use strict";
/**
 * mcp-bridge v1 - zero-dependency MCP bridge.
 *
 * Exposes a stdio MCP server over authenticated HTTP so a remote client
 * (e.g. Notion's custom MCP connector) can reach it through a Cloudflare Tunnel.
 *
 * Requires only Node builtins. No MCP SDK, no express, no dependencies at all.
 *
 * DESIGN RULES ENCODED HERE - do not "simplify" these away. Each one exists
 * because its absence produced a real, hard-to-diagnose outage:
 *
 *  1. Exactly ONE socket write per response (Buffer + Content-Length +
 *     writeHead + end). Multi-write responses can stall forever on the second
 *     write, giving "200 with 0 bytes delivered".
 *  2. The upstream MCP server is spoken to over STDIO PIPES, never TCP.
 *     Pipes are immune to the stall in rule 1.
 *  3. Connection: close on every response.
 *  4. An origin guard timer guarantees every request gets exactly one
 *     response before Cloudflare's ~100s origin limit.
 *  5. /healthz carries a hardcoded BUILD marker - proof of WHICH code is
 *     live. A bare 200 only proves something is listening.
 *  6. Local fallback tools survive upstream death. Losing the tunnel is
 *     survivable; losing the ability to fix the machine is not.
 *  7. Bearer token from disk. /mcp is never served unauthenticated.
 *  8. Optional trust-on-first-use (TOFU) pinning, off by default.
 *  9. JSONL access log, start + finish, and NEVER logs the token itself.
 * 10. Upstream child auto-restarts; its state is reported in /healthz.
 */

const http = require("node:http");
const fs = require("node:fs");
const os = require("node:os");
const pathMod = require("node:path");
const crypto = require("node:crypto");
const { spawn, execFile } = require("node:child_process");

// ---------------------------------------------------------------- build id
// Bump this string whenever you change this file. Health checks assert on it.
const BUILD = "mcp-bridge-v1";

// ---------------------------------------------------------------- config
const PORT = Number(process.env.BRIDGE_PORT || 8766);
const HOST = process.env.BRIDGE_HOST || "127.0.0.1"; // loopback only; the tunnel reaches us
const TOKEN_FILE = process.env.BRIDGE_TOKEN_FILE || "";
const PIN_FILE = process.env.BRIDGE_PIN_FILE || "";
const LOG_FILE = process.env.BRIDGE_LOG_FILE || "";
const TOFU = process.env.BRIDGE_TOFU === "1";
const TOFU_UA = process.env.BRIDGE_TOFU_UA || "notion";
const GUARD_MS = Number(process.env.BRIDGE_GUARD_MS || 90000);
const TOOL_MS = Number(process.env.BRIDGE_TOOL_MS || 75000);
const CONN_CLOSE = process.env.BRIDGE_CONN_CLOSE !== "0";
const DEFAULT_CWD = process.env.BRIDGE_CWD || os.homedir();
const PROTOCOL_FALLBACK = process.env.BRIDGE_PROTOCOL || "2025-06-18";
const LOCAL_TOOLS_ON = process.env.BRIDGE_LOCAL_TOOLS !== "0";
const MAX_BODY = Number(process.env.BRIDGE_MAX_BODY || 8 * 1024 * 1024);

const CHILD_CMD = process.env.BRIDGE_CHILD_CMD || "";
let CHILD_ARGS = [];
try {
	const parsed = JSON.parse(process.env.BRIDGE_CHILD_ARGS || "[]");
	if (Array.isArray(parsed)) CHILD_ARGS = parsed.map(String);
} catch (err) {
	console.error("BRIDGE_CHILD_ARGS is not valid JSON - ignoring: " + err.message);
}
const CHILD_CWD = process.env.BRIDGE_CHILD_CWD || DEFAULT_CWD;
const CHILD_INIT_MS = Number(process.env.BRIDGE_CHILD_INIT_MS || 60000);
const CHILD_MAX_RESTARTS = Number(process.env.BRIDGE_CHILD_MAX_RESTARTS || 20);

// ---------------------------------------------------------------- logging
function logLine(obj) {
	if (!LOG_FILE) return;
	try {
		fs.mkdirSync(pathMod.dirname(LOG_FILE), { recursive: true });
		fs.appendFileSync(LOG_FILE, JSON.stringify(obj) + "\n", "utf8");
	} catch (err) {
		/* logging must never break a request */
	}
}

function note(msg) {
	console.log(new Date().toISOString() + "  " + msg);
}

// ---------------------------------------------------------------- tokens
// Tokens may come from a file (preferred) or env. Never hardcoded, never logged.
const accepted = new Set();
let pinned = "";

function addToken(value) {
	const t = String(value || "").trim();
	if (t.length >= 16) {
		accepted.add(t);
		return true;
	}
	return false;
}

function loadTokens() {
	if (process.env.BRIDGE_TOKEN) addToken(process.env.BRIDGE_TOKEN);
	if (TOKEN_FILE) {
		try {
			if (fs.existsSync(TOKEN_FILE)) addToken(fs.readFileSync(TOKEN_FILE, "utf8"));
		} catch (err) {
			note("auth: could not read token file: " + err.message);
		}
	}
	if (PIN_FILE) {
		try {
			if (fs.existsSync(PIN_FILE)) {
				const v = fs.readFileSync(PIN_FILE, "utf8").trim();
				if (v.length >= 16) {
					pinned = v;
					accepted.add(v);
				}
			}
		} catch (err) {
			note("auth: could not read pin file: " + err.message);
		}
	}
}

loadTokens();

// Refuse to run as an open relay. Either a token exists, or TOFU is armed to
// capture one. Never serve /mcp with no credential model at all.
if (accepted.size === 0 && !TOFU) {
	console.error(
		"FATAL: no token configured and TOFU disabled. " +
			"Set BRIDGE_TOKEN_FILE (or BRIDGE_TOKEN), or set BRIDGE_TOFU=1. Refusing to start.",
	);
	process.exit(1);
}

// Re-read the pin file on an auth miss so an out-of-band token rotation is
// picked up without a restart.
function refreshPin() {
	if (!PIN_FILE) return;
	try {
		if (!fs.existsSync(PIN_FILE)) return;
		const v = fs.readFileSync(PIN_FILE, "utf8").trim();
		if (v.length >= 16 && !accepted.has(v)) {
			pinned = v;
			accepted.add(v);
		}
	} catch (err) {
		/* ignore */
	}
}

function tryPin(token, userAgent) {
	if (!TOFU) return false;
	if (pinned) return false; // only ever pin once
	if (!token || token.length < 16) return false;
	if (TOFU_UA && !new RegExp(TOFU_UA, "i").test(userAgent || "")) return false;
	pinned = token;
	accepted.add(token);
	if (PIN_FILE) {
		try {
			fs.mkdirSync(pathMod.dirname(PIN_FILE), { recursive: true });
			fs.writeFileSync(PIN_FILE, token, "utf8");
		} catch (err) {
			note("auth: pin write failed (continuing anyway): " + err.message);
		}
	}
	note("auth: pinned first client token (length " + token.length + ")");
	return true;
}

// Constant-time compare against every accepted token.
function isAuthorized(presented) {
	if (!presented) return false;
	const pBuf = Buffer.from(presented, "utf8");
	let ok = false;
	for (const known of accepted) {
		const kBuf = Buffer.from(known, "utf8");
		if (kBuf.length !== pBuf.length) continue;
		try {
			if (crypto.timingSafeEqual(pBuf, kBuf)) ok = true;
		} catch (err) {
			/* length mismatch race - ignore */
		}
	}
	return ok;
}

// ---------------------------------------------------------------- upstream
// Newline-delimited JSON-RPC over the child's stdin/stdout. This is the MCP
// stdio transport framing.
const upstream = {
	proc: null,
	ready: false,
	starting: false,
	spawns: 0,
	restarts: 0,
	lastError: null,
	toolNames: [],
	serverInfo: null,
	protocolVersion: null,
};

let nextId = 1;
const pendingById = new Map(); // internal id -> { resolve, timer }
let stdoutBuf = "";

function childSend(msg) {
	if (!upstream.proc || upstream.proc.killed) return false;
	try {
		upstream.proc.stdin.write(JSON.stringify(msg) + "\n");
		return true;
	} catch (err) {
		upstream.lastError = "stdin write failed: " + err.message;
		return false;
	}
}

// Send a request and await its matching response. Ids are remapped so two
// clients can never collide on the same JSON-RPC id.
function childRequest(method, params, timeoutMs) {
	return new Promise((resolve) => {
		if (!upstream.proc || !upstream.ready) {
			if (!(method === "initialize" && upstream.starting)) {
				resolve({ error: { code: -32000, message: "upstream not ready" } });
				return;
			}
		}
		const id = nextId++;
		const timer = setTimeout(() => {
			pendingById.delete(id);
			resolve({ error: { code: -32001, message: "upstream timeout after " + timeoutMs + "ms" } });
		}, timeoutMs);
		pendingById.set(id, { resolve, timer });
		const okWrite = childSend({ jsonrpc: "2.0", id, method, params: params || {} });
		if (!okWrite) {
			clearTimeout(timer);
			pendingById.delete(id);
			resolve({ error: { code: -32000, message: "could not write to upstream" } });
		}
	});
}

function handleChildMessage(msg) {
	if (msg && Object.prototype.hasOwnProperty.call(msg, "id") && msg.id !== null) {
		const entry = pendingById.get(msg.id);
		if (entry) {
			clearTimeout(entry.timer);
			pendingById.delete(msg.id);
			entry.resolve(msg);
			return;
		}
	}
	// Notifications from the server (log messages, list-changed, etc.) are
	// dropped: this bridge answers one HTTP response per request and has no
	// channel to push them on.
}

function onChildStdout(chunk) {
	stdoutBuf += chunk;
	let idx;
	while ((idx = stdoutBuf.indexOf("\n")) >= 0) {
		const line = stdoutBuf.slice(0, idx).trim();
		stdoutBuf = stdoutBuf.slice(idx + 1);
		if (!line) continue;
		let msg;
		try {
			msg = JSON.parse(line);
		} catch (err) {
			continue; // non-JSON noise on stdout
		}
		handleChildMessage(msg);
	}
	if (stdoutBuf.length > MAX_BODY) stdoutBuf = ""; // never grow unbounded
}

async function startChild() {
	if (!CHILD_CMD) return;
	if (upstream.starting) return;
	upstream.starting = true;
	upstream.ready = false;
	stdoutBuf = "";

	try {
		upstream.proc = spawn(CHILD_CMD, CHILD_ARGS, {
			cwd: CHILD_CWD,
			stdio: ["pipe", "pipe", "pipe"],
			env: Object.assign({}, process.env, { BRIDGE_PARENT_PID: String(process.pid) }),
			windowsHide: true,
		});
	} catch (err) {
		upstream.lastError = "spawn failed: " + err.message;
		upstream.starting = false;
		note("upstream spawn failed: " + err.message);
		return;
	}

	upstream.spawns += 1;
	note("upstream spawned pid " + upstream.proc.pid);

	upstream.proc.stdout.setEncoding("utf8");
	upstream.proc.stdout.on("data", onChildStdout);
	upstream.proc.stderr.setEncoding("utf8");
	upstream.proc.stderr.on("data", (d) => {
		const s = String(d).trim();
		if (s) upstream.lastError = s.slice(0, 500);
	});
	upstream.proc.on("error", (err) => {
		upstream.lastError = "child error: " + err.message;
	});
	upstream.proc.on("exit", (code, signal) => {
		note("upstream exited code=" + code + " signal=" + signal);
		upstream.ready = false;
		upstream.starting = false;
		upstream.proc = null;
		for (const [id, entry] of pendingById) {
			clearTimeout(entry.timer);
			entry.resolve({ error: { code: -32000, message: "upstream died" } });
			pendingById.delete(id);
		}
		if (upstream.restarts < CHILD_MAX_RESTARTS) {
			upstream.restarts += 1;
			setTimeout(startChild, 1500);
		} else {
			upstream.lastError = "restart limit reached (" + CHILD_MAX_RESTARTS + ")";
		}
	});

	// MCP handshake: initialize -> notifications/initialized -> tools/list
	const initRes = await childRequest(
		"initialize",
		{
			protocolVersion: PROTOCOL_FALLBACK,
			capabilities: {},
			clientInfo: { name: "mcp-bridge", version: "1" },
		},
		CHILD_INIT_MS,
	);
	if (initRes && initRes.result) {
		upstream.serverInfo = initRes.result.serverInfo || null;
		upstream.protocolVersion = initRes.result.protocolVersion || null;
		childSend({ jsonrpc: "2.0", method: "notifications/initialized", params: {} });
		upstream.ready = true;
		upstream.starting = false;
		upstream.lastError = null;
		const listRes = await childRequest("tools/list", {}, 20000);
		if (listRes && listRes.result && Array.isArray(listRes.result.tools)) {
			upstream.toolNames = listRes.result.tools.map((t) => t.name);
		}
		note("upstream ready - " + upstream.toolNames.length + " tools");
	} else {
		upstream.starting = false;
		upstream.lastError =
			"initialize failed: " + JSON.stringify(initRes && initRes.error ? initRes.error : initRes);
		note(upstream.lastError);
	}
}

// ---------------------------------------------------------------- local tools
// The safety net. These work even when the upstream child is dead, so the
// machine is always remotely fixable.
const LOCAL_TOOLS = [
	{
		name: "bridge_run_command",
		description:
			"Run a shell command on the bridge host and return stdout/stderr. Fallback tool served by the bridge itself.",
		inputSchema: {
			type: "object",
			properties: {
				command: { type: "string", description: "Command line to execute" },
				cwd: { type: "string", description: "Working directory (optional)" },
			},
			required: ["command"],
		},
	},
	{
		name: "bridge_read_text",
		description: "Read a UTF-8 text file from the bridge host. Fallback tool served by the bridge itself.",
		inputSchema: {
			type: "object",
			properties: {
				path: { type: "string", description: "Absolute file path" },
				max_bytes: { type: "number", description: "Truncate after this many bytes (default 200000)" },
			},
			required: ["path"],
		},
	},
	{
		name: "bridge_write_file",
		description: "Write a UTF-8 text file on the bridge host. Fallback tool served by the bridge itself.",
		inputSchema: {
			type: "object",
			properties: {
				path: { type: "string", description: "Absolute file path" },
				content: { type: "string", description: "Full file contents" },
			},
			required: ["path", "content"],
		},
	},
];

function textResult(text, isError) {
	return { content: [{ type: "text", text: String(text) }], isError: Boolean(isError) };
}

function runLocalTool(name, args) {
	return new Promise((resolve) => {
		const a = args || {};
		try {
			if (name === "bridge_read_text") {
				const max = Number(a.max_bytes || 200000);
				const data = fs.readFileSync(a.path, "utf8");
				resolve(textResult(data.length > max ? data.slice(0, max) + "\n...[truncated]" : data));
				return;
			}
			if (name === "bridge_write_file") {
				fs.mkdirSync(pathMod.dirname(a.path), { recursive: true });
				fs.writeFileSync(a.path, String(a.content), "utf8");
				resolve(textResult("wrote " + Buffer.byteLength(String(a.content), "utf8") + " bytes to " + a.path));
				return;
			}
			if (name === "bridge_run_command") {
				const isWin = process.platform === "win32";
				const shell = isWin ? process.env.COMSPEC || "cmd.exe" : "/bin/sh";
				const shellArgs = isWin ? ["/d", "/s", "/c", a.command] : ["-c", a.command];
				execFile(
					shell,
					shellArgs,
					{ cwd: a.cwd || DEFAULT_CWD, timeout: TOOL_MS, maxBuffer: 4 * 1024 * 1024, windowsHide: true },
					(err, stdout, stderr) => {
						const out = [stdout, stderr].filter(Boolean).join("\n").trim();
						resolve(textResult(out || (err ? String(err.message) : "(no output)"), Boolean(err)));
					},
				);
				return;
			}
			resolve(textResult("unknown local tool: " + name, true));
		} catch (err) {
			resolve(textResult("local tool failed: " + err.message, true));
		}
	});
}

const localToolNames = new Set(LOCAL_TOOLS.map((t) => t.name));

// ---------------------------------------------------------------- MCP routing
async function handleRpc(msg) {
	const id = msg && Object.prototype.hasOwnProperty.call(msg, "id") ? msg.id : null;
	const method = msg && msg.method;
	const params = (msg && msg.params) || {};
	const ok = (result) => ({ jsonrpc: "2.0", id, result });
	const fail = (code, message) => ({ jsonrpc: "2.0", id, error: { code, message } });

	if (method === "initialize") {
		// Answer from the bridge so the client can connect even when the child
		// is still booting. Advertise the client's protocol when we can.
		const requested = params.protocolVersion || upstream.protocolVersion || PROTOCOL_FALLBACK;
		return ok({
			protocolVersion: requested,
			capabilities: { tools: { listChanged: false } },
			serverInfo: {
				name: (upstream.serverInfo && upstream.serverInfo.name) || "mcp-bridge",
				version: (upstream.serverInfo && upstream.serverInfo.version) || "1",
			},
		});
	}

	if (method === "notifications/initialized" || method === "initialized") return null; // no response to notifications
	if (method === "ping") return ok({});

	if (method === "tools/list") {
		let tools = [];
		if (upstream.ready) {
			const res = await childRequest("tools/list", params, 20000);
			if (res && res.result && Array.isArray(res.result.tools)) {
				tools = res.result.tools;
				upstream.toolNames = tools.map((t) => t.name);
			}
		}
		if (LOCAL_TOOLS_ON) {
			const present = new Set(tools.map((t) => t.name));
			for (const t of LOCAL_TOOLS) if (!present.has(t.name)) tools.push(t);
		}
		return ok({ tools });
	}

	if (method === "tools/call") {
		const name = params.name;
		if (LOCAL_TOOLS_ON && localToolNames.has(name)) return ok(await runLocalTool(name, params.arguments));
		if (!upstream.ready) {
			return ok(
				textResult(
					"Upstream MCP server is not ready" +
						(upstream.lastError ? " (" + upstream.lastError + ")" : "") +
						". Fallback tools available: " +
						LOCAL_TOOLS.map((t) => t.name).join(", "),
					true,
				),
			);
		}
		const res = await childRequest("tools/call", params, TOOL_MS);
		if (res && res.result) return ok(res.result);
		return fail((res && res.error && res.error.code) || -32000, (res && res.error && res.error.message) || "upstream error");
	}

	// Anything else (prompts/list, resources/list, ...) is proxied when possible.
	if (upstream.ready) {
		const res = await childRequest(method, params, TOOL_MS);
		if (res && res.result) return ok(res.result);
		if (res && res.error) return fail(res.error.code || -32601, res.error.message || "upstream error");
	}
	return fail(-32601, "method not found: " + method);
}

// ---------------------------------------------------------------- http server
function selfBase(req) {
	const host = req.headers["x-forwarded-host"] || req.headers.host || HOST + ":" + PORT;
	const proto = req.headers["x-forwarded-proto"] || "https";
	return proto + "://" + host;
}

function readBody(req, limit) {
	return new Promise((resolve, reject) => {
		let size = 0;
		const chunks = [];
		req.on("data", (c) => {
			size += c.length;
			if (size > limit) {
				reject(new Error("body too large"));
				req.destroy();
				return;
			}
			chunks.push(c);
		});
		req.on("end", () => resolve(Buffer.concat(chunks).toString("utf8")));
		req.on("error", reject);
	});
}

const server = http.createServer((req, res) => {
	const started = Date.now();
	const ua = String(req.headers["user-agent"] || "");
	const urlPath = String(req.url || "/").split("?")[0];
	let answered = false;

	try {
		if (req.socket && req.socket.setNoDelay) req.socket.setNoDelay(true);
	} catch (err) {}

	logLine({
		t: new Date().toISOString(),
		phase: "start",
		build: BUILD,
		method: req.method,
		path: urlPath,
		userAgent: ua,
		authorization: req.headers.authorization ? "present" : "absent",
	});

	// RULE 1: one Buffer, one Content-Length, one writeHead, one end. Never
	// stream a response in multiple writes.
	const send = (status, payload, extraHeaders) => {
		if (answered) return;
		answered = true;
		clearTimeout(guard);
		const text = payload === null || payload === undefined ? "" : JSON.stringify(payload);
		const buf = Buffer.from(text, "utf8");
		const headers = Object.assign(
			{ "Cache-Control": "no-store", "Content-Length": String(buf.length) },
			CONN_CLOSE ? { Connection: "close" } : {},
			buf.length ? { "Content-Type": "application/json; charset=utf-8" } : {},
			extraHeaders || {},
		);
		try {
			if (res.socket && res.socket.setNoDelay) res.socket.setNoDelay(true);
			res.writeHead(status, headers);
			res.end(buf);
		} catch (err) {
			try {
				res.destroy();
			} catch (e2) {}
		}
		logLine({
			t: new Date().toISOString(),
			phase: "finish",
			build: BUILD,
			method: req.method,
			path: urlPath,
			status,
			ms: Date.now() - started,
			bytes: buf.length,
			upstream: upstream.ready ? "ready" : "down",
		});
	};

	// RULE 4: absolute guarantee that something is sent before Cloudflare's
	// ~100s origin limit.
	const guard = setTimeout(() => {
		send(504, { error: "origin_guard", detail: "no handler answered in time" });
	}, GUARD_MS);

	(async () => {
		// RULE 5: build marker proves which code is live.
		if (req.method === "GET" && urlPath === "/healthz") {
			send(200, {
				ok: true,
				build: BUILD,
				port: PORT,
				pid: process.pid,
				pinned: Boolean(pinned),
				knownTokens: accepted.size,
				platform: process.platform,
				log: LOG_FILE || null,
				upstream: {
					configured: Boolean(CHILD_CMD),
					ready: upstream.ready,
					pid: upstream.proc ? upstream.proc.pid : null,
					tools: upstream.toolNames.length,
					spawns: upstream.spawns,
					restarts: upstream.restarts,
					lastError: upstream.lastError,
				},
				localTools: LOCAL_TOOLS_ON ? LOCAL_TOOLS.map((t) => t.name) : [],
			});
			return;
		}

		if (
			req.method === "GET" &&
			(urlPath === "/.well-known/oauth-protected-resource" ||
				urlPath === "/.well-known/oauth-protected-resource/mcp")
		) {
			send(200, {
				resource: selfBase(req) + "/mcp",
				authorization_servers: [],
				bearer_methods_supported: ["header"],
				scopes_supported: [],
			});
			return;
		}

		if (urlPath !== "/mcp") {
			send(404, { error: "not_found", path: urlPath });
			return;
		}

		// RULE 7: auth before anything else on /mcp.
		const presented = String(req.headers.authorization || "").replace(/^Bearer\s+/i, "").trim();
		let authorized = isAuthorized(presented);
		if (!authorized && presented) {
			refreshPin();
			authorized = isAuthorized(presented);
		}
		if (!authorized) authorized = tryPin(presented, ua);
		if (!authorized) {
			send(
				401,
				{ error: "unauthorized", error_description: "Bearer token required" },
				{
					"WWW-Authenticate":
						'Bearer realm="mcp-bridge", resource_metadata="' +
						selfBase(req) +
						'/.well-known/oauth-protected-resource"',
				},
			);
			return;
		}

		if (req.method !== "POST") {
			send(405, { jsonrpc: "2.0", id: null, error: { code: -32600, message: "use POST for /mcp" } }, { Allow: "POST" });
			return;
		}

		let raw;
		try {
			raw = await readBody(req, MAX_BODY);
		} catch (err) {
			send(413, { jsonrpc: "2.0", id: null, error: { code: -32600, message: "body too large" } });
			return;
		}

		let msg;
		try {
			msg = JSON.parse(raw);
		} catch (err) {
			send(400, { jsonrpc: "2.0", id: null, error: { code: -32700, message: "Parse error" } });
			return;
		}

		// A batch is a JSON array; a single call is an object.
		if (Array.isArray(msg)) {
			const out = [];
			for (const m of msg) {
				const r = await handleRpc(m);
				if (r) out.push(r);
			}
			send(200, out.length ? out : null);
			return;
		}

		const result = await handleRpc(msg);
		if (result === null) {
			send(202, null); // notification: accepted, no body
			return;
		}
		send(200, result);
	})().catch((err) => {
		send(500, { jsonrpc: "2.0", id: null, error: { code: -32603, message: "internal error: " + err.message } });
	});
});

server.on("error", (err) => {
	console.error("bridge failed to start: " + err.message);
	process.exit(1);
});

server.listen(PORT, HOST, () => {
	note("=== " + BUILD + " listening on http://" + HOST + ":" + PORT + " ===");
	note("  GET  /healthz");
	note("  POST /mcp   (Bearer token required)");
	note("  tokens known: " + accepted.size + (TOFU ? " (TOFU armed)" : ""));
	if (CHILD_CMD) {
		note("  upstream: " + CHILD_CMD + " " + CHILD_ARGS.join(" "));
		startChild();
	} else {
		note("  upstream: none configured - serving local fallback tools only");
	}
});

function shutdown(sig) {
	note("shutting down on " + sig);
	try {
		if (upstream.proc) upstream.proc.kill();
	} catch (err) {}
	try {
		server.close();
	} catch (err) {}
	process.exit(0);
}
process.on("SIGINT", () => shutdown("SIGINT"));
process.on("SIGTERM", () => shutdown("SIGTERM"));
