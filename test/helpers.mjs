// Test helpers: start server.mjs as a real MCP server (stdio) with a clean environment.
import { spawn } from "node:child_process";
import { createServer } from "node:http";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

export const ROOT = join(dirname(fileURLToPath(import.meta.url)), "..");
export const FIXTURES = join(ROOT, "test", "fixtures");

// Environment without the user's own settings (CFX_*, REDM_*, CLAUDE_*), natives from the fixtures.
export function cleanEnv(extra = {}) {
  const env = {};
  for (const [k, v] of Object.entries(process.env)) {
    if (!/^(CFX_|REDM_|CLAUDE_)/.test(k)) env[k] = v;
  }
  env.CFX_DATA_DIR = join(FIXTURES, "natives");
  env.CFX_CONFIG = join(FIXTURES, "no-such-projects.json");
  return { ...env, ...extra };
}

export function startServer(extraEnv = {}) {
  const child = spawn(process.execPath, [join(ROOT, "server.mjs")], {
    env: cleanEnv(extraEnv),
    stdio: ["pipe", "pipe", "pipe"],
  });
  const waiting = new Map(); // id -> resolve
  const unmatched = []; // messages without a waiting id (errors with id null, ...)
  let buffer = "";
  let stderr = "";
  child.stderr.on("data", (d) => { stderr += d; });
  child.stdout.on("data", (d) => {
    buffer += d;
    let nl;
    while ((nl = buffer.indexOf("\n")) >= 0) {
      const line = buffer.slice(0, nl);
      buffer = buffer.slice(nl + 1);
      if (!line.trim()) continue;
      const msg = JSON.parse(line);
      const resolve = waiting.get(msg.id);
      if (resolve) { waiting.delete(msg.id); resolve(msg); } else unmatched.push(msg);
    }
  });
  let nextId = 1;
  return {
    child,
    unmatched,
    get stderr() { return stderr; },
    writeRaw(line) { child.stdin.write(line + "\n"); },
    request(method, params, id = nextId++) {
      return new Promise((resolve, reject) => {
        const timer = setTimeout(() => reject(new Error(`no answer to ${method} (stderr: ${stderr})`)), 15000);
        waiting.set(id, (m) => { clearTimeout(timer); resolve(m); });
        child.stdin.write(JSON.stringify({ jsonrpc: "2.0", id, method, params }) + "\n");
      });
    },
    notify(method, params) {
      child.stdin.write(JSON.stringify({ jsonrpc: "2.0", method, params }) + "\n");
    },
    async call(name, args = {}) {
      const m = await this.request("tools/call", { name, arguments: args });
      if (m.error) throw new Error(`protocol error ${m.error.code}: ${m.error.message}`);
      return { text: m.result.content[0].text, isError: !!m.result.isError };
    },
    close() {
      child.stdin.end();
      child.kill();
    },
  };
}

// Fake claude_bridge: `routes` maps "GET /status" to (req, body, url) => [status, payload].
export async function startMockBridge(routes) {
  const requests = [];
  const server = createServer((req, res) => {
    let body = "";
    req.on("data", (d) => { body += d; });
    req.on("end", () => {
      const url = new URL(req.url, "http://x");
      const route = url.pathname.replace(/^\/claude_bridge/, "");
      requests.push({ method: req.method, route, query: Object.fromEntries(url.searchParams), headers: req.headers, body });
      const handler = routes[`${req.method} ${route}`];
      const [status, payload] = handler ? handler(req, body, url) : [404, { error: "Unknown route" }];
      res.writeHead(status, { "Content-Type": "application/json" });
      res.end(typeof payload === "string" ? payload : JSON.stringify(payload));
    });
  });
  await new Promise((r) => server.listen(0, "127.0.0.1", r));
  const { port } = server.address();
  return {
    url: `http://127.0.0.1:${port}/claude_bridge`,
    requests,
    close: () => new Promise((r) => server.close(r)),
  };
}
