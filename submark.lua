-- the heatsync sub mark: one text mark before the name of every active heatsync plus member, in the
-- colour of how long they have been subbed (seventeen steps, first day to ten years). nobody else
-- gets a heatsync mark. the terminal app draws the same mark with the same rules.
--
-- GET /api/paints?ids= (public, no auth) answers `plus`: id -> the ISO date they first subscribed,
-- sent only while the plus is active. months, the step and the colour are worked out here from that
-- one date, so every client reads the same months the same way. a twitch chatter is looked up by
-- their numeric id, a youtube chatter by yt_<channel id> (kick lines carry no chatter id).
local net = require("net")
local store = require("store")
local lookup = require("lookup")
local brand = require("brand")

local M = {}

local P = brand.palette
local MONTH_MS = 2629746000 -- an average month: 365.2425 days over twelve
local BATCH_MAX = 50 -- the server reads at most 50 ids
local GLYPH = "H" -- heatsync's own text mark; plain ascii, so any chatterino font has it
local TIP_MEMBER = "heatsync plus member"
local TIP_ON = " on heatsync plus"

-- the steps the mark's colour changes at, in whole months (120 is the ultimate)
M.TIERS = { 0, 1, 2, 3, 6, 9, 12, 18, 24, 36, 48, 60, 72, 84, 96, 108, 120 }
M.GLYPH = GLYPH

-- whole months from a first-subscribed date (epoch ms) to now (epoch ms); a date in the future
-- (a clock off by a day) is 0, never a negative or an invented tenure
function M.months(since_ms, now_ms)
    if type(since_ms) ~= "number" or type(now_ms) ~= "number" or since_ms ~= since_ms or now_ms ~= now_ms then return 0 end
    local gone = now_ms - since_ms
    if gone <= 0 then return 0 end
    return math.floor(gone / MONTH_MS)
end

-- the step for this many whole months: the highest one at or under it
function M.tier(months)
    local t = M.TIERS[1]
    for _, step in ipairs(M.TIERS) do
        if step <= months then t = step else break end
    end
    return t
end

-- the colour of the step's globe, from the brand palette; the ultimate is bold white
local COLORS = {
    [0] = P.cyan, [1] = P.cyan, [2] = P.cyan, [3] = P.cyan, [6] = P.cyan, [9] = P.cyan,
    [12] = P.white, [18] = P.white, [24] = P.green, [36] = P.blue, [48] = P.red,
    [60] = P.yellow, [72] = P.magenta, [84] = P.blue, [96] = P.red, [108] = P.green,
    [120] = P.white,
}
function M.ink(months)
    local t = M.tier(months)
    return COLORS[t], t == 120
end

-- the site's words, byte for byte (client/utils/plus-tenure.js plusTenureTitle)
function M.tip(months)
    if months < 1 then return TIP_MEMBER end
    if months < 12 then return tostring(months) .. " month" .. (months == 1 and "" or "s") .. TIP_ON end
    local y, r = months // 12, months % 12
    local yr = tostring(y) .. " year" .. (y == 1 and "" or "s")
    if r > 0 then return yr .. " " .. tostring(r) .. "mo" .. TIP_ON end
    return yr .. TIP_ON
end

-- the text element for a member of this many months
function M.element(months)
    local color, ultimate = M.ink(months)
    local el = { type = "text", text = GLYPH, color = color, tooltip = M.tip(months), trailing_space = true }
    -- bold where this chatterino names a bold font; the colour is white either way
    if ultimate and c2.FontStyle and c2.FontStyle.ChatMediumBold then el.style = c2.FontStyle.ChatMediumBold end
    return el
end

-- is this element a sub mark we put on a prior render? (a lone glyph with one of our tooltips)
local function read_words(el) return el.words end
local function read_tooltip(el) return el.tooltip end
function M.is_el(el)
    local ok, w = pcall(read_words, el)
    if not ok or type(w) ~= "table" or #w ~= 1 or w[1] ~= GLYPH then return false end
    local okt, tip = pcall(read_tooltip, el)
    return okt and type(tip) == "string"
        and (tip == TIP_MEMBER or string.sub(tip, -#TIP_ON) == TIP_ON)
end

local who = {} -- twitch id -> login awaiting a lookup (for the render back-pass)
local who_n = 0

-- key -> first-subscribed epoch ms, or false (looked up, not an active member)
local cache = lookup.new({
    ttl = 10 * 60,
    cache_max = 1000,
    pending_max = 200,
    batch_max = BATCH_MAX,
    fetch = function(ids, done)
        net.get_json(net.ORIGIN .. "/api/paints?ids=" .. table.concat(ids, ","), 8000, function(payload, err)
            if type(payload) ~= "table" or type(payload.paints) ~= "table" then
                net.log_warn("sub mark lookup failed: " .. tostring(err))
                return done(nil)
            end
            local plus = type(payload.plus) == "table" and payload.plus or {}
            local out = {}
            for _, id in ipairs(ids) do out[id] = net.iso_to_ms(plus[id]) or false end
            done(out)
        end)
    end,
})

-- fn(login) when a twitch chatter turns out to be a member (render back-pass)
function M.set_on_loaded(fn)
    cache.on_loaded = function(id, v)
        local login = who[id]
        if login then who[id] = nil; who_n = who_n - 1 end
        if v and login then fn(login) end
    end
end

local function months_for(key)
    local since = cache:resolve(key)
    if not since then return nil end
    local now = net.wall_ms()
    if not now then return nil end -- no calendar yet: no tenure to claim
    return M.months(since, now)
end

-- whole months for a twitch chatter who is an active member, else nil. queues a lookup for an
-- unseen id; `login` is remembered only until the answer lands.
function M.for_twitch(user_id, login)
    if not store.flair_enabled() then return nil end
    if type(user_id) ~= "string" or not string.match(user_id, "^%d+$") or #user_id > 20 then return nil end
    if cache.cache[user_id] == nil and type(login) == "string" and not who[user_id] and who_n < 200 then
        who[user_id] = login
        who_n = who_n + 1
    end
    return months_for(user_id)
end

-- the same for a youtube chatter, by channel id (no back-pass: the first line queues the lookup,
-- later lines wear the mark)
function M.for_youtube(channel_id)
    if not store.flair_enabled() then return nil end
    if type(channel_id) ~= "string" or #channel_id ~= 24 or not string.match(channel_id, "^UC[%w_%-]+$") then return nil end
    return months_for("yt_" .. channel_id)
end

function M.flush() cache:flush() end
function M.clear() cache:clear(); who = {}; who_n = 0 end
function M.stats() return cache:stats() end

return M
