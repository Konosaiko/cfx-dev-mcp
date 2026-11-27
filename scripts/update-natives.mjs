// Télécharge les bases de natives :
//   data/rdr3.json : natives RDR3 (RedM)   - github.com/alloc8or/rdr3-nativedb-data
//   data/gta5.json : natives GTA V (FiveM) - github.com/alloc8or/gta5-nativedb-data
//   data/cfx.json  : natives de la plateforme Cfx, communes à FiveM et RedM - runtime.fivem.net
// Lancé automatiquement par `npm install`, ou à la main : `npm run update-natives`.
import { mkdirSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const DATA = join(dirname(fileURLToPath(import.meta.url)), "..", "data");
const SOURCES = {
  rdr3: "https://raw.githubusercontent.com/alloc8or/rdr3-nativedb-data/master/natives.json",
  gta5: "https://raw.githubusercontent.com/alloc8or/gta5-nativedb-data/master/natives.json",
  cfx: "https://runtime.fivem.net/doc/natives_cfx.json",
};

mkdirSync(DATA, { recursive: true });
for (const [name, url] of Object.entries(SOURCES)) {
  try {
    const res = await fetch(url, { signal: AbortSignal.timeout(60000) });
    if (!res.ok) throw new Error(`HTTP ${res.status}`);
    const text = await res.text();
    if (text.length > 50 * 1024 * 1024) throw new Error("fichier anormalement gros");
    const data = JSON.parse(text);
    const count = Object.values(data).reduce((n, ns) => n + Object.keys(ns || {}).length, 0);
    if (!count) throw new Error("aucune native dans le fichier");
    writeFileSync(join(DATA, `${name}.json`), text);
    console.log(`[natives] ${name} : ${count} natives -> data/${name}.json`);
  } catch (e) {
    console.error(`[natives] ${name} : échec (${e.message}). Réessayer : npm run update-natives`);
  }
}
