// Télécharge la base des natives RDR3 (projet communautaire alloc8or/rdr3-nativedb-data).
// Lancé automatiquement par `npm install`, ou à la main : `npm run update-natives`.
import { mkdirSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const URL = "https://raw.githubusercontent.com/alloc8or/rdr3-nativedb-data/master/natives.json";
const out = join(dirname(fileURLToPath(import.meta.url)), "..", "data", "natives.json");

try {
  const res = await fetch(URL, { signal: AbortSignal.timeout(60000) });
  if (!res.ok) throw new Error(`HTTP ${res.status}`);
  const text = await res.text();
  const data = JSON.parse(text);
  const count = Object.values(data).reduce((n, ns) => n + Object.keys(ns).length, 0);
  mkdirSync(dirname(out), { recursive: true });
  writeFileSync(out, text);
  console.log(`[redm-mcp] ${count} natives RDR3 enregistrées dans data/natives.json`);
} catch (e) {
  console.error(`[redm-mcp] Échec du téléchargement des natives (${e.message}). Réessayer : npm run update-natives`);
  process.exitCode = 0; // ne pas faire échouer npm install
}
