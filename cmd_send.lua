-- /hskick and /hsyt: send one line to the kick or youtube chat merged into this tab, as your own linked
-- account, through your heatsync login (the chat scope). chatterino's plugin api has no hook on the line you
-- type in its box (docs/api-limits.md), so a line for kick or youtube is a command: nothing is sent unless
-- you type it here, and the line you type in the box is still never seen. the line comes back through the
-- room like everyone's, so nothing is echoed locally.
--
-- kick also sends with no heatsync account: /hskicklogin keeps a kick login on this device (kickdevice.lua)
-- and /hskick then posts straight to kick's own chat api (kicksend.lua). a heatsync login with the chat scope
-- is used first, like the terminal does; the kick login on this device is the way when there is none.
local multichat = require("multichat")
local account = require("account")
local kickdevice = require("kickdevice")
local kicksend = require("kicksend")
local pairing = require("pairing")
local caps = require("caps")
local net = require("net")
local u = require("cmdutil")

local M = {}

-- the platforms' own caps (shared/send-limits.ts): kick 500 characters and 2048 bytes, youtube 200 characters
local LIMITS = {
    kick = { chars = 500, bytes = 2048, name = "kick" },
    yt = { chars = 200, bytes = 800, name = "youtube" },
}

-- a refusal the server tags with a code, in plain words; any other goes to account.explain (a lost scope, a
-- login that ran out, slow down, the server being down)
local CODE_WORDS = {
    kick = {
        not_linked = "link kick to your heatsync account on heatsync.org first",
        token_expired = "your kick link ran out: link kick again on heatsync.org",
        channel_unknown = "heatsync can't find that kick channel",
        rate_limited = "sending too fast: wait a moment",
        rejected = "not sent: kick did not take it",
        upstream = "kick is not answering: try again in a moment",
    },
    yt = {
        not_linked = "link youtube to your heatsync account on heatsync.org first",
        needs_post_permission = "allow youtube to post as you on heatsync.org first",
        not_live = "that stream is not live",
        chat_disabled = "chat is off on that stream",
        quota_exhausted = "youtube sending is paused until midnight pacific",
        rejected = "youtube refused it: slow mode, members-only or a ban?",
        upstream = "youtube is not answering: try again in a moment",
        duplicate = "that line is already going out",
        rate_limited = "sending too fast: wait a moment",
    },
}

local function refusal(platform, status, ebody, err)
    local code = type(ebody) == "table" and ebody.error_code or nil
    return (type(code) == "string" and CODE_WORDS[platform][code]) or account.explain(status, ebody, err)
end

