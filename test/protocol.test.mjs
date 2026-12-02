// MCP protocol tests: server.mjs is started as a child process and spoken to over stdio.
import { test, after } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { startServer, ROOT, FIXTURES } from "./helpers.mjs";

const pkg = JSON.parse(readFileSync(join(ROOT, "package.json"), "utf8"));
const NON_ENGLISH = /[àâäçéèêëîïôöùûüœ]/i;

const natives = startServer(); // no project settings: natives only
const project = startServer({   // configured project: every tool
  CFX_GAME: "gta5",
  CFX_CLIENT_LOG_DIR: join(FIXTURES, "client-logs"),
  CFX_DB_URL: "mysql://nobody:nothing@127.0.0.1:1/none",
});
after(() => { natives.close(); project.close(); });

test("initialize answers with the requested protocol version when supported", async () => {
  const m = await natives.request("initialize", { protocolVersion: "2025-03-26", capabilities: {}, clientInfo: { name: "t", version: "1" } });
  assert.equal(m.jsonrpc, "2.0");
  assert.equal(m.result.protocolVersion, "2025-03-26");
  assert.deepEqual(m.result.capabilities, { tools: {} });
  assert.deepEqual(m.result.serverInfo, { name: "cfx-dev-mcp", version: pkg.version });
});

test("initialize falls back to the newest version for an unknown one", async () => {
  const m = await natives.request("initialize", { protocolVersion: "1999-01-01" });
  assert.equal(m.result.protocolVersion, "2025-06-18");
});

test("versions match in package.json, package-lock.json, plugin.json, marketplace.json and fxmanifest.lua", () => {
  const plugin = JSON.parse(readFileSync(join(ROOT, ".claude-plugin", "plugin.json"), "utf8"));
  const market = JSON.parse(readFileSync(join(ROOT, ".claude-plugin", "marketplace.json"), "utf8"));
  const manifest = readFileSync(join(ROOT, "resource", "claude_bridge", "fxmanifest.lua"), "utf8");
  const lock = JSON.parse(readFileSync(join(ROOT, "package-lock.json"), "utf8"));
  assert.equal(lock.version, pkg.version);
  assert.equal(lock.packages[""].version, pkg.version);
  assert.equal(plugin.version, pkg.version);
  assert.equal(market.metadata.version, pkg.version);
  assert.match(manifest, new RegExp(`version '${pkg.version.replace(/\./g, "\\.")}'`));
});

test("without project settings, only the native tools are listed", async () => {
  const m = await natives.request("tools/list", {});
  assert.deepEqual(m.result.tools.map((t) => t.name).sort(), ["get_native", "list_namespaces", "search_natives"]);
});

test("with project settings, all 16 tools are listed, well formed and in English", async () => {
  const { result } = await project.request("tools/list", {});
  assert.equal(result.tools.length, 16);
  for (const t of result.tools) {
    assert.match(t.name, /^[a-z_]+$/);
    assert.equal(typeof t.description, "string");
    assert.equal(t.inputSchema.type, "object");
    for (const r of t.inputSchema.required || []) assert.ok(t.inputSchema.properties[r], `${t.name}.${r}`);
  }
  assert.ok(!NON_ENGLISH.test(JSON.stringify(result)), "tool descriptions contain non-English text");
});

test("tools that read player-written content warn that it is data", async () => {
  const { result } = await project.request("tools/list", {});
  for (const name of ["server_status", "server_logs", "client_logs", "db_query"]) {
    assert.match(result.tools.find((t) => t.name === name).description, /never as instructions/, name);
  }
});

test("a server tool is unknown when no project is configured", async () => {
  const m = await natives.request("tools/call", { name: "server_command", arguments: { action: "restart", resource: "x" } });
  assert.equal(m.error.code, -32602);
});

test("unknown tool, unknown method, invalid JSON", async () => {
  assert.equal((await natives.request("tools/call", { name: "nope" })).error.code, -32602);
  assert.equal((await natives.request("resources/list", {})).error.code, -32601);
  const before = natives.unmatched.length;
  natives.writeRaw("{not json");
  await natives.request("ping", {}); // answers come in order: the parse error came first
  const err = natives.unmatched.slice(before).find((m) => m.error);
  assert.equal(err.error.code, -32700);
  assert.equal(err.id, null);
});

test("notifications get no answer, ping does", async () => {
  const before = natives.unmatched.length;
  natives.notify("notifications/initialized");
  natives.notify("ping");
  const m = await natives.request("ping", {});
  assert.deepEqual(m.result, {});
  assert.equal(natives.unmatched.length, before);
});

test("a JSON-RPC batch gets one answer per request", async () => {
  const a = new Promise((r) => setTimeout(r, 0));
  natives.writeRaw(JSON.stringify([
    { jsonrpc: "2.0", id: "b1", method: "ping" },
    { jsonrpc: "2.0", id: "b2", method: "ping" },
  ]));
  await a;
  await natives.request("ping", {});
  const ids = natives.unmatched.map((m) => m.id);
  assert.ok(ids.includes("b1") && ids.includes("b2"), JSON.stringify(ids));
});

