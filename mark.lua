-- who sees a picker tile's picture if you send it from this room, and whether the tile is offered
-- at all. a port of the site's shared/emote-mark.ts (version 2), proven by its vectors
-- (test/fixtures/emote-mark.vectors.json, run by test/vectors.lua). pure: no c2, no clock.
--
--   MARK   none = everyone · T K Y = that platform's viewers · 7 B F = that addon's users · H = heatsync users
--   OFFER  a room answers a typed word with ONE picture: every other picture under that name is not a tile
--
-- the mark describes what the tile's WORD sends from this room, as the law's send_word answers it.
local law = require("law")

local M = { VERSION = 2 }

-- a client's own names for our uploads and your saved copies
local ALIAS = { heatsync = "hs", inventory = "hs" }
local NATIVE = { twitch = "T", kick = "K", youtube = "Y" }
local ADDON = { ["7tv"] = "7", bttv = "B", ffz = "F" }
local function heatsync() return { kind = "heatsync", mark = "H", as = "hs" } end

local function canon(p) return ALIAS[p or ""] or p or "" end
local function silent(p) return p == "emoji" or p == "chatter" end

-- who sees a picture of `provider` that sits in `tier`, with no room to answer for it
function M.audience(provider, tier)
    local p = canon(provider)
    if silent(p) then return { kind = "everyone", mark = "", as = p } end
    if tier == "catalog" then return heatsync() end
    local native = NATIVE[p]
    if native then return { kind = "everyone", mark = native, as = p } end
    if tier == "own" or p == "hs" then return heatsync() end
    return { kind = "ext", mark = ADDON[p] or "", as = p ~= "" and p or "ext" }
end

-- where the answer to a typed word sits, as a tier
local SHIPPED_TIER = { room = "room", global = "global", own = "own", personal = "own" }
local function sits(from, tier)
    if from == "native" then return tier == "catalog" and "own" or tier end
    return SHIPPED_TIER[from] or tier
end

-- what a tile says. ctx is the law's send context for the box the line is written in
-- ({ room, legs, own, globals, fold, season }); picks are never read: a tile is judged by what its
-- word sends. tier is where the law's offer found the tile.
-- -> { offered, tier, kind, mark, as }
function M.tile_says(ctx, e, tier)
    if silent(canon(e.provider)) then
        local a = M.audience(e.provider)
        return { offered = true, tier = tier, kind = a.kind, mark = a.mark, as = a.as }
    end
    local legs = (ctx.legs and #ctx.legs > 0) and ctx.legs or (ctx.room and { ctx.room } or {})
    local hit = nil
    if ctx.room and e.name then
        local c = {}
        for k, v in pairs(ctx) do c[k] = v end
        c.picks = nil
        hit = law.send_word(e.name, c)
    end
    local same = hit ~= nil and law.same_picture(hit.emote, e)
    -- the season's own picture of a word (a santa-hat KEKW) is a tile even where the room answers the
    -- word with another: it is picked as a pin, so heatsync users see it and everyone else sees the room's
    if hit and not same and law.seasonal_copy(e, ctx.season) then
        local a = M.audience(e.provider, "catalog")
        return { offered = true, tier = tier, kind = a.kind, mark = a.mark, as = a.as }
    end
    local says
    local at = tier
    if hit and same then
        at = sits(hit.from, tier)
        if hit.from == "own" or hit.from == "personal" then says = heatsync() else says = M.audience(hit.emote.provider, at) end
    else
        says = M.audience(e.provider, tier)
    end
    if says.kind == "everyone" and NATIVE[says.as] and #legs > 0 then
        local reaches = false
        for _, r in ipairs(legs) do if r.platform == says.as then reaches = true; break end end
        if not reaches then says = heatsync() end
    end
    return { offered = hit == nil or same, tier = at, kind = says.kind, mark = says.mark, as = says.as }
end

return M
