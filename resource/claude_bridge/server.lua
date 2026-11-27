-- claude_bridge : pont HTTP local pour le serveur MCP redm-local.
--
-- Sécurité :
--   * n'accepte que les requêtes venant de la machine elle-même (127.0.0.1 / ::1),
--     car le port HTTP du serveur est ouvert sur internet ;
--   * exige le jeton secret de la convar `claude_bridge_token` (posée avec `set`,
--     donc jamais envoyée aux clients) ; sans jeton, tout est refusé ;
--   * n'exécute qu'une liste fermée de commandes : ensure / restart / start / stop
--     sur une resource, et refresh.
--
-- Points d'accès : http://127.0.0.1:<port>/claude_bridge/<route>
--   GET  /status                      -> serveur, joueurs, état des resources
--   GET  /logs?since=<seq>&max=<n>    -> lignes de console capturées
--   POST /command  {"action","resource"}

local RESOURCE = GetCurrentResourceName()
local MAX_LINES = 4000

-- ---------- Capture de la console ----------

local lines = {}      -- tampon circulaire { seq, time, channel, text }
local seq = 0

local function clean(text)
    text = text:gsub('\27%[[%d;]*m', '')   -- codes couleur ANSI
    text = text:gsub('%^%d', '')           -- codes couleur Cfx (^1, ^7...)
    return text
end

-- Attention : ne jamais print() ici (boucle infinie).
RegisterConsoleListener(function(channel, message)
    if not message or message == '' then return end
    for line in tostring(message):gmatch('[^\r\n]+') do
        line = clean(line)
        if line:match('%S') then
            seq = seq + 1
            lines[#lines + 1] = { seq = seq, time = os.time(), channel = channel or '', text = line }
            if #lines > MAX_LINES then table.remove(lines, 1) end
        end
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

local function isLocal(address)
    if type(address) ~= 'string' then return false end
    return address:match('^127%.0%.0%.1') ~= nil
        or address:match('^%[?::1%]?') ~= nil
        or address:match('^%[?::ffff:127%.0%.0%.1') ~= nil
end

local function header(req, name)
    for k, v in pairs(req.headers or {}) do
        if k:lower() == name then return v end
    end
end

local function reply(res, code, payload)
    res.writeHead(code, { ['Content-Type'] = 'application/json; charset=utf-8' })
    res.send(json.encode(payload))
end

-- ---------- Routes ----------

local function routeStatus()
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
    local since = tonumber(query.since) or 0
    local max = math.min(tonumber(query.max) or 200, 1000)
    local out = {}
    for i = #lines, 1, -1 do               -- on part de la fin pour garder les plus récentes
        local l = lines[i]
        if l.seq <= since then break end
        table.insert(out, 1, l)
        if #out >= max then break end
    end
    return { lines = out, logSeq = seq, oldestSeq = lines[1] and lines[1].seq or 0 }
end

local ACTIONS = { ensure = true, restart = true, start = true, stop = true, refresh = true }

local function routeCommand(body)
    local ok, data = pcall(json.decode, body or '')
    if not ok or type(data) ~= 'table' then return 400, { error = 'JSON invalide' } end

    local action = tostring(data.action or '')
    if not ACTIONS[action] then
        return 400, { error = 'Action refusée. Autorisées : ensure, restart, start, stop, refresh' }
    end

    local before = seq
    if action == 'refresh' then
        ExecuteCommand('refresh')
        return 200, { ok = true, ran = 'refresh', logSeq = before }
    end

    local resource = tostring(data.resource or '')
    if not resource:match('^[%w_%-%.]+$') then
        return 400, { error = 'Nom de resource invalide' }
    end
    if resource == RESOURCE and action == 'stop' then
        return 400, { error = 'claude_bridge ne peut pas s\'arrêter lui-même' }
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
    if header(req, 'authorization') ~= ('Bearer ' .. token) then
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
