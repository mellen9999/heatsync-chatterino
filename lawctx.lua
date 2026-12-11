-- the emote law, fed with what the plugin holds: your inventory, the room's set, the search catalog,
-- what you use, what you blocked, the season. law.lua decides; this only gathers. offer lists (tab,
-- `:`, /hsfind) and the picker (/hsemotes) read through here.
--
-- the room is the channel a command ran in; the completion event carries none, so tab and `:` are
-- roomless (the law's own box with no room): your set, then the catalog.
local law = require("law")
local lawdata = require("lawdata")
local seasons = require("seasons")
local mark = require("mark")
local inventory = require("inventory")
local store = require("store")
local recents = require("recents")
local room = require("room")
local net = require("net")

local M = {}
local EMPTY = {}

-- the civil month (1-12, utc) from the server-anchored wall clock: chatterino exposes no os.*, so
-- there is no calendar. nil until the plugin has seen one server timestamp.
function M.month()
    local ms = net.wall_ms()
    if not ms then return nil end
    local z = math.floor(ms / 86400000) + 719468
    local era = z // 146097
    local doe = z - era * 146097
    local yoe = (doe - doe // 1460 + doe // 36524 - doe // 146096) // 365
    local doy = doe - (365 * yoe + yoe // 4 - yoe // 100)
    local mp = (5 * doy + 2) // 153
    return mp < 10 and mp + 3 or mp - 9
end

-- the season the law leads with: "holiday emotes first" is on AND this month is a season's month
function M.season()
    if not store.holiday_enabled() then return nil end
    local m = M.month()
    return m and seasons.season_of(m) or nil
end

function M.own()
    return { inventory = lawdata.index(inventory.map), personal = EMPTY, native = EMPTY }
end

-- the room a command ran in (a twitch channel's own set), or nil
function M.room(channel)
    if type(channel) ~= "string" or channel == "" then return nil end
    local map = room.map(string.lower(channel))
    return { platform = "twitch", channel = string.lower(channel), loaded = map ~= nil, names = lawdata.index(map) }
end

-- a name you use: the server's count, plus a nudge for one you sent lately
local function usage_fn()
    local recent = {}
    for _, n in ipairs(recents.names()) do recent[n] = true end
    return function(name)
        return (inventory.usage[name] or 0) + (recent[name] and 1 or 0)
    end
end

local function blocked(_, e) return store.is_blocked(e.name, e.hash) end

-- search answers (seventv.matches rows, in the server's popularity order) as the law's catalog: more
-- carried first, which is the rank the law reads
function M.catalog(rows)
    local out, n = {}, #rows
    for i, r in ipairs(rows) do
        local prov = r.provider or "7tv"
        out[i] = { key = prov .. ":" .. r.name, name = r.name, provider = prov, id = r.name, pop = n - i + 1 }
    end
    return out
end

-- the law's ctx for an offer or the picker
function M.ctx(channel, catalog)
    return {
        room = M.room(channel), own = M.own(), globals = EMPTY, catalog = catalog,
        usage = usage_fn(), blocked = blocked, season = M.season(),
    }
end

-- a recents list as the law's keys
function M.recent_keys()
    local keys = {}
    for _, n in ipairs(recents.names()) do
        local rec = inventory.resolve(n)
        if rec then keys[#keys + 1] = "hs:" .. (rec.hash and (rec.hash .. ":" .. n) or n) end
    end
    return keys
end

-- who sees a tile if you send it from ctx's room: the tile's answer and its readout words (nil for everyone)
function M.tile_words(ctx, emote, tier)
    local says = mark.tile_says({ room = ctx.room, own = ctx.own, globals = ctx.globals, season = ctx.season }, emote, tier)
    local words
    if says.kind == "heatsync" then words = "only heatsync users see it"
    elseif says.kind == "ext" then words = says.as .. " users see it"
    elseif says.mark ~= "" then words = says.as .. " viewers see it" end
    return says, words
end

return M
