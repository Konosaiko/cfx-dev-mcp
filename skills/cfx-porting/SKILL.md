---
name: cfx-porting
description: Port a script (Cfx resource) between RedM and FiveM, in either direction. Use when the user asks to port, convert, adapt or migrate a RedM / RDR3 / VORP resource to FiveM / GTA V (ESX, QBCore, ox), or a FiveM resource to RedM, or asks what it would take to do so. Works best with the redm-dev-mcp tools (natives of both games, server console, client log).
---

# Porting a resource between RedM and FiveM

RedM and FiveM run on the same platform (Cfx.re: FXServer, Lua 5.4, the same events, exports, statebags and NUI). What changes is the **game** (RDR3 vs GTA V natives, models, coordinates, controls) and usually the **framework** (VORP / RSG on RedM, ESX / QBCore / ox or a custom core on FiveM). A port is mostly: keep the platform code, map every game native and every framework call, and redesign what has no equivalent.

**Never guess a native name or signature.** Names that look identical often differ in parameters (see the table below). Check every native with the tools before writing it.

## Tools

When the `redm-dev-mcp` tools are available (named `search_natives`, `get_native`, `server_command`, … possibly with a prefix):

- `get_native` / `search_natives` take `game: "rdr3"` or `game: "gta5"`. Use them on **both** games for each native you port.
- `get_native` finds old names still accepted by the game (e.g. `PromptRegisterBegin` → `_UI_PROMPT_REGISTER_BEGIN`) and hashes from `Citizen.InvokeNative(0x…)`.
- On the target server: `server_command` (`refresh`, then `ensure <resource>`), then read the console it returns. After the user tests in game: `client_logs` with `only_errors`.

Without these tools, say that natives could not be verified, and list every native you used so the user can check them.

## Method

### 1. Inventory the source resource

Read the whole resource before changing anything, and list:

- `fxmanifest.lua`: `game` / `games`, `rdr3_warning`, `lua54`, scripts, `ui_page`, `files`, dependencies.
- Every **game native** call, including `Citizen.InvokeNative(0x…)` with a raw hash (resolve each hash with `get_native`).
- Every **framework** call: core object, player / character, money, items, jobs, notifications, menus, callbacks.
- Every **platform** call (portable as is, see below).
- **Data**: coordinates, model names and hashes, weapon hashes, control hashes, animation dictionaries, interiors / IPLs, sounds, blip sprites. None of these carry over.
- NUI (`html/`, `ui/`), SQL files, config.

### 2. Sort each call into one of four kinds

| Kind | Examples | What to do |
|---|---|---|
| Platform (Cfx) | `RegisterNetEvent`, `TriggerServerEvent`, `TriggerClientEvent`, `AddEventHandler`, `exports(...)`, `RegisterCommand`, `GetPlayers`, `GetPlayerName`, statebags (`Entity(x).state`, `LocalPlayer.state`), `SetHttpHandler`, `PerformHttpRequest`, `GetResourceState`, `json`, `Citizen.Wait` / `CreateThread` | Keep. Check that it exists for the target game with `get_native` (namespace `CFX`): a few Cfx natives are flagged for one game only. |
| Game native | blips, peds, vehicles / horses, controls, prompts, HUD text, cameras, tasks, animations | Map one by one (step 3). |
| Framework | VORP `getUser`, `addItem`, ESX `xPlayer`, ox_inventory, ox_lib | Map (step 4). |
| Data | coords, models, hashes, sprites | Replace with target-game values, or move them into `config.lua` and leave them for the user to fill in. |

### 3. Map each game native

For each one:

1. `get_native` in the **source** game: read what it does and its parameters.
2. `get_native` with the same name in the **target** game. If it exists, **compare the signatures**: same name does not mean same parameters.
3. If not found: `search_natives` in the target game with the key words of the description (e.g. "blip coord", "control pressed").
4. Write down the pair, with both hashes, in the porting report. If there is no equivalent, say so and propose a redesign; do not invent one.

Verified differences (checked in both native databases):

| What | RedM (RDR3) | FiveM (GTA V) |
|---|---|---|
| Blip at coordinates | `BLIP_ADD_FOR_COORDS(Hash blipHash, x, y, z)`: takes a blip style hash first | `ADD_BLIP_FOR_COORD(x, y, z)` |
| Blip icon | `SET_BLIP_SPRITE(blip, Hash hash, BOOL p2)`: sprite is a **hash** | `SET_BLIP_SPRITE(blip, int spriteId)`: sprite is a **number** |
| Blip name | `_SET_BLIP_NAME(blip, name)` (hash `0x9CB1A1623062F402`, often called through `InvokeNative`) | `BEGIN_TEXT_COMMAND_SET_BLIP_NAME("STRING")` + add text component + `END_TEXT_COMMAND_SET_BLIP_NAME(blip)` |
| Key press | `IS_CONTROL_JUST_PRESSED(int control, Hash action)`: control is a **hash** (e.g. `0x760A9C6F`) | `IS_CONTROL_JUST_PRESSED(int control, int action)`: control is an **index** (e.g. `38` for E) |
| Interaction prompt | `_UI_PROMPT_*` natives (`UiPromptRegisterBegin`, old name `PromptRegisterBegin`) | No prompt system: use a help text, `lib.showTextUI`, or a target resource (ox_target) |
| Ped config flag | `SET_PED_CONFIG_FLAG(ped, flagId, value)` | Same signature, but **flag ids differ** between games |
| Entity coordinates | `GET_ENTITY_COORDS(entity, alive, realCoords)` | `GET_ENTITY_COORDS(entity, alive)`; a Cfx server-side `GET_ENTITY_COORDS(entity)` exists in both |

