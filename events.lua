-- what happens in a streamer's room, as one brand-filled row in every tab the room lives in: a channel-point
-- redeem (with the words the viewer typed), a raid out, a hype train, a poll, a prediction. the server fans
-- these out as stream:* frames on the room the plugin already joined (a twitch tab's own room, a merged
-- kick/youtube source's room), so showing them costs no new subscription.
--
-- twitch's go-live, game and title lines are live.lua's; twitch's own irc rows (subs, raids in, bits) are
-- chatterino's. what is here is what chatterino has no row for: it comes from heatsync's own feeds (kick's
-- webhooks, a connected twitch streamer's official eventsub), nothing from twitch's private pages.
--
-- one switch per kind (/hsredeems /hsraids /hshype /hspolls /hspredictions), all on. a kick or youtube row is
-- tagged [K] / [Y] like every merged line; a twitch row sits in that channel's own tab, untagged.
local store = require("store")
local multichat = require("multichat")
local net = require("net")
local rows = require("rows")
local brand = require("brand")

local M = {}

local USER_MAX = 100
local TITLE_MAX = 140
local INPUT_MAX = 500 -- the site's redeem line caps the viewer's words here too
local NOTE_MAX = 600 -- a poll / prediction row's words, written by the server, capped again on arrival

local TAG = { kick = "[K] ", youtube = "[Y] " }

-- a frame names the same event twice (a kick room's replay on reconnect, a webhook retry): one row
local first_time = require("seen").new(256)

local function clean_count(v)
    local n = tonumber(v)
    if not n or n ~= n or n <= 0 or n > 1e12 then return nil end
    return string.format("%d", math.floor(n))
end

-- ----- one builder per frame type: (msg, channel) -> body text, signature  (nil = nothing to say) -----
local function redeem_body(m)
    local user, title = net.safe_text(m.user, USER_MAX), net.safe_text(m.title, TITLE_MAX)
    if not user or not title then return nil end
    local cost, input = clean_count(m.cost), net.safe_text(m.input, INPUT_MAX)
    if input then input = string.match(input, "^%s*(.-)%s*$") end
    if input == "" then input = nil end
    local body = user .. ' redeemed "' .. title .. '"' .. (cost and (" (" .. cost .. ")") or "") .. (input and (": " .. input) or "")
    return body, table.concat({ user, title, tostring(cost), tostring(input) }, "\1")
end

local function raid_body(m, channel)
    local target = net.safe_text(m.target, USER_MAX)
    if not target then return nil end
    local viewers = clean_count(m.viewers)
    return channel .. " raided " .. target .. (viewers and (" with " .. viewers .. " viewers") or ""), target .. "\1" .. tostring(viewers)
end

local function hype_body(started)
    return function(m, channel)
        local level = clean_count(m.level) or "1"
        return channel .. (started and (" hype train started (level " .. level .. ")") or (" hype train ended at level " .. level)), level
    end
end

-- a poll or prediction: the server wrote the row's words; capped again here, it is a frame off the wire.
-- one id and phase is one row for good (a rejoin replays it), so these carry no minute
local function note_body(m)
    local text = net.safe_text(m.message, NOTE_MAX)
    if not text then return nil end
    local id = net.safe_text(m.id, 64)
    return text, (id or text) .. "\1" .. tostring(m.phase)
end

-- type → { on = the store switch, fill, glyph, body, minute = the same words a minute later are a new event }
local KINDS = {
    ["stream:redeem"] = { on = "redeems_enabled", fill = "teal", glyph = "🎁", body = redeem_body, minute = true },
    ["stream:raid"] = { on = "raids_enabled", fill = "purple", glyph = "⚔", body = raid_body, minute = true },
    ["stream:hype-start"] = { on = "hype_enabled", fill = "olive", glyph = "🚂", body = hype_body(true), minute = true },
    ["stream:hype-end"] = { on = "hype_enabled", fill = "olive", glyph = "🚂", body = hype_body(false), minute = true },
    ["stream:poll"] = { on = "polls_enabled", fill = "olive", glyph = "📊", body = note_body },
    ["stream:prediction"] = { on = "predictions_enabled", fill = "olive", glyph = "🔮", body = note_body },
}

local function label_color(fill)
    return brand.palette[brand.labels[fill] or "white"] or brand.palette.white
end

-- the frame's platform as the server names it → what multichat keys it by; nil = not one we draw
local function platform_of(m)
    local p = m.platform
    if p == "twitch" or p == "kick" or p == "youtube" then return p end
    return nil
end

-- stream:* frame → true if it was one of ours (init stops dispatching), shown or not
function M.handle(msg)
    local kind = KINDS[msg.type]
    if not kind then return false end
    pcall(function()
        if not store[kind.on]() then return end
        local platform = platform_of(msg)
        local channel = type(msg.channel) == "string" and #msg.channel <= USER_MAX and string.lower(msg.channel) or nil
        if not platform or not channel then return end
        local tabs = multichat.room_tabs(platform, channel)
        if #tabs == 0 then return end
        local body, sig = kind.body(msg, channel)
        if not body then return end
        -- the minute keeps a viewer who redeems the same thing again later from being swallowed
        local when = kind.minute and tostring(math.floor(net.now() / 60)) or ""
        if not first_time(msg.type .. "\1" .. platform .. "\1" .. channel .. "\1" .. sig .. "\1" .. when) then return end
        local line = (TAG[platform] or "") .. body
        for _, cc in ipairs(tabs) do
            pcall(function()
                local ch = c2.Channel.by_name(cc)
                if ch and ch:is_valid() then rows.add(ch, kind.fill, kind.glyph, label_color(kind.fill), line) end
            end)
        end
    end)
    return true
end

return M
