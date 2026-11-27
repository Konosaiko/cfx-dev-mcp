// Optional tests against a real dev server. Skipped unless these variables are set:
//   CFX_TEST_BRIDGE_URL   e.g. http://127.0.0.1:30120/claude_bridge
//   CFX_TEST_BRIDGE_TOKEN the claude_bridge_token of that server
//   CFX_TEST_DB_URL       a read-only database user, e.g. mysql://mcp_ro:pw@127.0.0.1:3306/my_db
// They only read, or send commands the bridge must refuse: nothing is restarted.
import { test, after } from "node:test";
import assert from "node:assert/strict";
import { startServer } from "./helpers.mjs";

const URL_ = process.env.CFX_TEST_BRIDGE_URL;
const TOKEN = process.env.CFX_TEST_BRIDGE_TOKEN;
const DB = process.env.CFX_TEST_DB_URL;
const noBridge = !(URL_ && TOKEN) && "set CFX_TEST_BRIDGE_URL and CFX_TEST_BRIDGE_TOKEN";
const noDb = !DB && "set CFX_TEST_DB_URL";

async function raw(method, route, { token = TOKEN, body } = {}) {
  const headers = { "Content-Type": "application/json" };
  if (token) headers.Authorization = `Bearer ${token}`;
  const res = await fetch(URL_.replace(/\/$/, "") + route, { method, headers, body: body && JSON.stringify(body) });
  return { status: res.status, data: await res.json() };
}

test("claude_bridge (Lua): token required", { skip: noBridge }, async () => {
  assert.equal((await raw("GET", "/status", { token: null })).status, 401);
  assert.equal((await raw("GET", "/status", { token: TOKEN + "x" })).status, 401);
  assert.equal((await raw("GET", "/status", { token: TOKEN.slice(0, -1) })).status, 401);
});

test("claude_bridge (Lua): status and logs", { skip: noBridge }, async () => {
  const s = await raw("GET", "/status");
  assert.equal(s.status, 200);
  assert.ok(s.data.bootId);
  assert.ok(s.data.resources.some((r) => r.name === "claude_bridge" && r.state === "started"));
  const l = await raw("GET", "/logs?max=5");
  assert.equal(l.status, 200);
  assert.ok(l.data.lines.length <= 5);
  const after = await raw("GET", `/logs?since=${l.data.logSeq + 1000}&max=5`);
  assert.equal(after.data.lines.length, 0);
  assert.equal(after.data.more, false);
});

test("claude_bridge (Lua): refuses what it must refuse", { skip: noBridge }, async () => {
  const post = (body) => raw("POST", "/command", { body });
  assert.equal((await post({ action: "exec", resource: "x" })).status, 400);
  assert.equal((await post({ action: "quit" })).status, 400);
  assert.equal((await post({ action: "restart", resource: "claude_bridge" })).status, 400);
  assert.equal((await post({ action: "ensure", resource: "x; quit" })).status, 400);
  assert.equal((await post({ action: "ensure", resource: "no_such_resource_cfx_dev_mcp" })).status, 404);
  assert.equal((await raw("GET", "/nope")).status, 404);
  assert.equal((await raw("POST", "/status")).status, 404);
});

test("MCP server against the real bridge", { skip: noBridge }, async () => {
  const srv = startServer({ CFX_BRIDGE_URL: URL_, CFX_BRIDGE_TOKEN: TOKEN });
  try {
    const s = await srv.call("server_status", {});
    assert.equal(s.isError, false, s.text);
    assert.match(s.text, /^Players: \d+\/\d+/);
    const l = await srv.call("server_logs", { lines: 3 });
    assert.equal(l.isError, false, l.text);
  } finally { srv.close(); }
});

let dbSrv;
after(() => dbSrv?.close());

test("database: the configured user is accepted and reads work", { skip: noDb }, async () => {
  dbSrv = startServer({ CFX_DB_URL: DB });
  const t = await dbSrv.call("db_tables", {});
  assert.equal(t.isError, false, t.text);
  const q = await dbSrv.call("db_query", { sql: "SELECT 1 AS one" });
  assert.match(q.text, /1 row\(s\)\none\n1/);
});

test("database: limit stops the transfer", { skip: noDb }, async () => {
  const q = await dbSrv.call("db_query", { sql: "SELECT * FROM information_schema.COLUMNS", limit: 3 });
  assert.equal(q.isError, false, q.text);
  assert.match(q.text, /First 3 rows/);
});

test("database: a write that passes the SQL check still fails", { skip: noDb }, async () => {
  // INTO OUTFILE starts with SELECT, so the SQL check lets it through: the database must refuse it.
  const w = await dbSrv.call("db_query", { sql: "SELECT 1 INTO OUTFILE '/tmp/cfx_dev_mcp_test.txt'" });
  assert.equal(w.isError, true, "INTO OUTFILE must fail: the user has no FILE right");
});
