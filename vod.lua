-- a twitch vod's chat, played against a clock of our own: the vod's facts come from
-- heatsync's helix proxy, the lines from its archive in five-minute buckets. this is
-- the pure half (parse, clock, which lines are due); cmd_vod.lua draws. no c2 here.
local net = require("net")

local M = {}

local BUCKET_MS = 5 * 60 * 1000
M.BUCKET_MS = BUCKET_MS
M.CATCH_UP = 20 -- lines shown after a jump: a split is shared with live chat
local RETRY_MS = { 3000, 8000, 20000 }
local KEEP = 4
local MAX_LINES, MAX_EVENTS = 6000, 500

-- "1:02:03" / "2:03" / "45" / "1h2m3s" → seconds, or nil
function M.offset(s)
    if type(s) ~= "string" or s == "" or #s > 16 then return nil end
    if s:match("[hms]$") then
        local total, rest, last = 0, s, math.huge
        local unit = { h = 3600, m = 60, s = 1 }
        while rest ~= "" do
            local n, u, tail = rest:match("^(%d+)([hms])(.*)$")
            if not n or #n > 6 or unit[u] >= last then return nil end
            total, rest, last = total + tonumber(n) * unit[u], tail, unit[u]
        end
        return total
    end
    local total, count = 0, 0
    for part in (s .. ":"):gmatch("([^:]*):") do
        count = count + 1
        if count > 3 or not part:match("^%d+$") or #part > 6 then return nil end
        total = total * 60 + tonumber(part)
    end
    return total
end

function M.clock_text(ms)
    local s = math.max(0, math.floor(ms / 1000))
    local h, m = s // 3600, (s % 3600) // 60
    if h > 0 then return string.format("%d:%02d:%02d", h, m, s % 60) end
    return string.format("%d:%02d", m, s % 60)
end

-- "123", "v123" or a twitch.tv/videos link → id, seconds from its ?t= (or nil)
function M.vod_ref(text)
    if type(text) ~= "string" or #text > 300 then return nil end
    local id = text:match("^v?(%d+)$")
    local at
    if not id then
        local rest = text:gsub("^https?://", ""):gsub("^www%.", ""):gsub("^m%.", "")
        rest = rest:match("^twitch%.tv/videos/(.*)$")
        if not rest then return nil end
        local tail
        id, tail = rest:match("^(%d+)(.*)$")
        if not id or not (tail == "" or tail:match("^[/?#]")) then return nil end
        at = M.offset(tail:match("[?&]t=([^&#]*)"))
    end
    if #id > 15 then return nil end
    return id, at
end

function M.parse_vod(v, id)
    if type(v) ~= "table" then return nil end
    local channel = v.channel_login or v.channel
    if type(channel) ~= "string" then return nil end
    channel = channel:lower()
    if #channel > 25 or not channel:match("^[a-z0-9_]+$") then return nil end
    local start = net.iso_to_ms(v.created_at or v.started_at)
    if type(start) ~= "number" then return nil end
    local secs = tonumber(v.duration_seconds) or 0
    secs = math.max(0, math.min(secs, 7 * 24 * 3600))
    return {
        id = id, channel = channel, start = start, duration = math.floor(secs) * 1000,
        broadcast = v.type ~= "highlight" and v.type ~= "upload",
    }
end

