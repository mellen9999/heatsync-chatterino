-- /hsvod: a twitch vod's chat, replayed into the split the command was typed in, in
-- time. the plugin api cannot open a split or hook a video player, so the lines land
-- among this split's own, each marked [vod h:mm:ss], on a clock of our own.
local net = require("net")
local caps = require("caps")
local room = require("room")
local img = require("img")
local store = require("store")
local cw = require("cw")
local vod = require("vod")
local u = require("cmdutil")

local M = {}

local BEAT_MS = 500
-- the most lines drawn in one beat: a raid at 4x must not flood the split
local PER_BEAT = 8
local SPEEDS = { ["0.5"] = 0.5, ["1"] = 1, ["2"] = 2, ["4"] = 4 }
local MAX_EMOTES = 50
local TWITCH_CDN = "https://static-cdn.jtvnw.net/emoticons/v2/"

-- the one replay running: { ctx, r, third, stop, said }
local run = nil
local asked = nil -- the vod id being asked for

local GAP = {
    none = "heatsync wasn't saving this channel's chat then",
    unread = "couldn't read this part of the chat, retrying",
}

local function say(text) if run then u.sysmsg(run.ctx, "vod " .. text) end end

function M.stop()
    if not run then return false end
    run.stop()
    run = nil
    return true
end

