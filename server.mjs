#!/usr/bin/env node
// Serveur MCP local pour RedM : recherche dans la base des natives RDR3.
// Aucune dépendance : le protocole MCP (JSON-RPC sur stdin/stdout) est écrit à la main.
// Rien ne sort de la machine : les données sont lues depuis data/natives.json.

import { readFileSync, readdirSync, statSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { createInterface } from "node:readline";

const HERE = dirname(fileURLToPath(import.meta.url));
const SERVER_INFO = { name: "redm-local", version: "0.1.0" };
const SUPPORTED_PROTOCOLS = ["2025-06-18", "2025-03-26", "2024-11-05"];

// ---------- Chargement des natives ----------

let raw = {};
try {
  raw = JSON.parse(readFileSync(join(HERE, "data", "natives.json"), "utf8"));
} catch {
  process.stderr.write("[redm-local] data/natives.json absent : lancer `npm run update-natives`\n");
}
const natives = [];
for (const [namespace, entries] of Object.entries(raw)) {
  for (const [hash, n] of Object.entries(entries)) {
    natives.push({
      namespace,
      hash: hash.toUpperCase().replace(/^0X/, "0x"),
      name: n.name,
      comment: n.comment || "",
      params: n.params || [],
      returnType: n.return_type || "void",
      build: n.build || "",
      // texte pré-calculé pour la recherche
      _name: n.name.toLowerCase().replace(/_/g, " ").trim(),
      _comment: (n.comment || "").toLowerCase(),
    });
  }
}
const byHash = new Map(natives.map((n) => [n.hash.toLowerCase(), n]));
const byName = new Map(natives.map((n) => [n.name.toLowerCase(), n]));

const isUnnamed = (n) => /^_0x/i.test(n.name);

// GET_ENTITY_COORDS -> GetEntityCoords (convention des noms côté Lua/JS de Cfx)
function pascalName(n) {
  if (isUnnamed(n)) return null;
  return n.name
    .replace(/^_+/, "")
    .toLowerCase()
    .split("_")
    .filter(Boolean)
    .map((w) => w[0].toUpperCase() + w.slice(1))
    .join("");
}

function signature(n) {
  const params = n.params.map((p) => `${p.type || "Any"} ${p.name}`).join(", ");
  return `${n.returnType} ${n.name}(${params})`;
}

function luaUsage(n) {
  const inputs = n.params.filter((p) => !(p.type || "").endsWith("*"));
  const outputs = n.params.filter((p) => (p.type || "").endsWith("*"));
  const args = n.params.map((p) => p.name).join(", ");
  const lines = [];
  const pascal = pascalName(n);
  if (pascal) {
    const rets = [];
    if (n.returnType !== "void") rets.push("result");
    rets.push(...outputs.map((p) => p.name));
    const lhs = rets.length ? `local ${rets.join(", ")} = ` : "";
    lines.push(`${lhs}${pascal}(${inputs.map((p) => p.name).join(", ")})`);
    if (n.name.startsWith("_")) {
      lines.push("-- nom deviné (native au nom non officiel) : si la fonction n'existe pas, utiliser InvokeNative ci-dessous");
    }
    if (outputs.length) {
      lines.push("-- les paramètres pointeurs (*) deviennent des valeurs de retour en Lua");
    }
  }
  const lhs = n.returnType !== "void" ? "local result = " : "";
  lines.push(`${lhs}Citizen.InvokeNative(${n.hash}${args ? ", " + args : ""})`);
  if (outputs.length) {
    lines.push("-- avec InvokeNative, passer les pointeurs via Citizen.PointerValueInt() / PointerValueFloat() / PointerValueVector()");
  }
  return lines.join("\n");
}

function formatNative(n, full) {
  const out = [`## ${n.name}  [${n.namespace}]`, `Hash : ${n.hash}`, `Signature : ${signature(n)}`];
  if (n.comment) {
    const c = full || n.comment.length <= 300 ? n.comment : n.comment.slice(0, 300) + "…";
    out.push(`Description : ${c}`);
  }
  if (full) {
    out.push("Utilisation en Lua :", "```lua", luaUsage(n), "```");
    if (n.build) out.push(`Build du jeu : ${n.build}`);
  }
  return out.join("\n");
}

// ---------- Recherche ----------

function findOne(query) {
  const q = String(query || "").trim();
  if (!q) return null;
  const lower = q.toLowerCase();
  if (byHash.has(lower)) return byHash.get(lower);
  if (/^0x[0-9a-f]+$/i.test(q)) {
    const padded = "0x" + lower.slice(2).padStart(16, "0");
    if (byHash.has(padded)) return byHash.get(padded);
  }
  if (byName.has(lower)) return byName.get(lower);
  // GetEntityCoords -> GET_ENTITY_COORDS
  const snake = q.replace(/([a-z0-9])([A-Z])/g, "$1_$2").toLowerCase();
  if (byName.has(snake)) return byName.get(snake);
  if (byName.has("_" + snake)) return byName.get("_" + snake);
  return null;
}

function search(query, namespace, limit) {
  const q = String(query || "").trim().toLowerCase();
  const tokens = q
    .replace(/([a-z0-9])([A-Z])/g, "$1 $2")
    .replace(/[_\s]+/g, " ")
    .split(" ")
    .filter(Boolean);
  const phrase = tokens.join(" ");
  const ns = namespace ? String(namespace).toUpperCase() : null;
  const results = [];
  for (const n of natives) {
    if (ns && n.namespace !== ns) continue;
    let score = 0;
    let matched = 0;
    for (const t of tokens) {
      const inName = n._name.includes(t);
      const inComment = n._comment.includes(t);
      if (inName || inComment) matched++;
      if (inName) score += 10;
      if (inComment) score += 2;
    }
    // tous les mots si 1-2 mots, sinon on tolère un mot manquant
    const needed = tokens.length <= 2 ? tokens.length : tokens.length - 1;
    if (matched < needed) continue;
    score += matched * 50;
    if (n._name === phrase) score += 100;
    else if (n._name.includes(phrase)) score += 30;
    if (n.hash.toLowerCase() === q) score += 200;
    if (!isUnnamed(n)) score += 1;
    results.push({ n, score });
  }
  results.sort((a, b) => b.score - a.score || a.n.name.localeCompare(b.n.name));
  return { total: results.length, items: results.slice(0, limit).map((r) => r.n) };
}

// ---------- Pont vers le serveur en marche (resource claude_bridge) ----------

const BRIDGE_URL = (process.env.REDM_BRIDGE_URL || "http://127.0.0.1:30120/claude_bridge").replace(/\/$/, "");
const BRIDGE_TOKEN = process.env.REDM_BRIDGE_TOKEN || "";

async function bridge(method, route, body) {
  if (!BRIDGE_TOKEN) throw new Error("REDM_BRIDGE_TOKEN n'est pas configuré pour le serveur MCP.");
  let res;
  try {
    res = await fetch(BRIDGE_URL + route, {
      method,
      headers: { Authorization: `Bearer ${BRIDGE_TOKEN}`, "Content-Type": "application/json" },
      body: body ? JSON.stringify(body) : undefined,
      signal: AbortSignal.timeout(8000),
    });
  } catch {
    throw new Error(`Serveur RedM injoignable sur ${BRIDGE_URL} : il est éteint, ou la resource claude_bridge n'est pas démarrée.`);
  }
  const text = await res.text();
  let data;
  try { data = JSON.parse(text); } catch {
    throw new Error(`Réponse inattendue (HTTP ${res.status}) : ${text.slice(0, 200)}`);
  }
  if (!res.ok) throw new Error(`claude_bridge a refusé (HTTP ${res.status}) : ${data.error || text}`);
  return data;
}

const ERROR_RE = /error|erreur|script error|failed|couldn't|could not|attempt to|stack traceback|warning|nil value/i;

function formatLogs(lines, onlyErrors) {
  const picked = onlyErrors ? lines.filter((l) => ERROR_RE.test(l.text)) : lines;
  if (!picked.length) return onlyErrors ? "Aucune erreur dans ces lignes." : "Aucune ligne.";
  return picked
    .map((l) => {
      const t = new Date(l.time * 1000).toLocaleTimeString("fr-FR");
      return `#${l.seq} ${t} [${l.channel}] ${l.text}`;
    })
    .join("\n");
}

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

async function serverStatus(args) {
  const s = await bridge("GET", "/status");
  const counts = {};
  for (const r of s.resources) counts[r.state] = (counts[r.state] || 0) + 1;
  const out = [
    `Serveur : ${s.hostname}`,
    `Joueurs : ${s.players.length}/${s.maxClients}` +
      (s.players.length ? " — " + s.players.map((p) => `${p.name} (#${p.id}, ${p.ping} ms)`).join(", ") : ""),
    `Resources : ${Object.entries(counts).map(([k, v]) => `${v} ${k}`).join(", ")}`,
    `Position actuelle des logs : #${s.logSeq}`,
  ];
  const filter = args.resource_filter ? String(args.resource_filter).toLowerCase() : null;
  const list = s.resources.filter((r) =>
    filter ? r.name.toLowerCase().includes(filter) : r.state !== "started" && r.state !== "stopped");
  if (list.length) {
    out.push("", filter ? `Resources contenant « ${filter} » :` : "Resources dans un état anormal :");
    out.push(...list.map((r) => `- ${r.name} : ${r.state}`));
  }
  return out.join("\n");
}

async function serverLogs(args) {
  const max = Math.min(Math.max(parseInt(args.lines, 10) || 100, 1), 1000);
  const since = parseInt(args.since, 10) || 0;
  const d = await bridge("GET", `/logs?since=${since}&max=${max}`);
  let lines = d.lines;
  if (args.contains) {
    const c = String(args.contains).toLowerCase();
    lines = lines.filter((l) => l.text.toLowerCase().includes(c));
  }
  const head = `Lignes ${lines.length} (position actuelle #${d.logSeq}, plus ancienne gardée #${d.oldestSeq})`;
  return head + "\n" + formatLogs(lines, !!args.only_errors);
}

async function serverCommand(args) {
  const action = String(args.action || "");
  const d = await bridge("POST", "/command", { action, resource: args.resource });
  const wait = Math.min(Math.max(parseInt(args.wait_seconds, 10) || 3, 0), 15);
  await sleep(wait * 1000);
  const logs = await bridge("GET", `/logs?since=${d.logSeq}&max=300`);
  const errors = logs.lines.filter((l) => ERROR_RE.test(l.text));
  return [
    `Exécuté : ${d.ran}`,
    errors.length ? `⚠ ${errors.length} ligne(s) d'erreur ou d'avertissement` : "Aucune erreur détectée dans la console.",
    "",
    `Console pendant les ${wait} s suivantes :`,
    formatLogs(logs.lines, false),
  ].join("\n");
}

// ---------- Logs du jeu (client RedM lancé sur ce PC) ----------

const CLIENT_LOG_DIR =
  process.env.REDM_CLIENT_LOG_DIR ||
  join(process.env.LOCALAPPDATA || join(process.env.USERPROFILE || "", "AppData", "Local"), "RedM", "RedM.app", "logs");

const CLIENT_ERROR_RE = /SCRIPT ERROR|script error|stack traceback|attempt to|Error loading script|Failed to load|Uncaught|TypeError|ReferenceError|\[NUI\].*error|crash/i;

function listClientLogs() {
  let files;
  try {
    files = readdirSync(CLIENT_LOG_DIR).filter((f) => /^CitizenFX_log_.*\.log$/i.test(f));
  } catch {
    throw new Error(`Dossier de logs RedM introuvable : ${CLIENT_LOG_DIR} (variable REDM_CLIENT_LOG_DIR pour le changer).`);
  }
  return files
    .map((f) => ({ file: f, mtime: statSync(join(CLIENT_LOG_DIR, f)).mtimeMs }))
    .sort((a, b) => b.mtime - a.mtime);
}

// "[  143812] [b1491_GTAProce]   MainThrd/ ^1SCRIPT ERROR: ...^7" -> { ms, text }
function parseClientLine(raw) {
  const m = raw.match(/^\[\s*(\d+)\]\s*\[[^\]]*\]\s*[^/]*\/ ?(.*)$/);
  const text = (m ? m[2] : raw).replace(/\^\d/g, "").replace(/\x1b\[[\d;]*m/g, "");
  return { ms: m ? Number(m[1]) : null, text };
}

// "native 00000000d7664fd1" -> ajoute le nom de la native quand on la connaît
function annotateNatives(text) {
  return text.replace(/native (?:0x)?([0-9a-f]{8,16})\b/gi, (all, hex) => {
    const n = byHash.get("0x" + hex.toLowerCase().padStart(16, "0"));
    return n ? `${all} (= ${n.name})` : all;
  });
}

function clientLogs(args) {
  const files = listClientLogs();
  if (!files.length) return `Aucun log RedM dans ${CLIENT_LOG_DIR}.`;
  if (args.list_files) {
    return files.slice(0, 20)
      .map((f) => `${f.file}  (modifié ${new Date(f.mtime).toLocaleString("fr-FR")})`).join("\n");
  }
  const chosen = args.file ? files.find((f) => f.file === args.file) : files[0];
  if (!chosen) return `Fichier inconnu : ${args.file}. Utiliser list_files pour voir la liste.`;

  const all = readFileSync(join(CLIENT_LOG_DIR, chosen.file), "utf8").split(/\r?\n/);
  const since = parseInt(args.since_line, 10) || 0;
  const max = Math.min(Math.max(parseInt(args.lines, 10) || 100, 1), 1000);
  const contains = args.contains ? String(args.contains).toLowerCase() : null;

  const picked = [];
  let keepAfter = 0; // garder la pile d'appels qui suit une erreur
  for (let i = since; i < all.length; i++) {
    if (!all[i].trim()) continue;
    const { text } = parseClientLine(all[i]);
    let keep = true;
    if (args.only_errors) {
      if (CLIENT_ERROR_RE.test(text)) { keepAfter = 6; keep = true; }
      else if (keepAfter > 0 && /^\s|^>|\.lua:\d+|\.js:\d+|traceback|in function/i.test(text)) { keepAfter--; keep = true; }
      else { keepAfter = 0; keep = false; }
    }
    if (keep && contains && !text.toLowerCase().includes(contains)) keep = false;
    if (keep) picked.push(`L${i + 1}  ${annotateNatives(text)}`);
  }
  const shown = picked.slice(-max);
  const age = Math.round((Date.now() - chosen.mtime) / 60000);
  return [
    `Fichier : ${chosen.file} (${all.length} lignes, modifié il y a ${age} min)` +
      (since ? `, à partir de la ligne ${since + 1}` : ""),
    `${picked.length} ligne(s) retenue(s)${picked.length > shown.length ? `, ${shown.length} dernières affichées` : ""}.` +
      ` Pour la suite : since_line=${all.length}`,
    "",
    shown.length ? shown.join("\n") : (args.only_errors ? "Aucune erreur." : "Aucune ligne."),
  ].join("\n");
}

// ---------- Base de données (utilisateur MySQL en lecture seule) ----------

const DB_URL = process.env.REDM_DB_URL || "";
let dbPool = null;

async function db() {
  if (!DB_URL) throw new Error("REDM_DB_URL n'est pas configuré (ex : mysql://lecteur:motdepasse@127.0.0.1:3306/ma_base).");
  if (!dbPool) {
    let mysql;
    try { mysql = await import("mysql2/promise"); } catch {
      throw new Error("Le package mysql2 n'est pas installé : lancer `npm install` dans le dossier du serveur MCP.");
    }
    dbPool = mysql.createPool({ uri: DB_URL, connectionLimit: 2, multipleStatements: false, dateStrings: true });
  }
  return dbPool;
}

const READ_ONLY_SQL = /^\s*(select|show|describe|desc|explain|with)\b/i;

function cell(v) {
  if (v === null || v === undefined) return "NULL";
  if (Buffer.isBuffer(v)) return `<binaire ${v.length} o>`;
  const s = typeof v === "object" ? JSON.stringify(v) : String(v);
  return s.length > 300 ? s.slice(0, 300) + "…" : s;
}

function formatRows(rows, limit) {
  if (!Array.isArray(rows) || !rows.length) return "0 ligne.";
  const shown = rows.slice(0, limit);
  const cols = Object.keys(shown[0]);
  const out = [cols.join(" | "), ...shown.map((r) => cols.map((c) => cell(r[c])).join(" | "))];
  if (rows.length > shown.length) out.push(`… ${rows.length - shown.length} ligne(s) de plus (augmenter limit ou ajouter un LIMIT)`);
  return `${rows.length} ligne(s)\n` + out.join("\n");
}

async function dbTables(args) {
  const pool = await db();
  if (args.table) {
    const [cols] = await pool.query(
      "SELECT COLUMN_NAME AS colonne, COLUMN_TYPE AS type, IS_NULLABLE AS nullable, COLUMN_KEY AS cle, COLUMN_DEFAULT AS defaut " +
        "FROM information_schema.COLUMNS WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = ? ORDER BY ORDINAL_POSITION",
      [args.table]);
    if (!cols.length) return `Table introuvable : ${args.table}`;
    return `Table ${args.table}\n` + formatRows(cols, 500);
  }
  const [tables] = await pool.query(
    "SELECT TABLE_NAME AS table_, TABLE_ROWS AS lignes_estimees FROM information_schema.TABLES " +
      "WHERE TABLE_SCHEMA = DATABASE() ORDER BY TABLE_NAME");
  return formatRows(tables, 1000);
}

async function dbQuery(args) {
  const sql = String(args.sql || "").trim().replace(/;\s*$/, "");
  if (!READ_ONLY_SQL.test(sql) || sql.includes(";")) {
    throw new Error("Seules les requêtes de lecture sont acceptées (SELECT, SHOW, DESCRIBE, EXPLAIN, WITH), une seule à la fois.");
  }
  const limit = Math.min(Math.max(parseInt(args.limit, 10) || 50, 1), 1000);
  const pool = await db();
  const [rows] = await pool.query({ sql, timeout: 10000 });
  return formatRows(rows, limit);
}

// ---------- Outils MCP ----------

const TOOLS = [
  {
    name: "search_natives",
    description:
      "Cherche des natives RDR3/RedM par mots-clés (nom ou description, en anglais). " +
      "Ex : 'horse stamina', 'set ped config flag', 'GetEntityCoords', ou un hash 0x...",
    inputSchema: {
      type: "object",
      properties: {
        query: { type: "string", description: "Mots-clés en anglais, nom de native ou hash" },
        namespace: { type: "string", description: "Filtre optionnel : PED, ENTITY, PLAYER, HUD, ..." },
        limit: { type: "integer", description: "Nombre max de résultats (défaut 15, max 50)" },
      },
      required: ["query"],
    },
  },
  {
    name: "get_native",
    description:
      "Détail complet d'une native : signature, description, et exemple d'appel en Lua " +
      "(nom PascalCase et Citizen.InvokeNative). Accepte le nom (GET_ENTITY_COORDS ou GetEntityCoords) ou le hash.",
    inputSchema: {
      type: "object",
      properties: { name_or_hash: { type: "string" } },
      required: ["name_or_hash"],
    },
  },
  {
    name: "list_namespaces",
    description: "Liste les catégories (namespaces) de natives RDR3 avec leur nombre de natives.",
    inputSchema: { type: "object", properties: {} },
  },
  {
    name: "server_status",
    description:
      "État du serveur RedM en marche : joueurs connectés, nombre de resources par état, resources en échec. " +
      "Avec resource_filter, montre l'état des resources dont le nom contient ce texte.",
    inputSchema: {
      type: "object",
      properties: { resource_filter: { type: "string", description: "Ex : 'k_' ou 'vorp_inventory'" } },
    },
  },
  {
    name: "server_logs",
    description:
      "Lit la console du serveur RedM (lignes capturées depuis le démarrage de claude_bridge). " +
      "since = numéro de ligne (#) après lequel lire ; only_errors pour ne garder que erreurs/avertissements.",
    inputSchema: {
      type: "object",
      properties: {
        lines: { type: "integer", description: "Nombre max de lignes récentes (défaut 100)" },
        since: { type: "integer", description: "Ne renvoyer que les lignes après ce numéro" },
        only_errors: { type: "boolean" },
        contains: { type: "string", description: "Ne garder que les lignes contenant ce texte (ex : nom de resource)" },
      },
    },
  },
  {
    name: "server_command",
    description:
      "Exécute sur le serveur RedM : ensure / restart / start / stop d'une resource, ou refresh " +
      "(relit la liste des resources). Attend quelques secondes puis renvoie la console, erreurs signalées. " +
      "Un restart déconnecte les fonctionnalités de la resource pour les joueurs : prévenir l'utilisateur si des joueurs sont en ligne.",
    inputSchema: {
      type: "object",
      properties: {
        action: { type: "string", enum: ["ensure", "restart", "start", "stop", "refresh"] },
        resource: { type: "string", description: "Nom de la resource (inutile pour refresh)" },
        wait_seconds: { type: "integer", description: "Attente avant de lire la console (défaut 3, max 15)" },
      },
      required: ["action"],
    },
  },
  {
    name: "client_logs",
    description:
      "Lit le log du jeu RedM lancé sur ce PC (ce qui s'affiche dans la console F8) : erreurs de scripts client, NUI, chargement. " +
      "only_errors garde les erreurs et leur pile d'appels ; les hash de natives sont traduits en nom. " +
      "since_line pour ne lire que la suite après une lecture précédente.",
    inputSchema: {
      type: "object",
      properties: {
        only_errors: { type: "boolean" },
        lines: { type: "integer", description: "Nombre max de lignes (les plus récentes, défaut 100)" },
        since_line: { type: "integer", description: "Ne lire qu'à partir de cette ligne du fichier" },
        contains: { type: "string", description: "Ne garder que les lignes contenant ce texte (ex : nom de resource)" },
        file: { type: "string", description: "Un ancien fichier de log précis (par défaut le plus récent)" },
        list_files: { type: "boolean", description: "Lister les fichiers de log disponibles" },
      },
    },
  },
  {
    name: "db_tables",
    description:
      "Base de données du serveur, en lecture seule : sans argument, liste les tables ; avec table, donne ses colonnes et types.",
    inputSchema: { type: "object", properties: { table: { type: "string" } } },
  },
  {
    name: "db_query",
    description:
      "Exécute une requête de LECTURE sur la base du serveur (SELECT / SHOW / DESCRIBE / EXPLAIN / WITH). " +
      "L'utilisateur MySQL n'a que le droit SELECT : toute écriture est refusée par la base. " +
      "Pour modifier des données, écrire le SQL et le donner à l'utilisateur.",
    inputSchema: {
      type: "object",
      properties: {
        sql: { type: "string" },
        limit: { type: "integer", description: "Lignes affichées au maximum (défaut 50)" },
      },
      required: ["sql"],
    },
  },
];

async function callTool(name, args = {}) {
  if (name === "client_logs") return clientLogs(args);
  if (name === "db_tables") return dbTables(args);
  if (name === "db_query") return dbQuery(args);
  if (name === "server_status") return serverStatus(args);
  if (name === "server_logs") return serverLogs(args);
  if (name === "server_command") return serverCommand(args);
  if (name === "search_natives") {
    if (!natives.length) return "Base des natives absente : lancer `npm run update-natives` dans le dossier du serveur MCP.";
    const limit = Math.min(Math.max(parseInt(args.limit, 10) || 15, 1), 50);
    const { total, items } = search(args.query, args.namespace, limit);
    if (!items.length) return `Aucune native trouvée pour « ${args.query} ».`;
    const head = `${total} résultat(s) pour « ${args.query} »${args.namespace ? ` dans ${args.namespace}` : ""}` +
      (total > items.length ? ` — ${items.length} affichés` : "");
    return [head, ...items.map((n) => formatNative(n, false))].join("\n\n");
  }
  if (name === "get_native") {
    const n = findOne(args.name_or_hash);
    if (n) return formatNative(n, true);
    const { items } = search(args.name_or_hash, null, 5);
    const hint = items.length ? `\nProches : ${items.map((i) => i.name).join(", ")}` : "";
    return `Native introuvable : « ${args.name_or_hash} ».${hint}`;
  }
  if (name === "list_namespaces") {
    const counts = {};
    for (const n of natives) counts[n.namespace] = (counts[n.namespace] || 0) + 1;
    return Object.entries(counts)
      .sort((a, b) => b[1] - a[1])
      .map(([k, v]) => `${k} : ${v}`)
      .join("\n");
  }
  throw new Error(`Outil inconnu : ${name}`);
}

// ---------- Protocole MCP (JSON-RPC 2.0 sur stdio, un message par ligne) ----------

function send(msg) {
  process.stdout.write(JSON.stringify({ jsonrpc: "2.0", ...msg }) + "\n");
}

function handle(msg) {
  const { id, method, params } = msg;
  const isRequest = id !== undefined && id !== null;
  try {
    switch (method) {
      case "initialize": {
        const asked = params?.protocolVersion;
        const protocolVersion = SUPPORTED_PROTOCOLS.includes(asked) ? asked : SUPPORTED_PROTOCOLS[0];
        return send({ id, result: { protocolVersion, capabilities: { tools: {} }, serverInfo: SERVER_INFO } });
      }
      case "ping":
        return isRequest && send({ id, result: {} });
      case "tools/list":
        return send({ id, result: { tools: TOOLS } });
      case "tools/call": {
        Promise.resolve()
          .then(() => callTool(params?.name, params?.arguments))
          .then((text) => send({ id, result: { content: [{ type: "text", text }] } }))
          .catch((e) => send({ id, result: { content: [{ type: "text", text: String(e.message || e) }], isError: true } }));
        return;
      }
      default:
        if (isRequest) send({ id, error: { code: -32601, message: `Méthode non gérée : ${method}` } });
    }
  } catch (e) {
    if (isRequest) send({ id, error: { code: -32603, message: String(e.message || e) } });
  }
}

const rl = createInterface({ input: process.stdin });
rl.on("line", (line) => {
  if (!line.trim()) return;
  let msg;
  try { msg = JSON.parse(line); } catch {
    return send({ id: null, error: { code: -32700, message: "JSON invalide" } });
  }
  if (Array.isArray(msg)) msg.forEach(handle); else handle(msg);
});

process.stderr.write(`[redm-local] ${natives.length} natives chargées\n`);