-- "2026-12-22T15:40Z" for a bucket start (the sandbox has no os.date)
function M.bucket_iso(ms)
    local s = ms // 1000
    local days, t = s // 86400, s % 86400
    local z = days + 719468
    local era = z // 146097
    local doe = z - era * 146097
    local yoe = (doe - doe // 1460 + doe // 36524 - doe // 146096) // 365
    local doy = doe - (365 * yoe + yoe // 4 - yoe // 100)
    local mp = (5 * doy + 2) // 153
    local d = doy - (153 * mp + 2) // 5 + 1
    local mo = mp < 10 and mp + 3 or mp - 9
    local y = yoe + era * 400 + (mo <= 2 and 1 or 0)
    return string.format("%04d-%02d-%02dT%02d:%02dZ", y, mo, d, t // 3600, (t % 3600) // 60)
end

local function str(v, max)
    if type(v) ~= "string" or v == "" then return nil end
    return net.safe_text(v, max)
end

-- one wire bucket → { lines = oldest first, saved = bool }, or nil when the archive
-- could not be read (asked again, never taken as "no chat")
function M.parse_bucket(body)
    if type(body) ~= "table" or body.v ~= 1 or body.unavailable == true or type(body.lines) ~= "table" then
        return nil
    end
    local out = {}
    -- [t_ms, user, display, color, badges, text, emote_refs, reply_to, flags, id]
    for i, r in ipairs(body.lines) do
        if i > MAX_LINES then break end
        if type(r) == "table" and type(r[1]) == "number" and str(r[2], 100) then
            local text = type(r[6]) == "string" and r[6] or ""
            text = text:gsub("^\1ACTION ", ""):gsub("\1$", "")
            text = str(text, 2000)
            if text then
                local refs = type(r[7]) == "table" and type(r[7].twitch) == "table" and r[7].twitch or nil
                out[#out + 1] = {
                    t = math.floor(r[1]), login = str(r[2], 100), display = str(r[3], 100) or str(r[2], 100),
                    color = type(r[4]) == "string" and r[4]:match("^#%x%x%x%x%x%x$") or nil,
                    text = text, refs = refs,
                }
            end
        end
    end
    -- [t_ms, kind, actor, shown, text, message, amount]
    for i, e in ipairs(type(body.events) == "table" and body.events or {}) do
        if i > MAX_EVENTS then break end
        if type(e) == "table" and type(e[1]) == "number" and str(e[5], 2000) then
            local words = str(e[5], 2000)
            if e[2] == "redeem" then
                local cost = tonumber(e[7])
                words = (str(e[4], 100) or str(e[3], 100) or "someone") .. " redeemed " .. words
                    .. ((cost and cost > 0) and (" (" .. math.floor(cost) .. ")") or "")
            end
            if str(e[6], 2000) then words = words .. " — " .. str(e[6], 2000) end
            out[#out + 1] = { t = math.floor(e[1]), event = words }
        end
    end
    table.sort(out, function(a, b) return a.t < b.t end)
    return { lines = out, saved = type(body.saved) == "table" and body.saved.day == true }
end

function M.new(vod, at_s)
    return {
        vod = vod, pos = math.max(0, math.min((at_s or 0) * 1000, vod.duration)),
        playing = true, speed = 1, cursor = nil, loaded = {}, asked = {}, failed = {}, clock = 0,
    }
end

function M.seek(r, ms)
    r.pos = math.max(0, math.min(math.floor(ms), r.vod.duration))
    r.cursor = nil
end

local function want(r, b, ask)
    local f = r.failed[b]
    if r.loaded[b] or r.asked[b] or (f and r.clock < f.till) then return end
    r.asked[b] = true
    ask[#ask + 1] = b
end

function M.landed(r, b, bucket)
    r.asked[b] = nil
    if not bucket then
        local n = r.failed[b] and r.failed[b].n or 0
        r.failed[b] = { n = n + 1, till = r.clock + RETRY_MS[math.min(n + 1, #RETRY_MS)] }
        return
    end
    r.failed[b] = nil
    r.loaded[b] = bucket
    local here = (r.vod.start + r.pos) // BUCKET_MS * BUCKET_MS
    local count = 0
    for _ in pairs(r.loaded) do count = count + 1 end
    while count > KEEP do
        local far
        for k in pairs(r.loaded) do
            if not far or math.abs(k - here) > math.abs(far - here) then far = k end
        end
        r.loaded[far] = nil
        count = count - 1
    end
end

-- move the clock by `dt` ms of real time → buckets to ask for, lines now due, and
-- whether this is a jump (the lines are what came just before the clock)
function M.tick(r, dt)
    r.clock = r.clock + dt
    if r.playing then
        r.pos = math.min(r.vod.duration, r.pos + dt * r.speed)
        if r.pos >= r.vod.duration then r.playing = false end
    end
    local ask, lines = {}, {}
    local wall = r.vod.start + math.floor(r.pos)
    local here = wall // BUCKET_MS * BUCKET_MS
    want(r, here, ask)
    if here + BUCKET_MS - wall < 90000 * r.speed and here + BUCKET_MS < r.vod.start + r.vod.duration then
        want(r, here + BUCKET_MS, ask)
    end
    if not r.cursor or wall < r.cursor or wall - r.cursor > 2 * BUCKET_MS then
        if not r.loaded[here] then return ask, lines, false end
        local b = here
        for _ = 1, 3 do
            local k = r.loaded[b]
            if not k then
                if r.failed[b] then break end
                want(r, b, ask)
                return ask, {}, false
            end
            for i = #k.lines, 1, -1 do
                if #lines >= M.CATCH_UP then break end
                if k.lines[i].t <= wall then table.insert(lines, 1, k.lines[i]) end
            end
            b = b - BUCKET_MS
            if #lines >= M.CATCH_UP or b + BUCKET_MS <= r.vod.start then break end
        end
        r.cursor = wall
        return ask, lines, true
    end
    -- never past a bucket that is not here: its lines would be skipped
    local from, upto, b = r.cursor, r.cursor, r.cursor // BUCKET_MS * BUCKET_MS
    while b <= wall do
        local k = r.loaded[b]
        if not k then
            want(r, b, ask)
            break
        end
        upto = math.min(wall, b + BUCKET_MS - 1)
        for _, l in ipairs(k.lines) do
            if l.t > from and l.t <= upto then lines[#lines + 1] = l end
        end
        b = b + BUCKET_MS
    end
    r.cursor = math.max(upto, from)
    return ask, lines, false
end

-- why nothing shows under the clock: "loading" | "unread" | "none" | nil
function M.gap(r)
    local b = (r.vod.start + math.floor(r.pos)) // BUCKET_MS * BUCKET_MS
    local k = r.loaded[b]
    if k then
        if not k.saved then return "none" end
        return nil
    end
    return r.failed[b] and "unread" or "loading"
end

return M