-- a word's picture, by the emote law: twitch's own as it was said, the streamer's
-- heatsync emote, then the channel's 7tv / bttv / ffz (chatterino draws those only on
-- its own lines, so these are drawn here)
local function emote_element(word, refs, mine, third)
    local url, source = refs and refs[word], "twitch"
    if type(url) == "string" and url:sub(1, #TWITCH_CDN) ~= TWITCH_CDN then url = nil end
    local set
    if not url then
        local rec = mine and mine[word]
        if rec then
            if store.is_blocked(word, rec.hash) then return nil end
            if rec.hidden then return cw.stub_init(rec.hidden, word) end
            url, source = rec.url, "heatsync"
            set = img.for_hs_emote(url, 32)
        elseif third and third[word] then
            if store.is_blocked(word, nil) then return nil end
            url, source = third[word], "channel"
        end
    end
    if type(url) ~= "string" then return nil end
    set = set or img.for_url(url, nil, 28)
    if not set then return nil end
    return {
        type = "scaling-image", images = set, flags = c2.MessageElementFlag.EmoteImage,
        tooltip = word .. " · " .. source,
        link = { type = c2.LinkType.InsertText, value = word .. " " },
    }
end

local function body(elems, line, mine, third)
    local plain, drawn = {}, 0
    local function flush()
        if #plain > 0 then
            elems[#elems + 1] = { type = "text", text = table.concat(plain, " ") }
            plain = {}
        end
    end
    for word in line.text:gmatch("%S+") do
        local el = caps.images and drawn < MAX_EMOTES and emote_element(word, line.refs, mine, third)
        if el then
            flush()
            elems[#elems + 1] = el
            drawn = drawn + 1
        else
            plain[#plain + 1] = word
        end
    end
    flush()
end

local function draw(line)
    local stamp = "[vod " .. vod.clock_text(line.t - run.r.vod.start) .. "]"
    if line.event then
        u.sysmsg(run.ctx, "vod " .. stamp:sub(6, -2) .. " " .. line.event)
        return
    end
    local elems = {
        { type = "text", text = stamp, color = "system" },
        { type = "text", text = line.display .. ":", color = line.color, flags = c2.MessageElementFlag.Username },
    }
    body(elems, line, room.map(run.r.vod.channel), run.third)
    run.ctx.channel:add_message(net.new_message({
        login_name = line.login:lower(),
        display_name = line.display,
        message_text = line.text,
        search_text = line.text,
        elements = elems,
    }))
end

local function fetch(bucket)
    local this = run
    local url = net.ORIGIN .. "/api/replay/twitch/" .. this.r.vod.channel .. "/" .. vod.bucket_iso(bucket)
    net.get_json(url, 12000, function(payload)
        if run == this then vod.landed(this.r, bucket, vod.parse_bucket(payload)) end
    end)
end

local function beat(dt)
    if not run then return end
    local ch = run.ctx.channel
    if ch.is_valid and not ch:is_valid() then M.stop() return end
    local ask, lines = vod.tick(run.r, dt or BEAT_MS)
    for _, b in ipairs(ask) do fetch(b) end
    local over = #lines - math.max(PER_BEAT, lines[1] and run.fresh and vod.CATCH_UP or 0)
    if over > 0 then say("+" .. over .. " lines") end
    for i = math.max(1, over + 1), #lines do draw(lines[i]) end
    if #lines > 0 then run.fresh = false end
    local gap = vod.gap(run.r)
    if gap ~= run.said then
        run.said = gap
        if GAP[gap] then say(GAP[gap]) end
    end
    if not run.r.playing and run.r.pos >= run.r.vod.duration and run.r.cursor then
        say("end of the vod")
        M.stop()
    end
end

local function status()
    local r = run.r
    say(r.vod.channel .. " " .. vod.clock_text(r.pos) .. " / " .. vod.clock_text(r.vod.duration)
        .. " " .. r.speed .. "x" .. (r.playing and "" or " paused"))
end

local function third_party(channel)
    local this = run
    local url = net.ORIGIN .. "/api/channel/" .. channel .. "/emotes?platform=twitch"
    net.get_json(url, 12000, function(payload)
        local rows = type(payload) == "table" and payload.emotes
        if run ~= this or type(rows) ~= "table" then return end
        for i, e in ipairs(rows) do
            if i > 5000 then break end
            if type(e) == "table" and net.is_safe_name(e.name) and net.is_safe_url(e.url)
                and not net.is_cw_blocked(e) and this.third[e.name] == nil then
                this.third[e.name] = e.url
            end
        end
    end)
end

local function start(ctx, id, at)
    M.stop()
    asked = id
    u.sysmsg(ctx, "vod loading…")
    net.get_json(net.ORIGIN .. "/api/twitch/vod/" .. id, 12000, function(payload, _, code)
        if asked ~= id then return end
        asked = nil
        local v = vod.parse_vod(payload, id)
        if not v then
            u.sysmsg(ctx, code == 404 and "twitch doesn't have that vod" or "couldn't load the vod, try again")
            return
        end
        if not v.broadcast then
            u.sysmsg(ctx, "highlights and uploads have no chat, open the stream's vod")
            return
        end
        run = { ctx = ctx, r = vod.new(v, at), third = {}, fresh = true }
        run.stop = net.every(BEAT_MS, beat)
        third_party(v.channel)
        room.map(v.channel) -- asked now so it is here for the first lines
        say(v.channel .. " · /hsvod pause, /hsvod +30, /hsvod 1:02:03, /hsvod speed 2, /hsvod stop")
        say("video: https://www.twitch.tv/videos/" .. id)
        beat(0)
    end)
end

local USAGE = "usage: /hsvod <vod link or id> [time] · then pause | play | +30 | -30 | 1:02:03 | speed 2 | stop"

function M.run(ctx)
    local a, b = ctx.words[2], ctx.words[3]
    if not caps.later then
        u.sysmsg(ctx, "this chatterino build has no timers, so it can't replay in time")
        return
    end
    if not a then
        if run then status() else u.sysmsg(ctx, USAGE) end
        return
    end
    if a == "stop" or a == "off" then
        asked = nil
        u.sysmsg(ctx, M.stop() and "vod stopped" or "no vod is playing")
        return
    end
    if run then
        local r = run.r
        local sign, secs = a:match("^([+-])(.+)$")
        local delta = sign and vod.offset(secs)
        if a == "pause" or a == "play" then
            r.playing = a == "play"
            status()
            return
        elseif a == "speed" and SPEEDS[b or ""] then
            r.speed = SPEEDS[b]
            status()
            return
        elseif delta then
            vod.seek(r, r.pos + (sign == "-" and -delta or delta) * 1000)
            run.fresh = true
            status()
            return
        end
        -- a long run of digits is a vod's id, not a time
        local at = #a < 7 and vod.offset(a)
        if at then
            vod.seek(r, at * 1000)
            run.fresh = true
            status()
            return
        end
    end
    local id, linked = vod.vod_ref(a)
    local at = b and vod.offset(b)
    if not id or (b and not at) then
        u.sysmsg(ctx, USAGE)
        return
    end
    start(ctx, id, at or linked or 0)
end

function M.register()
    c2.register_command("/hsvod", M.run)
end

return M
