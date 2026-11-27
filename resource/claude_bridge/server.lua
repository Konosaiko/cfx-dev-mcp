-- claude_bridge : pont HTTP local pour le serveur MCP redm-dev-mcp.
--
-- Sécurité :
--   * n'accepte que les requêtes venant de la machine elle-même (127.0.0.0/8, ::1),
--     car le port HTTP du serveur est en général ouvert sur internet.
--     Attention : derrière un proxy inverse installé sur la même machine, toutes les
--     requêtes paraissent locales ; le jeton reste alors la seule protection ;
--   * exige le jeton secret de la convar `claude_bridge_token` (posée avec `set`,
--     donc jamais envoyée aux clients) ; sans jeton, tout est refusé ;
--   * n'exécute qu'une liste fermée de commandes : ensure / restart / start / stop
--     sur une resource (jamais sur claude_bridge lui-même), et refresh.
--
-- Points d'accès : http://127.0.0.1:<port>/claude_bridge/<route>
--   GET  /status                      -> serveur, joueurs, état des resources
--   GET  /logs?max=<n>                -> les n dernières lignes de console
--   GET  /logs?since=<seq>&max=<n>    -> les lignes après <seq>, dans l'ordre (more = il en reste)
--   POST /command  {"action","resource"}
-- Chaque réponse porte bootId : s'il change, la resource a redémarré et la numérotation repart de 1.

local RESOURCE = GetCurrentResourceName()
local MAX_LINES = 4000
local MAX_PENDING = 8192
local BOOT_ID = ('%d-%d'):format(os.time(), math.random(100000, 999999))

-- ---------- Capture de la console (tampon circulaire) ----------

local ring = {}       -- ring[((seq - 1) % MAX_LINES) + 1] = { seq, time, channel, text }
local seq = 0
local pending = {}    -- morceau de ligne pas encore terminé, par canal
local pendingAt = {}  -- moment (ms) du dernier ajout à ce morceau

local function clean(text)
    text = text:gsub('\27%[[%d;]*m', '')   -- codes couleur ANSI
    text = text:gsub('%^%d', '')           -- codes couleur Cfx (^1, ^7...)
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

-- Les messages arrivent parfois en plusieurs morceaux (couleurs, print à plusieurs
-- arguments) : on recolle jusqu'au retour à la ligne.
-- Attention : ne jamais print() ici (boucle infinie).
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

-- Un morceau sans retour à la ligne finit quand même par apparaître.
CreateThread(function()
    while true do
        Wait(500)
        flushPending(500)
    end
end)

-- ---------- Outils ----------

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

-- comparaison sans arrêt anticipé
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
        code, body = 500, json.encode({ error = 'Encodage JSON impossible', bootId = BOOT_ID })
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
        -- suite d'une lecture : dans l'ordre, à partir de since + 1
        first = math.max(math.floor(since) + 1, oldest)
        last = math.min(seq, first + max - 1)
    else
        -- dernières lignes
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
    if not ok or type(data) ~= 'table' then return 400, { error = 'JSON invalide' } end

    local action = tostring(data.action or '')
    if not ACTIONS[action] then
        return 400, { error = 'Action refusée. Autorisées : ensure, restart, start, stop, refresh' }
    end

    flushPending()
    local before = seq
    if action == 'refresh' then
        ExecuteCommand('refresh')
        return 200, { ok = true, ran = 'refresh', logSeq = before }
    end

    local resource = tostring(data.resource or '')
    if not resource:match('^[%w_%-%.]+$') then
        return 400, { error = 'Nom de resource invalide' }
    end
    -- Agir sur soi-même depuis sa propre requête HTTP fait planter FXServer (SIGSEGV :
    -- la réponse appartient à l'instance qu'on vient d'arrêter). À faire depuis la console.
    if resource == RESOURCE then
        return 400, { error = 'claude_bridge ne peut pas agir sur lui-même : le redémarrer depuis la console txAdmin' }
    end
    if GetResourceState(resource) == 'missing' then
        return 404, { error = ('Resource introuvable : %s (faire refresh si elle vient d\'être créée)'):format(resource) }
    end

    ExecuteCommand(('%s %s'):format(action, resource))
    return 200, { ok = true, ran = action .. ' ' .. resource, logSeq = before }
end

-- ---------- Serveur HTTP ----------

SetHttpHandler(function(req, res)
    if not isLocal(req.address) then
        return reply(res, 403, { error = 'Accès local uniquement' })
    end

    local token = GetConvar('claude_bridge_token', '')
    if token == '' then
        return reply(res, 503, { error = 'claude_bridge_token non défini dans server.cfg' })
    end
    if not sameString(header(req, 'authorization'), 'Bearer ' .. token) then
        return reply(res, 401, { error = 'Jeton invalide' })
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

    reply(res, 404, { error = 'Route inconnue' })
end)

print(('[claude_bridge] prêt sur /%s (accès local + jeton)'):format(RESOURCE))