Things with no direct equivalent, to redesign rather than map:

- **RDR3 only**: horses (mount, stamina, saddlebags), attribute cores (`_GET_ATTRIBUTE_CORE_VALUE` / `_SET_ATTRIBUTE_CORE_VALUE`: health / stamina / dead eye), prompts, the satchel / catalogue UI, honor, animal skinning.
- **GTA V only**: most vehicle natives (handling, mods, fuel, plates), phones, GTA HUD components, weapon components and tints.

### 4. Map the framework

Only the frameworks below were checked against real source code. For any other one (ESX, QBCore, RSG…), **read its source** in the server's `resources` folder before mapping, and record the exact export names and parameters.

**VORP (RedM)**, server side, read from `vorp_core` and `vorp_inventory`:

| Need | VORP |
|---|---|
| Core object | `local Core = exports.vorp_core:GetCore()` |
| Current character | `local Character = Core.getUser(source).getUsedCharacter` |
| Identity / job | `Character.charIdentifier`, `Character.firstname`, `Character.lastname`, `Character.job`, `Character.jobgrade` |
| Money | `Character.money`, `Character.gold`; `Character.addCurrency(currency, amount)` / `removeCurrency(currency, amount)` with currency `0` = money, `1` = gold, `2` = rol |
| Notification | `Core.NotifyRightTip(source, text, durationMs)` |
| Add / remove item | `exports.vorp_inventory:addItem(source, name, amount, metadata, cb)` / `subItem(source, name, amount, metadata, cb)` |
| Count / capacity | `exports.vorp_inventory:getItemCount(source, cb, item, metadata)`, `canCarryItem(source, item, amount, cb)` |
| Item exists | `exports.vorp_inventory:getItemDB(name)` |
| Usable item | `exports.vorp_inventory:registerUsableItem(name, function(data) ... end)` |
| Character loaded (client) | event `vorp:SelectedCharacter` |

**ox (FiveM)**, read from `ox_inventory` and `ox_lib`:

| Need | ox |
|---|---|
| Add / remove item (server) | `exports.ox_inventory:AddItem(inv, item, count, metadata, slot, cb)` / `RemoveItem(inv, item, count, metadata, slot)`; `inv` is the player's `source` for a player inventory |
| Count (server) | `exports.ox_inventory:Search(inv, 'count', item, metadata)`; client: `exports.ox_inventory:GetItemCount(item, metadata)` |
| Capacity | `exports.ox_inventory:CanCarryItem(inv, item, count, metadata)` |
| Item exists | `exports.ox_inventory:Items(name)` (item data, or nil) |
| Usable item | in the item definition (ox_inventory `data/items.lua`): `server = { export = 'my_resource.myExport' }`, then `exports('myExport', function(event, item, inventory, slot) ... end)` and act when `event == 'usingItem'` (check the ox_inventory version on disk for the other events) |
| Notification | client `lib.notify({ title, description, type })`; server `lib.notify(source, { ... })` |
| Server callbacks | `lib.callback.register(name, fn)` / `lib.callback.await(name, ...)` |
| Menus / input / text UI | `lib.registerContext` + `lib.showContext`, `lib.inputDialog`, `lib.showTextUI` / `lib.hideTextUI` |

ox has **no player, job or money system**: those come from the server's own core (ESX, QBCore, or a custom one such as `rr_core` / `rr_economy`). Find the project's exports (`grep -rn "exports('" resources/`) and use them. Do not assume ESX.

Callback semantics differ: VORP inventory functions often take a callback `cb`, ox returns values directly. Rewrite the calling code instead of wrapping one in the other.

**Player identity changes type.** VORP code keys data by `Character.charIdentifier` (a number); the target may use a license string (`license:…`), a citizen id, or something else. Follow every place the id goes:
- SQL columns (`INT` → `VARCHAR`), indexes and joins;
- `tonumber(id)` calls, and string patterns that parse ids back out of keys (e.g. `'^(.-)|(%d+)$'` no longer matches a license);
- whether the id is per **character** or per **account**: a license is per account, so a per-character cooldown becomes per-account unless the core exposes a character id.

### 5. Respect the target project

Before writing the ported resource, read the target project's rules (`CLAUDE.md`, README, existing resources): naming prefix, branch and PR workflow, where config goes, which libraries are allowed. A port lives in the target project, so it follows the target project's conventions, not the source's.

### 6. Validate

1. On the target server: `server_command` with `refresh`, then `ensure <resource>`. Read the console the tool returns and fix every error. Check with `db_tables` / `db_query` that the tables the resource creates have the expected columns. A clean start only proves the code loads: exported functions that nothing calls yet are still untested.
2. Ask the user to test in game. Then read `client_logs` with `only_errors` (and `contains: "<resource>"`).
3. Anything that could not be run (client behaviour, NUI, a game feature you redesigned) is **unverified**. Say so explicitly.

## Porting report

Give the user, at the end:

- **Native mapping**: source native → target native (or "no equivalent: redesigned as …"), with hashes.
- **Framework mapping**: each source call → target call.
- **Data to replace**: coordinates, models, sprites, controls left in `config.lua` with placeholder values.
- **Redesigned features**, and why.
- **Verification**: what was checked on the server console, what was tested in game, and what is still unverified.
