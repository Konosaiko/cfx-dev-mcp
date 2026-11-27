// Sources des bases de natives, partagées par le serveur (téléchargement à la demande)
// et par `npm run update-natives`.
//   rdr3 : natives RDR3 (RedM)   - github.com/alloc8or/rdr3-nativedb-data
//   gta5 : natives GTA V (FiveM) - github.com/alloc8or/gta5-nativedb-data
//   cfx  : natives de la plateforme Cfx, communes à FiveM et RedM - runtime.fivem.net
import { mkdirSync, writeFileSync, renameSync } from "node:fs";
import { join } from "node:path";

export const SOURCES = {
  rdr3: "https://raw.githubusercontent.com/alloc8or/rdr3-nativedb-data/master/natives.json",
  gta5: "https://raw.githubusercontent.com/alloc8or/gta5-nativedb-data/master/natives.json",
  cfx: "https://runtime.fivem.net/doc/natives_cfx.json",
};

// Télécharge une base dans dir/<name>.json (écriture atomique). Renvoie le nombre de natives.
export async function downloadNatives(name, dir) {
  const url = SOURCES[name];
  if (!url) throw new Error(`source inconnue : ${name}`);
  const res = await fetch(url, { signal: AbortSignal.timeout(60000) });
  if (!res.ok) throw new Error(`HTTP ${res.status} sur ${url}`);
  const text = await res.text();
  if (text.length > 50 * 1024 * 1024) throw new Error("fichier anormalement gros");
  const data = JSON.parse(text);
  const count = Object.values(data).reduce((n, ns) => n + Object.keys(ns || {}).length, 0);
  if (!count) throw new Error("aucune native dans le fichier");
  mkdirSync(dir, { recursive: true });
  const tmp = join(dir, `${name}.json.tmp`);
  writeFileSync(tmp, text);
  renameSync(tmp, join(dir, `${name}.json`));
  return count;
}
