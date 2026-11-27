// Télécharge (ou met à jour) les bases de natives dans data/.
// Lancé par `npm install` ou `npm run update-natives`. Sans cela, le serveur les
// télécharge lui-même à la première recherche de native.
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { SOURCES, downloadNatives } from "./natives-source.mjs";

const DATA = process.env.CFX_DATA_DIR || join(dirname(fileURLToPath(import.meta.url)), "..", "data");

for (const name of Object.keys(SOURCES)) {
  try {
    const count = await downloadNatives(name, DATA);
    console.log(`[natives] ${name} : ${count} natives -> ${join(DATA, name + ".json")}`);
  } catch (e) {
    console.error(`[natives] ${name} : échec (${e.message}). Réessayer : npm run update-natives`);
  }
}
