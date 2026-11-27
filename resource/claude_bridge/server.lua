-- claude_bridge: local HTTP bridge for the cfx-dev-mcp MCP server.
--
-- Security:
--   * only accepts requests coming from the machine itself (127.0.0.0/8, ::1),
--     because the server's HTTP port is usually open to the internet.
--     Warning: behind a reverse proxy on the same machine, every request looks
--     local; the token is then the only protection;
--   * requires the secret token of the `claude_bridge_token` convar (set with `set`,
--     so never sent to clients); without a token, everything is refused;
--   * only runs a closed list of commands: ensure / restart / start / stop
--     on a resource (never on claude_bridge itself), and refresh.
--
-- Endpoints: http://127.0.0.1:<port>/claude_bridge/<route>
--   GET  /status                      -> server, players, resource states
--   GET  /logs?max=<n>                -> the last n console lines
--   GET  /logs?since=<seq>&max=<n>    -> the lines after <seq>, in order (more = some are left)
--   POST /command  {"action","resource"}
-- Every response carries bootId: if it changes, the resource restarted and numbering starts again from 1.

local RESOURCE = GetCurrentResourceName()
local MAX_LINES = 4000
local MAX_PENDING = 8192
local BOOT_ID = ('%d-%d'):format(os.time(), math.random(100000, 999999))

-- ---------- Console capture (ring buffer) ----------

local ring = {}       -- ring[((seq - 1) % MAX_LINES) + 1] = { seq, time, channel, text }
local seq = 0
local pending = {}    -- line fragment not finished yet, per channel
local pendingAt = {}  -- time (ms) of the last append to this fragment

local function clean(text)
    text = text:gsub('\27%[[%d;]*m', '')   -- ANSI colour codes
    text = text:gsub('%^%d', '')           -- Cfx colour codes (^1, ^7...)
    return text
end

local function push(channel, text)
    text = clean(text)
    if not text:match('%S') then return end
    seq = seq + 1
    ring[((seq - 1) % MAX_LINES) + 1] = { seq = seq, time = os.time(), channel = channel, text = text }
end

local function oldestSeq()
    if seq == 0 then return 0 end
    return math.max(1, seq - MAX_LINES + 1)
end

local function flushPending(olderThanMs)
    local now = GetGameTimer()
    for channel, text in pairs(pending) do
        if text ~= '' and (not olderThanMs or now - (pendingAt[channel] or 0) >= olderThanMs) then
            push(channel, text)
            pending[channel] = nil
            pendingAt[channel] = nil
        end
    end
end

-- Messages sometimes arrive in several pieces (colours, print with several
-- arguments): they are joined until the newline.
-- Warning: never print() here (infinite loop).
RegisterConsoleListener(function(channel, message)
    if not message or message == '' then return end
    channel = channel or ''
    local data = (pending[channel] or '') .. tostring(message)
    local start = 1
    while true do
        local nl = data:find('\n', start, true)
        if not nl then break end
        push(channel, (data:sub(start, nl - 1):gsub('\r$', '')))
        start = nl + 1
    end
    local rest = data:sub(start)
    if #rest > MAX_PENDING then
        push(channel, rest)
        rest = ''
    end
    pending[channel] = rest ~= '' and rest or nil
    pendingAt[channel] = rest ~= '' and GetGameTimer() or nil
end)

-- A fragment without a newline still shows up eventually.
CreateThread(function()
    while true do
        Wait(500)
        flushPending(500)
    end
end)

-- ---------- Helpers ----------

local function parseQuery(path)
    local query = {}
    local qs = path:match('%?(.*)$')
    if qs then
        for k, v in qs:gmatch('([^&=]+)=([^&]*)') do query[k] = v end
    end
    return query
end

-- "127.0.0.1:5321", "[::1]:5321", "[::ffff:127.0.0.1]:5321", "::1"
local function isLocal(address)
    if type(address) ~= 'string' then return false end
    local host = address:match('^%[(.-)%]:%d+$')
    if not host then
        local _, colons = address:gsub(':', '')
        host = colons == 1 and address:match('^(.-):%d+$') or address
    end
    host = host:lower()
    return host == '::1'
        or host:match('^127%.%d+%.%d+%.%d+$') ~= nil
        or host:match('^::ffff:127%.%d+%.%d+%.%d+$') ~= nil
end

local function header(req, name)
    for k, v in pairs(req.headers or {}) do
        if type(k) == 'string' and k:lower() == name then return v end
    end
end

-- comparison without early exit
local function sameString(a, b)
    if type(a) ~= 'string' or type(b) ~= 'string' or #a ~= #b then return false end
    local diff = 0
    for i = 1, #a do
        if a:byte(i) ~= b:byte(i) then diff = diff + 1 end
    end
    return diff == 0
