-- the streamer's own heatsync emotes, per twitch channel (emote law, "the room":
-- a typed word in a room is the room's emote). GET /api/emotes/user/<login>
-- ?platform=twitch is public + anonymous: {emotes:[{name,url,width,height,
-- zeroWidth,nsfw}]} in slot order, so the first of a name is the name's.
-- read tier: line pick / sender 7tv personal → THE ROOM → sender's own set →
-- globals. chatterino itself draws ffz/7tv/bttv/twitch words before the plugin
-- sees them, so this only answers words chatterino left as text.
-- never fed by the search catalog (senders.lua / seventv.lua stay separate).
local net = require("net")

local M = { on_loaded = nil } -- fn(channel, map) after a set lands (render's back-pass)

local CHANNELS_MAX = 64 -- open tabs, with headroom; LRU past it
local ROWS_MAX = 5000
local TTL_S = 15 * 60
local FAIL_TTL_S = 90

-- cache[channel] = { map = {name -> rec} | false, ts, used }
local cache, count = {}, 0
local inflight = {}

local function good_channel(c)
    return type(c) == "string" and string.match(c, "^[a-z0-9_]+$") ~= nil and #c <= 25
end

-- payload → map of name → {url,w,h,zw,hash}, or false when it holds nothing usable.
-- a row's url may be root-relative (an upload): anchor it on our origin.
function M.parse(payload)
    local rows = type(payload) == "table" and payload.emotes
    if type(rows) ~= "table" then return false end
    local map, any = {}, false
    for i, e in ipairs(rows) do
        if i > ROWS_MAX then break end
        if type(e) == "table" then
            local row = {}
            for k, v in pairs(e) do row[k] = v end
            if type(row.url) == "string" and string.sub(row.url, 1, 1) == "/" and string.sub(row.url, 2, 2) ~= "/" then
                row.url = net.ORIGIN .. row.url
            end
            if row.zero_width == nil then row.zero_width = (e.zeroWidth == true) end
            local rec = net.parse_emote_row(row)
            if rec and map[rec.name] == nil then
                map[rec.name] = { url = rec.url, w = rec.w, h = rec.h, zw = rec.zw, hash = rec.hash }
                any = true
            elseif not rec then
                local held = net.hidden_row(row)
                if held and map[held.name] == nil then
                    map[held.name] = { hidden = held.hidden, hash = held.hash }
                    any = true
                end
            end
        end
    end
    return any and map or false
end

local function put(channel, map)
    local now = net.now()
    if cache[channel] == nil then
        count = count + 1
        while count > CHANNELS_MAX do
            local victim, vu
            for k, e in pairs(cache) do
                if vu == nil or e.used < vu then victim, vu = k, e.used end
            end
            if not victim then break end
            cache[victim] = nil
            count = count - 1
        end
    end
    cache[channel] = { map = map, ts = now, used = now }
end

local function fresh(e)
    local ttl = e.map and TTL_S or FAIL_TTL_S
    return net.now() - e.ts < ttl
end

local function fetch(channel)
    if inflight[channel] then return end
    inflight[channel] = true
    local url = net.ORIGIN .. "/api/emotes/user/" .. channel .. "?platform=twitch"
    net.get_json(url, 10000, function(payload, err)
        inflight[channel] = nil
        if type(payload) ~= "table" then
            net.log_warn("room set lookup failed: " .. tostring(err))
            local old = cache[channel]
            put(channel, old and old.map or false) -- keep a stale set through a blip
            return
        end
        local map = M.parse(payload)
        put(channel, map)
        if map and M.on_loaded then pcall(M.on_loaded, channel, map) end
    end)
end

-- the channel's set, or nil while unknown (a fetch is queued once). a stale set
-- keeps answering while it refetches. false/nil → nothing to draw.
function M.map(channel)
    if not good_channel(channel) then return nil end
    local e = cache[channel]
    if e then
        e.used = net.now()
        if not fresh(e) then fetch(channel) end
        return e.map or nil
    end
    fetch(channel)
    return nil
end

function M.forget(channel) cache[channel] = nil; inflight[channel] = nil end

function M.clear()
    cache, count, inflight = {}, 0, {}
end

return M
