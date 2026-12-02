-- claude_bridge client: player context for dev loops (RedM and FiveM).
--
-- Keeps a rolling snapshot of the local player (position, heading, health,
-- current weapon and ammo) and re-applies it after a resource restart, so a
-- dev iteration does not send the tester back to the spawn. Named checkpoints
-- (also clock and weather) are stored by the server side and can be loaded
-- later, in game (/cps, /cpl) or from the MCP tools (game_context, game_world).
--
-- Everything only touches the local player ped of whoever is running the game.

local RESOURCE = GetCurrentResourceName()

-- GET_CURRENT_GAME_NAME is a Cfx native; on older servers it may be missing.
local GAME = 'fivem'
pcall(function() GAME = tostring(GetCurrentGameName() or 'fivem'):lower() end)
local IS_RDR3 = GAME:find('rdr') ~= nil

-- Weather names used to give a hash a readable name (best effort).
local WEATHER_NAMES = IS_RDR3 and {
    'BLIZZARD', 'CLOUDS', 'DRIZZLE', 'FOG', 'GOLDENHOUR', 'HAIL', 'HIGHPRESSURE',
    'HURRICANE', 'MISTY', 'OVERCAST', 'RAIN', 'SHOWER', 'SLEET', 'SNOW', 'SUNNY',
    'THUNDER', 'WHITEOUT',
} or {
    'EXTRASUNNY', 'CLEAR', 'NEUTRAL', 'SMOG', 'FOGGY', 'OVERCAST', 'CLOUDS',
    'CLEARING', 'RAIN', 'THUNDER', 'SNOW', 'SNOWLIGHT', 'BLIZZARD', 'XMAS',
    'HALLOWEEN',
}

local ROLLING = nil      -- last ped snapshot, refreshed every few seconds
local SPAWNED = false

local function say(message)
    print(('[claude_bridge] %s'):format(message))
end

-- ---------- Snapshots ----------

-- Entity carrying the position: the mount or vehicle, when the player is on one.
local function rideEntity(ped)
    local ok, entity = pcall(function()
        if IS_RDR3 then
            if IsPedOnMount(ped) then return GetMount(ped) end
        elseif IsPedInAnyVehicle(ped, false) then
            return GetVehiclePedIsIn(ped, false)
        end
        return 0
    end)
    if ok and entity and entity ~= 0 then return entity end
    return nil
end

local function currentWeatherName()
    -- GET_CURR_WEATHER_STATE(ped, Hash* w1, Hash* w2, float* percent): pointer
    -- parameters come back as extra return values in Cfx Lua.
    local ok, w1 = pcall(GetCurrWeatherState)
    if not ok or not w1 then return nil end
    for _, name in ipairs(WEATHER_NAMES) do
        if GetHashKey(name) == w1 then return name end
    end
    return w1 -- unknown weather: keep the raw hash (number)
end

local function worldSnapshot()
    local ok, w = pcall(function()
        return { hours = GetClockHours(), minutes = GetClockMinutes(), weather = currentWeatherName() }
    end)
    return ok and w or nil
end

local function pedSnapshot()
    local ped = PlayerPedId()
    if not ped or ped == 0 or not SPAWNED then return nil end

    local coords = GetEntityCoords(ped)
    local snap = {
        x = coords.x + 0.0,
        y = coords.y + 0.0,
        z = coords.z + 0.0,
        heading = GetEntityHeading(ped) + 0.0,
        health = GetEntityHealth(ped),
    }

    local ride = rideEntity(ped)
    if ride then
        local rc = GetEntityCoords(ride)
        snap.ride = { x = rc.x + 0.0, y = rc.y + 0.0, z = rc.z + 0.0, heading = GetEntityHeading(ride) + 0.0 }
    end

    -- Current weapon: pcall everywhere, a native that does not exist on one
    -- game or an odd state must never break the client script.
    pcall(function()
        local ok, wHash = GetCurrentPedWeapon(ped, false, 0, false)
        if not ok or not wHash or wHash == 0 then
            ok, wHash = pcall(GetSelectedPedWeapon, ped)
        end
        if ok and wHash and wHash ~= 0 then
            snap.weapon = wHash
            snap.ammo = GetAmmoInPedWeapon(ped, wHash)
            local okClip, clip = GetAmmoInClip(ped, wHash)
            if okClip and clip then snap.clip = clip end
        end
    end)

    return snap
