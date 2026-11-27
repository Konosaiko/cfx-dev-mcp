// Sources of the native databases, shared by the server (on-demand download)
// and by `npm run update-natives`.
//   rdr3: RDR3 natives (RedM)   - github.com/alloc8or/rdr3-nativedb-data
//   gta5: GTA V natives (FiveM) - github.com/alloc8or/gta5-nativedb-data
//   cfx:  Cfx platform natives, shared by FiveM and RedM - runtime.fivem.net
import { mkdirSync, writeFileSync, renameSync } from "node:fs";
import { join } from "node:path";

export const SOURCES = {
  rdr3: "https://raw.githubusercontent.com/alloc8or/rdr3-nativedb-data/master/natives.json",
  gta5: "https://raw.githubusercontent.com/alloc8or/gta5-nativedb-data/master/natives.json",
  cfx: "https://runtime.fivem.net/doc/natives_cfx.json",
};

// Downloads one database to dir/<name>.json (atomic write). Returns the number of natives.
export async function downloadNatives(name, dir) {
  const url = SOURCES[name];
  if (!url) throw new Error(`unknown source: ${name}`);
  const res = await fetch(url, { signal: AbortSignal.timeout(60000) });
  if (!res.ok) throw new Error(`HTTP ${res.status} on ${url}`);
  const text = await res.text();
  if (text.length > 50 * 1024 * 1024) throw new Error("file abnormally large");
  const data = JSON.parse(text);
  const count = Object.values(data).reduce((n, ns) => n + Object.keys(ns || {}).length, 0);
  if (!count) throw new Error("no native in the file");
  mkdirSync(dir, { recursive: true });
  const tmp = join(dir, `${name}.json.tmp`);
  writeFileSync(tmp, text);
  renameSync(tmp, join(dir, `${name}.json`));
  return count;
}
