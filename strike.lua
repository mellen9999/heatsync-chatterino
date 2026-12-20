-- a moderated kick or youtube line is struck, the way chatterino greys a deleted twitch line: kick's
-- kick-moderation frame (one deleted line, or a ban / timeout of a chatter) and youtube's youtube:delete
-- (message ids, or a banned author's channel id). the line stays and says what it said; it carries the
-- host's own disabled flag, which is what chatterino sets on a deleted or timed-out twitch line.
--
-- a build whose api has no such flag collapses the line to its name and "<message deleted>", the words
-- gone (the plugin cannot delete a line, only replace it).
--
-- which lines are meant comes from multichat's memory of the last 400 kick / youtube lines (its line_info:
-- the room and the sender of each id), so a twitch chatter of the same name is never touched, and a line
-- older than that stays as it was. the replace is idempotent: a frame replayed on a rejoin strikes nothing.
local multichat = require("multichat")
local render = require("render")
local net = require("net")
local brand = require("brand")

local M = {}

local DEPTH = 400 -- the lines of a tab looked at: the same as multichat's memory
local IDS_MAX = 250 -- ids / authors read from one youtube frame (it rides an untrusted socket)
local USER_MAX = 100
local PLACEHOLDER = "<message deleted>"

local first_time = require("seen").new(128)

-- one held line struck: true if it changed
local function strike(ch, msg, info)
    local flag = c2.MessageFlag and c2.MessageFlag.Disabled
    if flag then
        if type(msg.flags) == "number" and (msg.flags & flag) ~= 0 then return false end
        local elems = {}
        for _, el in ipairs(msg:elements()) do elems[#elems + 1] = el end
        ch:replace_message(msg, render.rebuilt(msg, elems, false, flag))
        return true
    end
    if msg.message_text == "" then return false end -- already collapsed
    local kick = info.platform == "kick"
    local who = net.safe_text(msg.display_name, USER_MAX) or net.safe_text(msg.login_name, USER_MAX) or "?"
    ch:replace_message(msg, render.rebuilt(msg, {
        { type = "text", text = kick and "[K]" or "[Y]", color = kick and brand.palette.green or brand.palette.red },
        { type = "text", text = who .. ":", color = msg.username_color, flags = c2.MessageElementFlag and c2.MessageElementFlag.Username },
        { type = "text", text = PLACEHOLDER, color = "system" },
    }, true))
    return true
end

-- one line of a tab: struck when it came from `platform`'s `room` and `want(info, msg)` names it. a named
-- function (not a closure per line) because a busy room's moderation runs it over hundreds of lines
local function consider(ch, msg, platform, room, want)
    local info = multichat.line_info(msg.id)
    if info and info.platform == platform and info.channel == room and want(info, msg) then
        strike(ch, msg, info)
    end
end

-- every line in `tabs` that came from `platform`'s `room` and that `want(info, msg)` names
local function sweep(tabs, platform, room, want)
    for _, cc in ipairs(tabs) do
        pcall(function()
            local ch = c2.Channel.by_name(cc)
            if not (ch and ch:is_valid()) then return end
            for _, msg in ipairs(ch:message_snapshot(DEPTH)) do
                pcall(consider, ch, msg, platform, room, want)
            end
        end)
    end
end

local function said(tabs, text)
    for _, cc in ipairs(tabs) do
        pcall(function()
            local ch = c2.Channel.by_name(cc)
            if ch and ch:is_valid() then ch:add_system_message("[heatsync] " .. text) end
        end)
    end
end

local function span(sec)
    if sec < 60 then return string.format("%ds", sec) end
    if sec < 3600 then return string.format("%dm", sec // 60) end
    if sec < 86400 then return string.format("%dh", sec // 3600) end
    return string.format("%dd", sec // 86400)
end

local function kick_moderation(m)
    if type(m.channel) ~= "string" or #m.channel > USER_MAX then return end
    local room = string.lower(m.channel)
    local tabs = multichat.tabs_for("kick", room)
    if #tabs == 0 then return end
    if m.action == "delete" then
        local id = m.messageId
        if type(id) ~= "string" or id == "" then return end
        sweep(tabs, "kick", room, function(_, msg) return msg.id == id end)
    elseif m.action == "ban" or m.action == "timeout" then
        local user = net.safe_text(m.username, USER_MAX)
        if not user then return end
        local key = "kick:" .. string.lower(user)
        sweep(tabs, "kick", room, function(info) return info.sender == key end)
        -- the host says it in a twitch tab; say it here too, once however often the room replays it
        if not first_time(room .. "\1" .. m.action .. "\1" .. key .. "\1" .. tostring(m.timestamp)) then return end
        local secs = tonumber(m.durationSec)
        local what = m.action == "ban" and "banned"
            or (secs and secs >= 1 and secs < 1e9 and ("timed out for " .. span(math.floor(secs))) or "timed out")
        local by = net.safe_text(m.moderator, USER_MAX)
        said(tabs, "[K] " .. user .. " " .. what .. (by and (" by " .. by) or ""))
    end
end

local function set_of(list, prefix)
    local out, n = {}, 0
    if type(list) ~= "table" then return out end
    for _, v in ipairs(list) do
        n = n + 1
        if n > IDS_MAX then break end
        if type(v) == "string" and v ~= "" and #v <= 200 then out[prefix .. v] = true end
    end
    return out
end

local function youtube_delete(m)
    if type(m.channelId) ~= "string" or #m.channelId > 200 then return end
    local room = string.lower(m.channelId)
    local tabs = multichat.tabs_for("yt", room)
    if #tabs == 0 then return end
    local ids, authors = set_of(m.messageIds, ""), set_of(m.authorChannelIds, "yt:")
    if next(ids) == nil and next(authors) == nil then return end
    sweep(tabs, "youtube", room, function(info, msg) return ids[msg.id] == true or (info.sender ~= nil and authors[info.sender] == true) end)
end

-- kick-moderation / youtube:delete → true if it was one of ours (init stops dispatching), struck or not
function M.handle(msg)
    local t = msg.type
    if t ~= "kick-moderation" and t ~= "youtube:delete" then return false end
    local ok, err = pcall(t == "kick-moderation" and kick_moderation or youtube_delete, msg)
    if not ok then net.log_warn("moderation frame failed: " .. tostring(err)) end
    return true
end

return M