end

-- ---------- Applying a snapshot ----------

local function applyWorld(world)
    if type(world) ~= 'table' then return end
    pcall(function()
        if world.hours then
            SetClockTime(math.floor(world.hours) % 24, math.floor(world.minutes or 0) % 60, 0)
        end
    end)
    local weather = world.weather
    if type(weather) == 'string' and weather ~= '' then
        pcall(function()
            if IS_RDR3 then
                SetWeatherType(GetHashKey(weather), true, true, true, 0.0, true)
            else
                SetWeatherTypeNowPersist(weather)
            end
        end)
    elseif type(weather) == 'number' and weather ~= 0 then
        -- unknown weather kept as a raw hash
        pcall(function()
            if IS_RDR3 then
                SetCurrWeatherState(weather, weather, 0.0, true)
            else
                SetCurrWeatherState(weather, weather, 0.0)
            end
        end)
    end
end

local function applyPedSnapshot(snap, opts)
    if type(snap) ~= 'table' or not snap.x then return false end
    opts = opts or {}
    local ped = PlayerPedId()
    if not ped or ped == 0 or not SPAWNED then return false end

    local target = ped
    if snap.ride then
        -- still on a mount/vehicle: move the ride, not the ped standing in it
        local ride = rideEntity(ped)
        if ride then target = ride end
    end

    if not opts.skipTeleport then
        SetEntityCoords(target, snap.x, snap.y, snap.z, false, false, false, false)
        if snap.ride then
            SetEntityHeading(target, snap.ride.heading or 0.0)
        else
            SetEntityHeading(target, snap.heading or 0.0)
        end
    end

    if target == ped and snap.health and snap.health > 0 then
        -- do not un-kill a dead player on auto-restore
        if not opts.auto or GetEntityHealth(ped) > 0 then
            pcall(function()
                if IS_RDR3 then
                    SetEntityHealth(ped, snap.health, 0)
                else
                    SetEntityHealth(ped, snap.health)
                end
            end)
        end
    end

    local weapon = snap.weapon
    if weapon and weapon ~= 0 then
        pcall(function()
            SetPedAmmo(ped, weapon, snap.ammo or 0)
            if snap.clip and snap.clip > 0 then
                SetAmmoInClip(ped, weapon, snap.clip)
            end
            SetCurrentPedWeapon(ped, weapon, true, 0, false, false)
        end)
    end
    return true
end

-- ---------- Rolling snapshot + auto-restore on resource restart ----------

CreateThread(function()
    while true do
        Wait(5000)
        local snap = pedSnapshot()
        if snap then ROLLING = snap end
    end
end)

RegisterNetEvent('claude_bridge:autoRestore', function()
    if not ROLLING then return end
    SetTimeout(1500, function()
        if applyPedSnapshot(ROLLING, { auto = true }) then
            say('context restored after a resource restart (position, health, weapon).')
        end
    end)
end)

-- ---------- Requests from the server (MCP tools, /context, /world) ----------

RegisterNetEvent('claude_bridge:ctx', function(id, action, payload)
    if action == 'get' then
        local data = { name = GetPlayerName(PlayerId()), ped = pedSnapshot(), world = worldSnapshot() }
        TriggerServerEvent('claude_bridge:ctxResult', id, data)
    elseif action == 'restore' then
        local ok = applyPedSnapshot(payload and payload.ped or nil)
        if payload and payload.world then applyWorld(payload.world) end
        TriggerServerEvent('claude_bridge:ctxResult', id, {
            ok = ok,
            name = GetPlayerName(PlayerId()),
            world = worldSnapshot(),
        })
    elseif action == 'world' then
        applyWorld(payload or {})
        TriggerServerEvent('claude_bridge:ctxResult', id, { ok = true, world = worldSnapshot() })
    end
end)