-- this tab's sources of one platform: { { key = "kick/<slug>", channel = "<slug>" }, ... }
local function sources_of(cc_name, platform)
    local out = {}
    for _, key in ipairs(multichat.list(cc_name)) do
        local p, channel = string.match(key, "^(%a+)/(.+)$")
        if p == platform then out[#out + 1] = { key = key, channel = channel } end
    end
    return out
end

local function say_sources(ctx, platform, srcs, cmd)
    local names = {}
    for _, s in ipairs(srcs) do names[#names + 1] = s.channel end
    u.sysmsg(ctx, "this tab has " .. #srcs .. " " .. LIMITS[platform].name .. " sources (" .. table.concat(names, " ") .. "): " .. cmd .. " <" ..
        (platform == "kick" and "slug" or "handle") .. "> <text>")
end

local function send(ctx, platform)
    local cmd = platform == "kick" and "/hskick" or "/hsyt"
    local cc_name
    pcall(function() cc_name = ctx.channel:get_name() end)
    if type(cc_name) ~= "string" or cc_name == "" then return u.sysmsg(ctx, "run " .. cmd .. " inside a twitch channel tab") end
    local srcs = sources_of(cc_name, platform)
    if #srcs == 0 then
        return u.sysmsg(ctx, "no " .. LIMITS[platform].name .. " chat merged into this tab · " ..
            (platform == "kick" and "/hsmulti kick:<slug>" or "/hsmulti yt:@<handle>"))
    end
    -- one source: everything after the command is the line. several: the first word names the source
    local first = 2
    local target = srcs[1]
    if #srcs > 1 then
        target = nil
        local named = type(ctx.words[2]) == "string" and string.lower(ctx.words[2]) or nil
        for _, s in ipairs(srcs) do if s.channel == named then target = s end end
        if not target then return say_sources(ctx, platform, srcs, cmd) end
        first = 3
    end
    local text = net.safe_text(table.concat(ctx.words, " ", first), 4096)
    text = text and string.match(text, "^%s*(.-)%s*$") or ""
    if text == "" then return u.sysmsg(ctx, "usage: " .. cmd .. " <text>" .. (#srcs > 1 and ("  (or " .. cmd .. " <" .. (platform == "kick" and "slug" or "handle") .. "> <text>)") or "")) end
    if platform == "yt" and not string.match(target.channel, "^@[%w._%-]+$") then
        return u.sysmsg(ctx, "youtube sends go to an @handle: merge it that way (/hsmulti yt:@<handle>)")
    end
    local lim = LIMITS[platform]
    local chars = (utf8 and utf8.len and utf8.len(text)) or #text
    if type(chars) ~= "number" then chars = #text end -- not valid utf-8: count the bytes, the server judges the rest
    if chars > lim.chars or #text > lim.bytes then
        return u.sysmsg(ctx, "too long: " .. chars .. " characters (" .. lim.name .. " max " .. lim.chars .. ")")
    end
    if platform == "kick" and not (account.logged_in() and account.has_scope("chat")) then
        -- no heatsync login that can send: the kick login on this device, or the words that say how to get one
        if kickdevice.logged_in() then
            return kicksend.send(target.channel, text, function(ok, words)
                u.sysmsg(ctx, ok and ("sent to kick/" .. target.channel) or words)
            end)
        end
        if kickdevice.waiting_name() then
            return u.sysmsg(ctx, "answer first: is " .. kickdevice.waiting_name() .. " you? /hskicklogin yes · /hskicklogin no")
        end
        if not caps.account then return u.sysmsg(ctx, "this chatterino build can't log in to kick") end
        local n = account.take_notice()
        if n then u.sysmsg(ctx, n) end
        return u.sysmsg(ctx, account.logged_in()
            and "this heatsync login can't send yet: /hslogin again and tick 'chat', or /hskicklogin (just kick, no heatsync account needed)"
            or "not logged in to kick: /hskicklogin (just kick, no heatsync account needed), or /hslogin to send as your linked account")
    end
    if not account.require_scope(ctx, "chat", "sending to " .. lim.name, "heatsync posts it as your linked " .. lim.name .. " account") then return end
    local path = platform == "kick" and "/kick/send" or "/youtube/send"
    account.request("Post", path, { channel = target.channel, text = text }, function(data, err, status, ebody)
        if type(data) ~= "table" then return u.sysmsg(ctx, refusal(platform, status, ebody, err)) end
        u.sysmsg(ctx, "sent to " .. (platform == "kick" and "kick" or "youtube") .. "/" .. target.channel)
    end)
end

-- /hskicklogin: a kick login kept on this device, no heatsync account. `yes` / `no` answer "is that you?"
local function kicklogin(ctx)
    local arg = type(ctx.words[2]) == "string" and string.lower(ctx.words[2]) or ""
    if arg == "yes" or arg == "no" then
        return kickdevice.answer(arg == "yes", function(res, saved)
            if res == "none" then return u.sysmsg(ctx, "nothing to answer · /hskicklogin to log in to kick") end
            if res == "kept" then
                u.sysmsg(ctx, "logged in ✓ — kick: " .. (kickdevice.name() or "?") .. " · no heatsync account needed")
                if not saved then u.sysmsg(ctx, "logged in, but could not save the login: you will need to log in again next time") end
                return
            end
            u.sysmsg(ctx, res == "ended" and "not saved — that kick login was ended. to try again: /hskicklogin"
                or "not saved — but kick could not be reached to end that login. end it at kick.com, then try again: /hskicklogin")
        end)
    end
    if arg ~= "" then return u.sysmsg(ctx, "usage: /hskicklogin · then /hskicklogin yes or /hskicklogin no") end
    pairing.start(ctx, "kick")
end

local function kicklogout(ctx)
    pairing.cancel("kick")
    if kickdevice.waiting_name() then return kickdevice.answer(false, function() u.sysmsg(ctx, "logged out ✓ — kick") end) end
    if not kickdevice.logged_in() then return u.sysmsg(ctx, "not logged in: kick") end
    kickdevice.logout(function(ended)
        u.sysmsg(ctx, ended and "logged out ✓ — kick"
            or "logged out here. kick could not be reached to end the login there — end it at kick.com")
    end)
end

function M.register()
    c2.register_command("/hskick", function(ctx) send(ctx, "kick") end)
    c2.register_command("/hsyt", function(ctx) send(ctx, "yt") end)
    c2.register_command("/hskicklogin", kicklogin)
    c2.register_command("/hskicklogout", kicklogout)
end

return M
