-- what happens in a streamer's room, as one brand-filled row in every tab the room lives in: a channel-point
-- redeem (with the words the viewer typed), a raid out or a kick raid in, a hype train (its start, where it stands, its
-- end), a shoutout, a poll, a prediction, a kick room's mode change (a plain line). the server fans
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

-- a kick channel landing on the room (twitch's own irc has its raids in): the terminal's words
local function raid_in_body(m, channel)
    if m.platform ~= "kick" then return nil end
    local from = net.safe_text(m.from, USER_MAX)
    if not from then return nil end
    local viewers = clean_count(m.viewers)
    return from .. " raided in" .. (viewers and (" with " .. viewers .. " viewers") or ""), from .. "\1" .. tostring(viewers)
end

-- kick's room modes that moved, one line each in the terminal's words (nil = nothing moved). twitch's own
-- roomstate lines are chatterino's. a mode of the wrong type is left out, numbers are bounded
local function span(secs)
    if secs >= 86400 and secs % 86400 == 0 then return (secs // 86400) .. "d" end
    if secs >= 3600 and secs % 3600 == 0 then return (secs // 3600) .. "h" end
    if secs >= 60 and secs % 60 == 0 then return (secs // 60) .. "m" end
    return secs .. "s"
end

local function room_mode_body(m)
    if m.platform ~= "kick" then return nil end
    local lines = {}
    local slow = type(m.slow) == "number" and math.tointeger(math.floor(m.slow)) or nil
    if slow then
        slow = math.max(0, math.min(86400, slow))
        lines[#lines + 1] = slow == 0 and "slow mode off" or ("slow mode " .. span(slow))
    end
    local fol = type(m.followers) == "number" and math.tointeger(math.floor(m.followers)) or nil
    if fol then
        fol = math.max(-1, math.min(129600, fol))
        lines[#lines + 1] = fol < 0 and "followers-only off" or (fol == 0 and "followers-only on" or ("followers-only " .. span(fol * 60)))
    end
    if type(m.emote) == "boolean" then lines[#lines + 1] = "emote-only " .. (m.emote and "on" or "off") end
    if type(m.subs) == "boolean" then lines[#lines + 1] = "sub-only " .. (m.subs and "on" or "off") end
    if #lines == 0 then return nil end
    return lines, table.concat(lines, "\1")
end

local function hype_body(started)
    return function(m, channel)
        local level = clean_count(m.level) or "1"
        return channel .. (started and (" hype train started (level " .. level .. ")") or (" hype train ended at level " .. level)), level
    end
end

-- where the train stands: its level and a whole percent, or nothing to say (the start row already named the level)
local function hype_standing_body(m, channel)
    local pct = tonumber(m.percent)
    if not pct or pct ~= pct or pct < 0 or pct > 100 then return nil end
    pct = math.floor(pct)
    local level = clean_count(m.level) or "1"
    return channel .. " hype train level " .. level .. " · " .. pct .. "%", level .. "\1" .. pct
end

-- a twitch shoutout: `out` = the room sent its audience to <user>, `in` = <user> sent theirs here
local function shoutout_body(m, channel)
    local user = net.safe_text(m.user, USER_MAX)
    if not user then return nil end
    if m.dir == "out" then return channel .. " shoutout to " .. user, "out\1" .. user end
    if m.dir == "in" then return channel .. " " .. user .. " shouted us out", "in\1" .. user end
    return nil
end

-- a poll or prediction: the server wrote the row's words; capped again here, it is a frame off the wire.
-- one id and phase is one row for good (a rejoin replays it), so these carry no minute
local function note_body(m)
    local text = net.safe_text(m.message, NOTE_MAX)
    if not text then return nil end
    local id = net.safe_text(m.id, 64)
    return text, (id or text) .. "\1" .. tostring(m.phase)
end

-- type → { on = the store switch (none = always shown), fill (none = a plain system line), glyph, body, minute = the same words a minute later are a new event,
-- train = "start" | "standing" | "end": this row is part of a room's one hype train line }
local KINDS = {
    ["stream:redeem"] = { on = "redeems_enabled", fill = "teal", glyph = "🎁", body = redeem_body, minute = true },
    ["stream:raid"] = { on = "raids_enabled", fill = "purple", glyph = "⚔", body = raid_body, minute = true },
    ["stream:raid-in"] = { on = "raids_enabled", fill = "purple", glyph = "⚔", body = raid_in_body, minute = true },
    ["stream:room-mode"] = { body = room_mode_body, minute = true }, -- no fill, no switch: a plain system line
    ["stream:hype-start"] = { on = "hype_enabled", fill = "olive", glyph = "🚂", body = hype_body(true), minute = true, train = "start" },
    ["stream:hype-end"] = { on = "hype_enabled", fill = "olive", glyph = "🚂", body = hype_body(false), minute = true, train = "end" },
    ["stream:hype-progress"] = { on = "hype_enabled", fill = "olive", glyph = "🚂", body = hype_standing_body, minute = true, train = "standing" },
    ["stream:shoutout"] = { on = "raids_enabled", fill = "olive", glyph = "📣", body = shoutout_body, minute = true },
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
-- tab → the words a room's open hype train row was drawn with (so its standing finds it again)
local trains = {}
local TRAINS_MAX = 200

function M.handle(msg)
    local kind = KINDS[msg.type]
    if not kind then return false end
    pcall(function()
        if kind.on and not store[kind.on]() then return end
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
        for _, text in ipairs(type(body) == "table" and body or { body }) do
            local line = (TAG[platform] or "") .. text
            for _, cc in ipairs(tabs) do
                pcall(function()
                    local ch = c2.Channel.by_name(cc)
                    if not (ch and ch:is_valid()) then return end
                    if not kind.fill then
                        ch:add_system_message(line)
                        return
                    end
                    local color = label_color(kind.fill)
                    local key = cc .. "\1" .. platform .. "\1" .. channel
                    if kind.train == "standing" and trains[key] and rows.reword(ch, trains[key], kind.fill, kind.glyph, color, line) then
                        trains[key] = kind.glyph .. " " .. line
                        return
                    end
                    rows.add(ch, kind.fill, kind.glyph, color, line)
                    if kind.train == "end" then
                        trains[key] = nil
                    elseif kind.train then
                        local n = 0
                        for _ in pairs(trains) do n = n + 1 end
                        if n >= TRAINS_MAX then trains = {} end
                        trains[key] = kind.glyph .. " " .. line
                    end
                end)
            end
        end
    end)
    return true
end

return M