-- ---------- In-game commands (quick loop without the MCP) ----------

local function chatMessage(text)
    pcall(function()
        TriggerEvent('chat:addMessage', { args = { '^5[claude_bridge]^7', text } })
    end)
end

RegisterCommand('cps', function(_, args)
    TriggerServerEvent('claude_bridge:cpSave', tostring(args[1] or 'auto'))
end, false)

RegisterCommand('cpl', function(_, args)
    TriggerServerEvent('claude_bridge:cpLoad', tostring(args[1] or 'auto'))
end, false)

RegisterCommand('cplist', function()
    TriggerServerEvent('claude_bridge:cpList')
end, false)

RegisterCommand('cpdel', function(_, args)
    TriggerServerEvent('claude_bridge:cpDelete', tostring(args[1] or ''))
end, false)

-- Remappable (Settings > Key Bindings > FiveM/RedM).
RegisterKeyMapping('cps', 'claude_bridge: save context checkpoint', 'keyboard', 'F5')
RegisterKeyMapping('cpl', 'claude_bridge: load context checkpoint', 'keyboard', 'F6')

RegisterNetEvent('claude_bridge:say', function(text)
    if type(text) == 'string' and #text > 0 and #text < 400 then
        say(text)
        chatMessage(text)
    end
end)

-- ---------- Anim lab (MCP tools anim_play / anim_prop / anim_probe / anim_camera) ----------
--
-- Plays an animation on the local player ped, freezes it at a phase, attaches
-- props (LOCAL objects, never networked) and returns raw transforms: the MCP
-- server does the maths (offsets, distances), so this side stays small.
-- RedM only: the attach / anim natives differ on FiveM.

local LAB = { anim = nil, props = {}, refs = {}, cam = nil }
local LAB_REF_MODEL = 'p_pencil01x'

local function labLoadModel(hash)
    if not IsModelValid(hash) then return false end
    RequestModel(hash)
    local deadline = GetGameTimer() + 4000
    while not HasModelLoaded(hash) do
        if GetGameTimer() > deadline then return false end
        Wait(10)
    end
    return true
end

local function labLoadDict(dict)
    if not DoesAnimDictExist(dict) then return false end
    RequestAnimDict(dict)
    local deadline = GetGameTimer() + 4000
    while not HasAnimDictLoaded(dict) do
        if GetGameTimer() > deadline then return false end
        Wait(10)
    end
    return true
end

local function v3(v) return { v.x + 0.0, v.y + 0.0, v.z + 0.0 } end

-- r = model X (right), f = model Y (forward), u = model Z (up).
-- On RDR3, GET_ENTITY_MATRIX returns forward FIRST, then right (checked in game:
-- the feet come out on the 2nd vector), whatever its documentation says.
local function matrixOf(entity)
    local first, second, u, p = GetEntityMatrix(entity)
    local f, r = first, second
    if not IS_RDR3 then r, f = first, second end
    return { r = v3(r), f = v3(f), u = v3(u), p = v3(p) }
end

local function labDelete(obj)
    if obj and DoesEntityExist(obj) then
        if IsEntityAttached(obj) then DetachEntity(obj, true, true) end
        SetEntityAsMissionEntity(obj, true, true)
        DeleteObject(obj)
        if DoesEntityExist(obj) then DeleteEntity(obj) end
    end
end

local function labHidden(hash, at)
    local obj = CreateObject(hash, at.x, at.y, at.z, false, false, false, false, true)
    SetEntityCollision(obj, false, false)
    return obj
end