end

local function reply(res, code, payload)
    payload.bootId = BOOT_ID
    local ok, body = pcall(json.encode, payload)
    if not ok then
        code, body = 500, json.encode({ error = 'JSON encoding failed', bootId = BOOT_ID })
    end
    res.writeHead(code, { ['Content-Type'] = 'application/json; charset=utf-8' })
    res.send(body)
end

-- ---------- Routes ----------

local function routeStatus()
    flushPending()
    local resources = {}
    for i = 0, GetNumResources() - 1 do
        local name = GetResourceByFindIndex(i)
        if name then
            resources[#resources + 1] = { name = name, state = GetResourceState(name) }
        end
    end
    table.sort(resources, function(a, b) return a.name < b.name end)

    local players = {}
    for _, src in ipairs(GetPlayers()) do
        players[#players + 1] = { id = tonumber(src), name = GetPlayerName(src), ping = GetPlayerPing(src) }
    end

    return {
        hostname = GetConvar('sv_hostname', ''),
        maxClients = GetConvarInt('sv_maxclients', 0),
        players = players,
        resources = resources,
        logSeq = seq,
    }
end

local function routeLogs(query)
    flushPending()
    local max = math.max(1, math.min(math.floor(tonumber(query.max) or 200), 1000))
    local since = tonumber(query.since)
    local oldest = oldestSeq()
    local out = {}
    local first, last
    if since and since >= 0 then
        -- continuing a read: in order, from since + 1
        first = math.max(math.floor(since) + 1, oldest)
        last = math.min(seq, first + max - 1)
    else
        -- latest lines
        last = seq
        first = math.max(oldest, seq - max + 1)
    end
    if seq > 0 then
        for s = first, last do
            out[#out + 1] = ring[((s - 1) % MAX_LINES) + 1]
        end
    end
    return {
        lines = out,
        logSeq = seq,
        oldestSeq = oldest,
        more = since ~= nil and last < seq,
        gap = since ~= nil and since >= 0 and since + 1 < oldest,
    }
end

local ACTIONS = { ensure = true, restart = true, start = true, stop = true, refresh = true }

local function routeCommand(body)
    local ok, data = pcall(json.decode, body or '')
    if not ok or type(data) ~= 'table' then return 400, { error = 'Invalid JSON' } end

    local action = tostring(data.action or '')
    if not ACTIONS[action] then
        return 400, { error = 'Action refused. Allowed: ensure, restart, start, stop, refresh' }
    end

    flushPending()
    local before = seq
    if action == 'refresh' then
        ExecuteCommand('refresh')
        return 200, { ok = true, ran = 'refresh', logSeq = before }
    end

    local resource = tostring(data.resource or '')
    if not resource:match('^[%w_%-%.]+$') then
        return 400, { error = 'Invalid resource name' }
    end
    -- Acting on itself from its own HTTP request crashes FXServer (SIGSEGV:
    -- the response belongs to the instance that was just stopped). Do it from the console.
    if resource == RESOURCE then
        return 400, { error = 'claude_bridge cannot act on itself: restart it from the txAdmin console' }
    end
    if GetResourceState(resource) == 'missing' then
        return 404, { error = ('Resource not found: %s (run refresh if it was just created)'):format(resource) }
    end

    ExecuteCommand(('%s %s'):format(action, resource))
    return 200, { ok = true, ran = action .. ' ' .. resource, logSeq = before }
end

-- ---------- HTTP server ----------

SetHttpHandler(function(req, res)
    if not isLocal(req.address) then
        return reply(res, 403, { error = 'Local access only' })
    end

    local token = GetConvar('claude_bridge_token', '')
    if token == '' then
        return reply(res, 503, { error = 'claude_bridge_token is not set in server.cfg' })
    end
    if not sameString(header(req, 'authorization'), 'Bearer ' .. token) then
        return reply(res, 401, { error = 'Invalid token' })
    end

    local path = (req.path or '/'):gsub('%?.*$', '')
    local query = parseQuery(req.path or '')

    if req.method == 'GET' and path == '/status' then
        return reply(res, 200, routeStatus())
    elseif req.method == 'GET' and path == '/logs' then
        return reply(res, 200, routeLogs(query))
    elseif req.method == 'POST' and path == '/command' then
        req.setDataHandler(function(body)
            local code, payload = routeCommand(body)
            reply(res, code, payload)
        end)
        return
    end

    reply(res, 404, { error = 'Unknown route' })
end)

print(('[claude_bridge] ready on /%s (local access + token)'):format(RESOURCE))