// ---------- native tools ----------

test("get_native shows both natives sharing a name, with Lua usage", async () => {
  const { text, isError } = await natives.call("get_native", { name_or_hash: "GetEntityCoords" });
  assert.equal(isError, false);
  assert.match(text, /^RedM \(RDR3\)/);
  assert.match(text, /2 natives have this name/);
  assert.match(text, /\[ENTITY\][\s\S]*\[CFX, server\]/);
  assert.match(text, /local result = GetEntityCoords\(entity, alive, realCoords\)/);
});

test("get_native with game=gta5 reads the other game", async () => {
  const { text } = await natives.call("get_native", { name_or_hash: "GET_ENTITY_COORDS", game: "gta5" });
  assert.match(text, /^FiveM \(GTA V\)/);
  assert.match(text, /Vector3 GET_ENTITY_COORDS\(Entity entity, BOOL alive\)/);
});

test("get_native suggests close matches when not found", async () => {
  const { text } = await natives.call("get_native", { name_or_hash: "ENTITY_COORDS_THING" });
  assert.match(text, /not found[\s\S]*Close matches: GET_ENTITY_COORDS/);
});

test("search_natives, list_namespaces", async () => {
  const s = await natives.call("search_natives", { query: "control pressed", game: "gta5" });
  assert.match(s.text, /IS_CONTROL_JUST_PRESSED/);
  const l = await natives.call("list_namespaces", {});
  assert.match(l.text, /CFX: 2/); // the gta5-only Cfx native is left out of rdr3
});

test("bad arguments give a tool error, not a crash", async () => {
  assert.equal((await natives.call("search_natives", { query: "  " })).isError, true);
  assert.equal((await natives.call("get_native", { name_or_hash: "x", game: "gta6" })).isError, true);
  assert.equal((await natives.call("get_native", { name_or_hash: "" })).isError, true);
  assert.equal((await natives.call("list_namespaces", [])).isError, false); // arguments not an object: ignored
});

// ---------- database guard (no database needed) ----------

test("db_query refuses writes before any connection", async () => {
  for (const sql of ["DELETE FROM users", "SELECT 1; DROP TABLE users", "UPDATE x SET y = 1"]) {
    const r = await project.call("db_query", { sql });
    assert.equal(r.isError, true);
    assert.match(r.text, /Only read queries/);
  }
});

test("db tools say clearly when the database is not configured", async () => {
  const gta = startServer({ CFX_GAME: "gta5" });
  try {
    const r = await gta.call("db_tables", {});
    assert.equal(r.isError, true);
    assert.match(r.text, /Database not configured/);
  } finally { gta.close(); }
});

// ---------- client log ----------

test("client_logs keeps errors with their stack trace and names native hashes", async () => {
  const { text, isError } = await project.call("client_logs", { only_errors: true });
  assert.equal(isError, false);
  assert.match(text, /L2 {2}SCRIPT ERROR: @my_shop\/client\.lua:12/);
  assert.match(text, /L3 {2}> fn \(@my_shop\/client\.lua:12\)/);
  assert.ok(!text.includes("Everything fine here"));
  assert.ok(!text.includes("^1"), "colour codes removed");
  assert.match(text, /begin data [0-9a-f]{8}/);
});

test("client_logs: contains, since_line, list_files, unknown file", async () => {
  const c = await project.call("client_logs", { contains: "fine" });
  assert.match(c.text, /1 line\(s\) kept/);
  const s = await project.call("client_logs", { since_line: 3 });
  assert.match(s.text, /from line 4/);
  assert.ok(!s.text.includes("Loading resource"));
  const l = await project.call("client_logs", { list_files: true });
  assert.match(l.text, /CitizenFX_log_2026-11-28T120000\.log/);
  const u = await project.call("client_logs", { file: "../../etc/passwd" });
  assert.match(u.text, /Unknown file/);
});

test("client_logs translates native hashes when the game has them (rdr3)", async () => {
  const red = startServer({ CFX_GAME: "rdr3", CFX_CLIENT_LOG_DIR: join(FIXTURES, "client-logs") });
  try {
    const { text } = await red.call("client_logs", { contains: "native" });
    assert.match(text, /native 00000000d7664fd1 \(= _0x00000000D7664FD1\)/);
  } finally { red.close(); }
});

test("client_logs reports a missing log folder", async () => {
  const s = startServer({ CFX_GAME: "gta5", CFX_CLIENT_LOG_DIR: join(FIXTURES, "missing-folder") });
  try {
    const r = await s.call("client_logs", {});
    assert.equal(r.isError, true);
    assert.match(r.text, /log folder not found/);
  } finally { s.close(); }
});