-- Same call as a typical emote script (k_emotes placeProp): rotation order 2, fixed rotation.
local function labAttach(obj, ped, boneIdx, o)
    if IsEntityAttached(obj) then DetachEntity(obj, true, true) end
    AttachEntityToEntity(obj, ped, boneIdx, o[1] + 0.0, o[2] + 0.0, o[3] + 0.0, o[4] + 0.0, o[5] + 0.0, o[6] + 0.0,
        false, false, false, true, 2, true, false, false)
end

-- No native reads a bone's orientation: an invisible object attached to the bone
-- with zero offsets materialises its frame (cached while the lab is in use).
local function boneFrame(ped, name)
    local idx = GetEntityBoneIndexByName(ped, name)
    if not idx or idx == -1 then return nil end
    local ref = LAB.refs[name]
    if not ref or not DoesEntityExist(ref) or GetEntityAttachedTo(ref) ~= ped then
        labDelete(ref)
        local hash = GetHashKey(LAB_REF_MODEL)
        if not labLoadModel(hash) then return nil end
        ref = labHidden(hash, GetEntityCoords(ped))
        SetEntityVisible(ref, false, false)
        labAttach(ref, ped, idx, { 0, 0, 0, 0, 0, 0 })
        LAB.refs[name] = ref
        Wait(0)
    end
    return matrixOf(ref)
end

local function animPhase(ped)
    local a = LAB.anim
    if not a then return nil end
    return Citizen.InvokeNative(0x627520389E288A73, ped, a.dict, a.clip, Citizen.ResultAsFloat())
end

local function animPlaying(ped)
    local a = LAB.anim
    return a ~= nil and IsEntityPlayingAnim(ped, a.dict, a.clip, 3)
end

-- phase (0..1) freezes the pose there; nil resumes normal speed.
local function freezeAt(ped, phase)
    local a = LAB.anim
    if not a or not animPlaying(ped) then return false end
    if phase then
        Citizen.InvokeNative(0x11CDABDC7783B2BC, ped, a.dict, a.clip, phase + 0.0)
        SetEntityAnimSpeed(ped, a.dict, a.clip, 0.0)
    else
        SetEntityAnimSpeed(ped, a.dict, a.clip, (a.rate or 1.0) + 0.0)
    end
    a.frozen = phase
    Wait(0)
    Wait(0)
    return true
end

