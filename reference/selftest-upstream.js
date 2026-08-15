"use strict";
// Minimal fake stdio MCP server. Used by selftest.ps1 to prove the bridge's
// upstream proxy path without needing a real MCP server installed.
//
// Note the framing: newline-delimited JSON-RPC on stdout, and NOTHING else on
// stdout. Any banner or diagnostic text an MCP stdio server prints to stdout
// will corrupt the stream - diagnostics must go to stderr.
let buf = "";
process.stdin.setEncoding("utf8");
process.stdin.on("data", (c) => {
	buf += c;
	let i;
	while ((i = buf.indexOf("\n")) >= 0) {
		const line = buf.slice(0, i).trim();
		buf = buf.slice(i + 1);
		if (!line) continue;
		let m;
		try {
			m = JSON.parse(line);
		} catch (e) {
			continue;
		}
		handle(m);
	}
});

function reply(id, result) {
	process.stdout.write(JSON.stringify({ jsonrpc: "2.0", id, result }) + "\n");
}

function handle(m) {
	if (m.method === "initialize") {
		reply(m.id, {
			protocolVersion: "2025-06-18",
			capabilities: { tools: { listChanged: false } },
			serverInfo: { name: "fake-upstream", version: "9.9.9" },
		});
		return;
	}
	if (m.method === "notifications/initialized") return;
	if (m.method === "tools/list") {
		reply(m.id, {
			tools: [
				{
					name: "echo_upstream",
					description: "Echoes text back from the upstream child.",
					inputSchema: { type: "object", properties: { text: { type: "string" } }, required: ["text"] },
				},
			],
		});
		return;
	}
	if (m.method === "tools/call") {
		const t = (m.params && m.params.arguments && m.params.arguments.text) || "";
		reply(m.id, { content: [{ type: "text", text: "UPSTREAM_SAW:" + t }], isError: false });
		return;
	}
	process.stdout.write(
		JSON.stringify({ jsonrpc: "2.0", id: m.id, error: { code: -32601, message: "no method " + m.method } }) + "\n",
	);
}
