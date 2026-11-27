# redm-dev-mcp

A local [MCP](https://modelcontextprotocol.io) server that gives AI coding assistants (Claude Code, Cursor, any MCP client) real context for **RedM** development:

- **RDR3 natives**: search more than 7,000 natives by keyword, name or hash, with signatures, descriptions and ready-to-paste Lua calls.
- **Your running server**: status, console logs and errors, `ensure`/`restart` of a resource followed by the console output that comes right after.
- **Your game client**: the F8 console written to the RedM log file (client Lua errors, NUI/JS errors), with native hashes translated to names.
- **Your database**: read-only SQL, enforced by a MySQL user that only has `SELECT`.

Everything runs on your machine. The only network access is downloading the natives database at install time. Code is plain and short so you can audit it: one Node file and one small Lua resource, with `mysql2` as the only dependency.

> The assistant can write code, restart the resource, read the error and fix it, without you copying console output back and forth.

## Tools

| Tool | What it does | Needs |
|---|---|---|
| `search_natives` | Keyword / name / hash search across RDR3 natives | nothing |
| `get_native` | Full signature, description, Lua usage (`PascalCase` and `Citizen.InvokeNative`) | nothing |
| `list_namespaces` | Native categories | nothing |
| `server_status` | Players, resource states, failed resources | bridge |
| `server_logs` | Server console (filter: errors only, text) | bridge |
| `server_command` | `ensure` / `restart` / `start` / `stop` / `refresh`, then returns the console | bridge |
| `client_logs` | RedM client log (F8): script errors + stack traces, NUI errors | game on the same PC |
| `db_tables` | Tables, or the columns of one table | read-only DB user |
| `db_query` | `SELECT` / `SHOW` / `DESCRIBE` / `EXPLAIN` / `WITH` | read-only DB user |

Tool descriptions and output are currently in French.

## Install

Requires Node.js 18+.

```bash
git clone https://github.com/<you>/redm-dev-mcp.git
cd redm-dev-mcp
npm install            # also downloads the natives database
```

Register it with Claude Code. Only `node path/to/server.mjs` is required; each `-e` line turns on one optional feature.

```bash
claude mcp add --scope user redm-dev \
  -e REDM_BRIDGE_URL=http://127.0.0.1:30120/claude_bridge \
  -e REDM_BRIDGE_TOKEN=<your token> \
  -e REDM_DB_URL=mysql://mcp_ro:<password>@127.0.0.1:3306/<your_db> \
  -- node /absolute/path/to/redm-dev-mcp/server.mjs
```

For other MCP clients, use the same command, arguments and environment variables in their config.

### Environment variables

| Variable | Default | Purpose |
|---|---|---|
| `REDM_BRIDGE_URL` | `http://127.0.0.1:30120/claude_bridge` | Your server's HTTP port (the `endpoint_add_tcp` port) + `/claude_bridge` |
| `REDM_BRIDGE_TOKEN` | none | Same value as `claude_bridge_token` in `server.cfg` |
| `REDM_CLIENT_LOG_DIR` | `%LOCALAPPDATA%\RedM\RedM.app\logs` | RedM client log folder |
| `REDM_DB_URL` | none | MySQL/MariaDB URL of a **read-only** user |

## Server bridge (optional)

1. Copy `resource/claude_bridge` into your server's `resources` folder.
2. Add this to `server.cfg`, **before** your other `ensure` lines so it captures boot logs:

```cfg
set claude_bridge_token "<long random string>"   # `set`, not `setr`: never sent to clients
add_ace resource.claude_bridge command.ensure allow
add_ace resource.claude_bridge command.restart allow
add_ace resource.claude_bridge command.start allow
add_ace resource.claude_bridge command.stop allow
add_ace resource.claude_bridge command.refresh allow
ensure claude_bridge
```

Generate a token with `node -e "console.log(require('crypto').randomBytes(24).toString('hex'))"`.

**Security model**: your server's HTTP port is usually public, so the bridge:
- answers only requests coming from the machine itself (`127.0.0.1` / `::1`);
- requires the token, and refuses everything if none is set;
- can only run the 5 commands above, which are also the only ACE permissions it gets.

It is meant for a **development** server running on the same machine as your editor.

## Read-only database user (optional)

```sql
CREATE USER 'mcp_ro'@'localhost' IDENTIFIED BY '<password>';
CREATE USER 'mcp_ro'@'127.0.0.1' IDENTIFIED BY '<password>';
GRANT SELECT, SHOW VIEW ON `your_db`.* TO 'mcp_ro'@'localhost';
GRANT SELECT, SHOW VIEW ON `your_db`.* TO 'mcp_ro'@'127.0.0.1';
FLUSH PRIVILEGES;
```

The server also rejects anything that is not a single read query. The real guarantee is the database itself: with only `SELECT`, any write fails. **Never use your server's main (root) account here.**

## Updating natives

```bash
npm run update-natives
```

## Credits

- Natives data: [alloc8or/rdr3-nativedb-data](https://github.com/alloc8or/rdr3-nativedb-data). It is downloaded at install time and not redistributed here.

## License

MIT
