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
--   GET  /context                     -> the saved checkpoints (player context)
--   POST /context  {"action","name"}  -> save / load / delete a checkpoint (game_context)
--   GET  /world                       -> current in-game clock and weather
--   POST /world    {"time","weather","freeze_time"} -> set clock and weather (game_world)
--   POST /lab      {"action", ...}   -> anim lab on one player's client (anim_* tools)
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

-- ---------- Requests to the game clients (context, world) ----------

-- The player context (position, weapon...) and the clock/weather only exist on
-- the game clients. A request is broadcast, each client answers with its data,
-- and the route answers the HTTP call once the collection window is over.
local CP_FILE = 'checkpoints.json'
local COLLECT_MS = 1500
local reqSeq = 0
local pendingCtx = {}   -- id -> { results = { [src] = data }, callback, expire }

RegisterNetEvent('claude_bridge:ctxResult', function(id, data)
    local p = pendingCtx[id]
    if not p or type(data) ~= 'table' then return end
    p.results[source] = data
end)

-- callback(results): results[src] = data, called once, at most COLLECT_MS later.
local function askClients(action, payload, callback)
    reqSeq = reqSeq + 1
    pendingCtx[reqSeq] = {
        results = {},
        callback = callback,
        expire = GetGameTimer() + COLLECT_MS,
    }
    TriggerClientEvent('claude_bridge:ctx', -1, reqSeq, action, payload or {})
end

CreateThread(function()
    while true do
        Wait(300)
        local now = GetGameTimer()
        for id, p in pairs(pendingCtx) do
            if now >= p.expire then
                pendingCtx[id] = nil
                pcall(p.callback, p.results)
            end
        end
    end
end)

-- ---------- Checkpoints (player context, persisted) ----------

local checkpoints = {}

do
    local raw = LoadResourceFile(RESOURCE, CP_FILE)
    if raw and raw ~= '' then
        local ok, data = pcall(json.decode, raw)
        if ok and type(data) == 'table' then checkpoints = data end
    end
end