local function snapshot(ped, bones)
    local out = { phase = animPhase(ped), ped = matrixOf(ped), bones = {}, props = {}, missingBones = {} }
    local wanted, seen = {}, {}
    for _, b in ipairs(bones or {}) do wanted[#wanted + 1] = b end
    for _, p in pairs(LAB.props) do wanted[#wanted + 1] = p.bone end
    for _, name in ipairs(wanted) do
        if not seen[name] then
            seen[name] = true
            local m = boneFrame(ped, name)
            if m then out.bones[name] = m else out.missingBones[#out.missingBones + 1] = name end
        end
    end
    for slot, p in pairs(LAB.props) do
        if DoesEntityExist(p.obj) then
            local mn, mx = GetModelDimensions(p.hash)
            out.props[slot] = {
                model = p.model, bone = p.bone, offset = p.offset,
                m = matrixOf(p.obj), min = v3(mn), max = v3(mx),
            }
        end
    end
    return out
end

local function camOff()
    if LAB.cam then
        RenderScriptCams(false, false, 0, true, true, 0)
        DestroyCam(LAB.cam, false)
        LAB.cam = nil
        DisplayHud(true)
        DisplayRadar(true)
    end
end

local function labReset()
    camOff()
    for _, p in pairs(LAB.props) do labDelete(p.obj) end
    for _, ref in pairs(LAB.refs) do labDelete(ref) end
    LAB.props, LAB.refs = {}, {}
    if LAB.anim then
        local ped = PlayerPedId()
        if animPlaying(ped) then ClearPedTasks(ped) end
        LAB.anim = nil
    end
end

-- Camera views, in the ped's frame: x = right, y = forward, z = up.
local VIEWS = {
    front = { 0, 1, 0 }, back = { 0, -1, 0 }, left = { -1, 0, 0 }, right = { 1, 0, 0 },
    front_left = { -0.7, 0.7, 0 }, front_right = { 0.7, 0.7, 0 }, top = { 0, 0.2, 1 },
}
local TARGET_BONES = { head = 'SKEL_Head', hand_r = 'SKEL_R_Hand', hand_l = 'SKEL_L_Hand', chest = 'SKEL_Spine3' }

local LAB_ACTIONS = {}

function LAB_ACTIONS.play(ped, p)
    if not labLoadDict(p.dict) then return { error = ('anim dict not found or not loading: %s'):format(p.dict) } end
    ClearPedTasksImmediately(ped)
    LAB.anim = { dict = p.dict, clip = p.clip, flag = p.flag, rate = p.rate }
    TaskPlayAnim(ped, p.dict, p.clip, 8.0, 8.0, -1, p.flag, 0.0, false, false, false)
    local deadline = GetGameTimer() + 1500
    while not animPlaying(ped) and GetGameTimer() < deadline do Wait(0) end
    if not animPlaying(ped) then
        LAB.anim = nil
        return { error = ('clip does not play: %s / %s (wrong clip name?)'):format(p.dict, p.clip) }
    end
    if p.rate then SetEntityAnimSpeed(ped, p.dict, p.clip, p.rate + 0.0) end
    if p.phase then freezeAt(ped, p.phase) end
    return { ok = true, duration = GetAnimDuration(p.dict, p.clip), phase = animPhase(ped), frozen = p.phase }
end

function LAB_ACTIONS.freeze(ped, p)
    if not freezeAt(ped, p.phase) then return { error = 'no lab animation playing (use anim_play first)' } end
    return { ok = true, phase = animPhase(ped), frozen = p.phase }
end

function LAB_ACTIONS.stop(ped)
    if animPlaying(ped) then ClearPedTasks(ped) end
    LAB.anim = nil
    return { ok = true }
end

function LAB_ACTIONS.prop(ped, p)
    local idx = GetEntityBoneIndexByName(ped, p.bone)
    if not idx or idx == -1 then return { error = ('bone not found on this ped: %s'):format(p.bone) } end
    local hash = type(p.model) == 'number' and p.model or GetHashKey(p.model)
    local cur = LAB.props[p.slot]
    if not cur or cur.hash ~= hash or not DoesEntityExist(cur.obj) then
        if cur then labDelete(cur.obj) end
        if not labLoadModel(hash) then return { error = ('model not found or not loading: %s'):format(tostring(p.model)) } end
        local obj = labHidden(hash, GetEntityCoords(ped))
        SetModelAsNoLongerNeeded(hash)
        cur = { obj = obj, hash = hash }
        LAB.props[p.slot] = cur
    end
    cur.model, cur.bone, cur.offset = p.model, p.bone, p.offset
    labAttach(cur.obj, ped, idx, p.offset)
    Wait(0)
    Wait(0)
    return { ok = true, sample = snapshot(ped, p.bones) }
end

function LAB_ACTIONS.prop_remove(ped, p)
    local cur = LAB.props[p.slot]
    if not cur then return { error = ('no prop in slot %s'):format(p.slot) } end
    labDelete(cur.obj)
    LAB.props[p.slot] = nil
    return { ok = true }
end

function LAB_ACTIONS.prop_clear()
    for _, cur in pairs(LAB.props) do labDelete(cur.obj) end
    LAB.props = {}
    return { ok = true }
end

-- Samples at the given phases (pose frozen at each), then puts the animation back
-- the way it was (frozen at the same phase, or running).
function LAB_ACTIONS.sample(ped, p)
    if not p.phases or #p.phases == 0 then return { ok = true, samples = { snapshot(ped, p.bones) } } end
    if not animPlaying(ped) then return { error = 'no lab animation playing (use anim_play first)' } end
    local before, wasFrozen = animPhase(ped), LAB.anim.frozen
    local samples = {}
    for _, phase in ipairs(p.phases) do
        freezeAt(ped, phase)
        samples[#samples + 1] = snapshot(ped, p.bones)
    end
    if wasFrozen then freezeAt(ped, wasFrozen) else freezeAt(ped, before); freezeAt(ped, nil) end
    return { ok = true, samples = samples }
end

function LAB_ACTIONS.camera(ped, p)
    if p.view == 'off' then
        camOff()
        return { ok = true, view = 'off' }
    end
    local m = matrixOf(ped)
    local target
    if p.target == 'prop' then
        local first = next(LAB.props) and LAB.props[next(LAB.props)]
        if not first or not DoesEntityExist(first.obj) then return { error = 'no lab prop to aim at' } end
        target = GetEntityCoords(first.obj)
    elseif TARGET_BONES[p.target] then
        local idx = GetEntityBoneIndexByName(ped, TARGET_BONES[p.target])
        target = GetWorldPositionOfEntityBone(ped, idx)
    else
        target = GetEntityCoords(ped)
    end
    local d = VIEWS[p.view] or VIEWS.front
    local function axis(i) return m.r[i] * d[1] + m.f[i] * d[2] + m.u[i] * d[3] end
    local len = math.sqrt(axis(1) ^ 2 + axis(2) ^ 2 + axis(3) ^ 2)
    local pos = vector3(
        target.x + axis(1) / len * p.distance,
        target.y + axis(2) / len * p.distance,
        target.z + axis(3) / len * p.distance + p.height)
    if not LAB.cam then
        LAB.cam = CreateCamWithParams('DEFAULT_SCRIPTED_CAMERA', pos.x, pos.y, pos.z, 0.0, 0.0, 0.0, p.fov + 0.0, false, 0)
    end
    SetCamCoord(LAB.cam, pos.x, pos.y, pos.z)
    PointCamAtCoord(LAB.cam, target.x, target.y, target.z)
    SetCamFov(LAB.cam, p.fov + 0.0)
    SetCamActive(LAB.cam, true)
    RenderScriptCams(true, false, 0, true, true, 0)
    DisplayHud(false)
    DisplayRadar(false)
    return { ok = true, view = p.view, target = p.target, camPos = v3(pos), aimAt = v3(target) }
end

function LAB_ACTIONS.reset()
    labReset()
    return { ok = true }
end

RegisterNetEvent('claude_bridge:lab', function(id, action, payload)
    CreateThread(function()
        local result
        if not IS_RDR3 then
            result = { error = 'the anim lab supports RedM only' }
        elseif not LAB_ACTIONS[action] then
            result = { error = 'unknown lab action: ' .. tostring(action) }
        else
            local ped = PlayerPedId()
            local ok, res = pcall(LAB_ACTIONS[action], ped, type(payload) == 'table' and payload or {})
            result = ok and res or { error = 'lab action failed: ' .. tostring(res) }
        end
        TriggerServerEvent('claude_bridge:labResult', id, result)
    end)
end)

AddEventHandler('onResourceStop', function(resource)
    if resource == RESOURCE then labReset() end
end)

-- SPAWNED only after the player ped really exists (also after a reconnect).
CreateThread(function()
    while true do
        Wait(1000)
        local ped = PlayerPedId()
        if ped ~= 0 then
            local coords = GetEntityCoords(ped)
            if coords.x ~= 0.0 or coords.y ~= 0.0 or coords.z ~= 0.0 then
                SPAWNED = true
                break
            end
        end
    end
    say(('context tracking ready (%s). /cps /cpl /cplist /cpdel, F5 = save, F6 = load.'):format(IS_RDR3 and 'rdr3' or 'fivem'))
end)
