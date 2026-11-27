// Downloads (or updates) the native databases into data/.
// Run by `npm install` or `npm run update-natives`. Without it, the server
// downloads them itself on the first native lookup.
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { SOURCES, downloadNatives } from "./natives-source.mjs";

const DATA = process.env.CFX_DATA_DIR || join(dirname(fileURLToPath(import.meta.url)), "..", "data");

for (const name of Object.keys(SOURCES)) {
  try {
    const count = await downloadNatives(name, DATA);
    console.log(`[natives] ${name}: ${count} natives -> ${join(DATA, name + ".json")}`);
  } catch (e) {
    console.error(`[natives] ${name}: failed (${e.message}). Try again: npm run update-natives`);
  }
}