local function saveCheckpoints()
    local ok, data = pcall(json.encode, checkpoints)
    if ok and type(data) == 'string' then
        SaveResourceFile(RESOURCE, CP_FILE, data, #data)
    end
end

-- Readable one-line summary of a player snapshot.
local function snapshotSummary(data)
    if type(data) ~= 'table' then return 'no data' end
    local parts = {}
    if type(data.ped) == 'table' and data.ped.x then
        parts[#parts + 1] = ('pos %.0f %.0f %.0f'):format(data.ped.x, data.ped.y, data.ped.z)
        if data.ped.health then parts[#parts + 1] = ('health %s'):format(tostring(data.ped.health)) end
        if data.ped.weapon and data.ped.weapon ~= 0 then
            parts[#parts + 1] = ('weapon 0x%x'):format(data.ped.weapon)
        end
    end
    if type(data.world) == 'table' and data.world.hours then
        parts[#parts + 1] = ('time %02d:%02d'):format(data.world.hours, data.world.minutes or 0)
        if data.world.weather then parts[#parts + 1] = ('weather %s'):format(tostring(data.world.weather)) end
    end
    return #parts > 0 and table.concat(parts, ', ') or 'no data'
end

local function notify(src, text)
    if src then TriggerClientEvent('claude_bridge:say', src, text) end
end

local function sanitizeName(raw)
    local name = tostring(raw or 'auto'):gsub('[^%w_%-]', ''):sub(1, 32)
    if name == '' then return nil end
    return name
end

RegisterNetEvent('claude_bridge:cpSave', function(name)
    local requester = source
    local cpName = sanitizeName(name)
    if not cpName then return notify(requester, 'invalid checkpoint name.') end
    askClients('get', {}, function(results)
        local count = 0
        for _, data in pairs(results) do
            if type(data) == 'table' and data.ped then count = count + 1 end
        end
        if count == 0 then
            return notify(requester, 'no game client answered (is a player in game?).')
        end
        checkpoints[cpName] = { savedAt = os.time(), players = results }
        saveCheckpoints()
        notify(requester, ('checkpoint "%s" saved for %d player(s): %s')
            :format(cpName, count, snapshotSummary(results[next(results)])))
    end)
end)

RegisterNetEvent('claude_bridge:cpLoad', function(name)
    local requester = source
    local cpName = sanitizeName(name)
    local cp = cpName and checkpoints[cpName]
    if not cp then
        return notify(requester, ('checkpoint "%s" not found (see /cplist).'):format(tostring(cpName or name)))
    end
    for src, data in pairs(cp.players) do
        -- keys read back from checkpoints.json are strings ("1"), players are addressed by number
        local sid = tonumber(src) or src
        if GetPlayerName(sid) then
            TriggerClientEvent('claude_bridge:ctx', sid, 0, 'restore', { ped = data.ped, world = data.world })
        end
    end
    notify(requester, ('checkpoint "%s" loaded.'):format(cpName))
end)

RegisterNetEvent('claude_bridge:cpList', function()
    local requester = source
    local names = {}
    for name, cp in pairs(checkpoints) do
        local who = {}
        for _, data in pairs(cp.players or {}) do
            who[#who + 1] = tostring(data.name or '?')
        end
        names[#names + 1] = ('"%s" (%s, %s)'):format(name, os.date('%Y-%m-%d %H:%M', cp.savedAt or 0), table.concat(who, ', '))
    end
    table.sort(names)
    notify(requester, #names > 0 and table.concat(names, ' | ') or 'no checkpoint yet (/cps [name]).')
end)

RegisterNetEvent('claude_bridge:cpDelete', function(name)
    local requester = source
    local cpName = sanitizeName(name)
    if cpName and checkpoints[cpName] then
        checkpoints[cpName] = nil
        saveCheckpoints()
        notify(requester, ('checkpoint "%s" deleted.'):format(cpName))
    else
        notify(requester, ('checkpoint "%s" not found.'):format(tostring(name)))
    end
end)

-- ---------- Auto-restore after a resource restart ----------

-- The dev loop: ensure/restart of any resource then re-applies the last known
-- context to every connected player (position, health, weapon). Clock and
-- weather are left alone: time-sync scripts would fight it. Convar:
-- set claude_bridge_auto_context 0  (in server.cfg or the console) to disable.
local lastAuto = 0

AddEventHandler('onResourceStart', function(resource)
    if resource == RESOURCE then return end
    if GetConvar('claude_bridge_auto_context', '1') ~= '1' then return end
    if #GetPlayers() == 0 then return end
    local now = GetGameTimer()
    if now - lastAuto < 5000 then return end
    lastAuto = now
    SetTimeout(1500, function()
        TriggerClientEvent('claude_bridge:autoRestore', -1)
    end)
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

-- ---------- Routes: context and world ----------

local function routeContextList()
    local list = {}
    for name, cp in pairs(checkpoints) do
        local players = {}
        for src, data in pairs(cp.players or {}) do
            players[#players + 1] = {
                player = tostring(data.name or ('src ' .. tostring(src))),
                summary = snapshotSummary(data),
            }
        end
        list[#list + 1] = { name = name, savedAt = cp.savedAt or 0, players = players }
    end
    table.sort(list, function(a, b) return a.name < b.name end)
    return { checkpoints = list }
end

local function routeContextWrite(res, body)
    local ok, data = pcall(json.decode, body or '')
    if not ok or type(data) ~= 'table' then return reply(res, 400, { error = 'Invalid JSON' }) end

    local action = tostring(data.action or '')
    if action == 'save' then
        local cpName = sanitizeName(data.name)
        if not cpName then return reply(res, 400, { error = 'Invalid checkpoint name' }) end
        if #GetPlayers() == 0 then return reply(res, 503, { error = 'No player connected to the game' }) end
        askClients('get', {}, function(results)
            local count = 0
            for _, d in pairs(results) do
                if type(d) == 'table' and d.ped then count = count + 1 end
            end
            if count == 0 then
                return reply(res, 503, { error = 'No game client answered (a player must be in game)' })
            end
            checkpoints[cpName] = { savedAt = os.time(), players = results }
            saveCheckpoints()
            local players = {}
            for _, d in pairs(results) do
                players[#players + 1] = { player = tostring(d.name or '?'), summary = snapshotSummary(d) }
            end
            reply(res, 200, { ok = true, name = cpName, saved = count, players = players })
        end)
    elseif action == 'load' then
        local cpName = sanitizeName(data.name)
        local cp = cpName and checkpoints[cpName]
        if not cp then
            return reply(res, 404, { error = ('Checkpoint not found: %s (see GET /context or /cplist)'):format(tostring(cpName or data.name)) })
        end
        local restored = {}
        for src, d in pairs(cp.players or {}) do
            -- keys read back from checkpoints.json are strings ("1"), players are addressed by number
            local sid = tonumber(src) or src
            if GetPlayerName(sid) then
                TriggerClientEvent('claude_bridge:ctx', sid, 0, 'restore', { ped = d.ped, world = d.world })
                restored[#restored + 1] = tostring(GetPlayerName(sid))
            end
        end
        if #restored == 0 then
            return reply(res, 503, { error = 'No player of this checkpoint is connected anymore' })
        end
        reply(res, 200, { ok = true, name = cpName, restoredTo = restored })
    elseif action == 'delete' then
        local cpName = sanitizeName(data.name)
        if not cpName or not checkpoints[cpName] then
            return reply(res, 404, { error = ('Checkpoint not found: %s'):format(tostring(cpName or data.name)) })
        end
        checkpoints[cpName] = nil
        saveCheckpoints()
        reply(res, 200, { ok = true, deleted = cpName })
    else
        reply(res, 400, { error = 'Action refused. Allowed: save, load, delete' })
    end
end

local function routeWorldGet(res)
    askClients('get', {}, function(results)
        for _, d in pairs(results) do
            if type(d) == 'table' and type(d.world) == 'table' then
                return reply(res, 200, { world = d.world })
            end
        end
        reply(res, 503, { error = 'No game client answered (a player must be in game)' })
    end)
end

local function routeWorldSet(res, body)
    local ok, data = pcall(json.decode, body or '')
    if not ok or type(data) ~= 'table' then return reply(res, 400, { error = 'Invalid JSON' }) end

    local payload = {}
    if data.time ~= nil and data.time ~= '' then
        local h, m = tostring(data.time):match('^(%d?%d):(%d%d)$')
        h, m = tonumber(h), tonumber(m)
        if not h or not m or h > 23 or m > 59 then
            return reply(res, 400, { error = 'Invalid time, expected "HH:MM" (00:00 to 23:59)' })
        end
        payload.hours, payload.minutes = h, m
    end
    if data.weather ~= nil and data.weather ~= '' then
        local weather = tostring(data.weather):gsub('[^%w_]', ''):upper():sub(1, 32)
        if weather == '' then return reply(res, 400, { error = 'Invalid weather name' }) end
        payload.weather = weather
    end
    if data.freeze_time ~= nil then payload.freeze = data.freeze_time == true end
    if payload.hours == nil and payload.weather == nil and data.freeze_time == nil then
        return reply(res, 400, { error = 'Nothing to set: give time ("HH:MM"), weather, or freeze_time' })
    end
    if #GetPlayers() == 0 then return reply(res, 503, { error = 'No player connected to the game' }) end

    askClients('world', payload, function(results)
        local world, count
        for _, d in pairs(results) do
            if type(d) == 'table' and type(d.world) == 'table' then
                world, count = d.world, (count or 0) + 1
            end
        end
        if not world then
            return reply(res, 503, { error = 'No game client answered (a player must be in game)' })
        end
        reply(res, 200, { ok = true, applied = payload, clients = count, world = world })
    end)
end

-- ---------- Route: anim lab (one player's game client) ----------
-- Plays an animation, attaches local props, samples transforms, drives a camera
-- on ONE player's client. Disable with: set claude_bridge_lab 0

local LAB_TIMEOUT_MS = 12000
local labSeq = 0
local pendingLab = {}   -- id -> { src, callback, expire }

RegisterNetEvent('claude_bridge:labResult', function(id, data)
    local p = pendingLab[id]
    -- only the player that was asked can answer
    if not p or p.src ~= source then return end
    pendingLab[id] = nil
    pcall(p.callback, type(data) == 'table' and data or { error = 'invalid answer from the game client' })
end)

CreateThread(function()
    while true do
        Wait(500)
        local now = GetGameTimer()
        for id, p in pairs(pendingLab) do
            if now >= p.expire then
                pendingLab[id] = nil
                pcall(p.callback, nil)
            end
        end
    end
end)

local function askOne(src, action, payload, callback)
    labSeq = labSeq + 1
    pendingLab[labSeq] = { src = src, callback = callback, expire = GetGameTimer() + LAB_TIMEOUT_MS }
    TriggerClientEvent('claude_bridge:lab', src, labSeq, action, payload)
end

local function str(v, pattern, maxLen)
    if type(v) ~= 'string' or #v == 0 or #v > maxLen or not v:match(pattern) then return nil end
    return v
end

local function numIn(v, lo, hi)
    v = tonumber(v)
    if not v or v ~= v or v < lo or v > hi then return nil end
    return v
end

local function bonesList(v)
    local out = {}
    if type(v) ~= 'table' then return out end
    for i = 1, math.min(#v, 24) do
        local b = str(v[i], '^[%w_]+$', 40)
        if b then out[#out + 1] = b end
    end
    return out
end

local LAB_VIEWS = { front = true, back = true, left = true, right = true, front_left = true, front_right = true, top = true, off = true }
local LAB_TARGETS = { body = true, head = true, chest = true, hand_r = true, hand_l = true, prop = true }

-- Returns action, payload or nil, error message.
local function labPayload(data)
    local action = tostring(data.action or '')
    if action == 'play' then
        local dict = str(data.dict, '^[%w_@%-%.]+$', 128)
        local clip = str(data.clip, '^[%w_@%-%.%^]+$', 128)
        if not dict or not clip then return nil, 'dict and clip are required (letters, digits, _ @ - . ^)' end
        local flag = math.floor(numIn(data.flag or 1, 0, 2147483647) or -1)
        if flag < 0 then return nil, 'invalid flag' end
        local phase = data.phase ~= nil and numIn(data.phase, 0, 1) or nil
        if data.phase ~= nil and not phase then return nil, 'phase must be between 0 and 1' end
        local rate = data.rate ~= nil and numIn(data.rate, 0.05, 4) or nil
        return action, { dict = dict, clip = clip, flag = flag, phase = phase, rate = rate }
    elseif action == 'freeze' then
        if data.phase == nil then return action, {} end
        local phase = numIn(data.phase, 0, 1)
        if not phase then return nil, 'phase must be between 0 and 1' end
        return action, { phase = phase }
    elseif action == 'stop' or action == 'prop_clear' or action == 'reset' then
        return action, {}
    elseif action == 'prop' or action == 'prop_remove' then
        local slot = str(data.slot or 'main', '^[%w_]+$', 16)
        if not slot then return nil, 'invalid slot name' end
        if action == 'prop_remove' then return action, { slot = slot } end
        local asNumber = tonumber(data.model)
        local model = (asNumber and math.tointeger(asNumber)) or str(data.model, '^[%w_]+$', 64)
        if not model then return nil, 'model is required (name or hash)' end
        local bone = str(data.bone or 'PH_R_Hand', '^[%w_]+$', 40)
        if not bone then return nil, 'invalid bone name' end
        local offset = {}
        local src = type(data.offset) == 'table' and data.offset or {}
        for i = 1, 6 do
            offset[i] = numIn(src[i] or 0, i <= 3 and -3 or -720, i <= 3 and 3 or 720)
            if not offset[i] then return nil, 'offset: 6 numbers, position within 3 m, rotation within 720 degrees' end
        end
        return action, { slot = slot, model = model, bone = bone, offset = offset, bones = bonesList(data.bones) }
    elseif action == 'sample' then
        local phases = {}
        if type(data.phases) == 'table' then
            for i = 1, math.min(#data.phases, 12) do
                local ph = numIn(data.phases[i], 0, 1)
                if not ph then return nil, 'phases must be between 0 and 1' end
                phases[#phases + 1] = ph
            end
        end
        return action, { phases = phases, bones = bonesList(data.bones) }
    elseif action == 'camera' then
        local view = tostring(data.view or 'front')
        if not LAB_VIEWS[view] then return nil, 'invalid view' end
        local target = tostring(data.target or 'body')
        if not LAB_TARGETS[target] then return nil, 'invalid target' end
        return action, {
            view = view, target = target,
            distance = numIn(data.distance or 1.6, 0.2, 10) or 1.6,
            height = numIn(data.height or 0.0, -3, 3) or 0.0,
            fov = numIn(data.fov or 45, 10, 100) or 45,
        }
    end
    return nil, 'unknown lab action (play, freeze, stop, prop, prop_remove, prop_clear, sample, camera, reset)'
end

local function routeLab(res, body)
    if GetConvar('claude_bridge_lab', '1') ~= '1' then
        return reply(res, 403, { error = 'anim lab disabled (convar claude_bridge_lab 0)' })
    end
    local ok, data = pcall(json.decode, body or '')
    if not ok or type(data) ~= 'table' then return reply(res, 400, { error = 'Invalid JSON' }) end

    local players = GetPlayers()
    local target
    if data.player ~= nil then
        target = tonumber(data.player)
        if not target or not GetPlayerName(target) then
            return reply(res, 404, { error = ('Player not connected: %s'):format(tostring(data.player)) })
        end
    elseif #players == 1 then
        target = tonumber(players[1])
    elseif #players == 0 then
        return reply(res, 503, { error = 'No player connected to the game' })
    else
        return reply(res, 400, { error = 'Several players connected: give player (server id)' })
    end

    local action, payload = labPayload(data)
    if not action then return reply(res, 400, { error = payload }) end
    askOne(target, action, payload, function(result)
        if not result then
            return reply(res, 504, { error = 'The game client did not answer in time' })
        end
        if result.error then return reply(res, 422, { error = tostring(result.error) }) end
        result.player = GetPlayerName(target)
        reply(res, 200, result)
    end)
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
    elseif req.method == 'GET' and path == '/context' then
        return reply(res, 200, routeContextList())
    elseif req.method == 'POST' and path == '/context' then
        req.setDataHandler(function(body) routeContextWrite(res, body) end)
        return
    elseif req.method == 'GET' and path == '/world' then
        return routeWorldGet(res)
    elseif req.method == 'POST' and path == '/world' then
        req.setDataHandler(function(body) routeWorldSet(res, body) end)
        return
    elseif req.method == 'POST' and path == '/lab' then
        req.setDataHandler(function(body) routeLab(res, body) end)
        return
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
