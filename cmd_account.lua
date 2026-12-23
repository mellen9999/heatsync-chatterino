-- the account commands: /hslogin /hslogout /hsnote /hsmute /hsunmute /hsmutelist
-- /hsfollow /hsunfollow, plus the helpers other commands call (emote block sync,
-- the card's note + following lines, pinning). every one that touches the account
-- is a thin layer over account.request — the token never appears here.
--
-- signed out of heatsync, notes, mutes and follows still work: they are kept on this
-- device (localnotes / localmutes / localfollows) and move to the account at login
-- (account_sync.move_local). only pinning needs an identity, and says why.
local net = require("net")
local caps = require("caps")
local account = require("account")
local notice = require("notice")
local pairing = require("pairing")
local sync = require("account_sync")
local inventory = require("inventory")
local senders = require("senders")
local store = require("store")
local nopings = require("nopings")
local userid = require("userid")
local localnotes = require("localnotes")
local localmutes = require("localmutes")
local localfollows = require("localfollows")
local u = require("cmdutil")

local M = {}

local NOTE_MAX = 2000 -- the extension's own cap

-- logged in with a token that can reach your account (notes, mutes, follows live there then)
local function on_account()
    return account.logged_in() and account.has_scope("account") and caps.account == true
end

-- logged in, but this token can't reach the account yet: the device list still works, and says so
local function login_hint()
    if account.logged_in() and not on_account() and caps.account then
        return " · this login can't reach your account yet: run /hslogin again and tick 'account'"
    end
    return ""
end

-- what only a heatsync identity can do: says what, and why
local function need(ctx, what, why)
    return account.require_scope(ctx, "account", what, why)
end

-- ----- login / logout -----
local function logout(ctx)
    pairing.cancel("heatsync") -- a kick login's code (/hskicklogin) is its own
    if not account.logged_in() then
        return u.sysmsg(ctx, "you're not logged in · /hslogin to log in")
    end
    account.logout(function(_, reached)
        u.sysmsg(ctx, reached and "logged out: the login was revoked on heatsync and wiped here"
            or "logged out here, but couldn't reach heatsync to revoke it: do that at heatsync.org/cli")
    end)
end

-- ----- user → heatsync id (public profile lookup) -----
local function resolve_user(ctx, login, cb)
    userid.resolve(login, function(id, why)
        if id then return cb(id) end
        if why == "offline" then
            u.sysmsg(ctx, "couldn't reach heatsync: try again")
        else
            u.sysmsg(ctx, "heatsync doesn't know '" .. login .. "' yet")
        end
    end)
end

local function valid_user(ctx, user, usage)
    if not u.is_valid_name(user) then
        u.sysmsg(ctx, usage)
        return nil
    end
    return string.lower(user)
end

-- ----- notes -----
-- a note is kept on this device while you're signed out, and on your account when you're logged in
-- (any left on the device are moved up at login). showing one reads the account's first, then the device's.
local function say_note(ctx, login, note)
    u.sysmsg(ctx, "note on " .. login .. ": " .. note)
end

local function no_note(ctx, login)
    u.sysmsg(ctx, "no note on " .. login .. " yet · /hsnote " .. login .. " <text> to add one")
end

local keep_note_here -- below

local function show_note(ctx, login, id)
    local mine = localnotes.get(login)
    account.request("Get", "/user-notes/" .. id, nil, function(data, err, status, ebody)
        if type(data) ~= "table" then
            if mine then return say_note(ctx, login, mine) end
            return u.sysmsg(ctx, account.explain(status, ebody, err, { [404] = "heatsync doesn't know '" .. login .. "' yet" }))
        end
        local note = net.safe_text(data.note, NOTE_MAX)
        if note and note ~= "" then
            say_note(ctx, login, note)
        elseif mine then
            say_note(ctx, login, mine)
        else
            no_note(ctx, login)
        end
    end)
end

-- file `text` on the account ("" clears it). a device copy is dropped once the account holds the answer;
-- when heatsync can't be reached the note is kept on the device and moves up when it can
local function put_note(ctx, login, id, text)
    account.request("Put", "/user-notes/" .. id, { note = text }, function(data, err, status, ebody)
        if type(data) ~= "table" then
            if status == nil and err ~= "unsupported method" then return keep_note_here(ctx, login, text) end
            return u.sysmsg(ctx, account.explain(status, ebody, err, {
                [400] = "notes are for other people, not yourself",
                [404] = "heatsync doesn't know '" .. login .. "' yet",
            }))
        end
        localnotes.forget(login)
        net.note_wall(net.iso_to_ms(data.updated_at))
        u.sysmsg(ctx, text == "" and ("note on " .. login .. " cleared") or ("note on " .. login .. " saved"))
    end)
end

local NOTE_SAYS = {
    full = "you hold the most notes this device keeps (500): clear one with /hsnote <user> -",
    failed = "couldn't save that note: chatterino's plugin data folder isn't writable",
}

-- the note goes on this device: signed out that is where it lives, and logged in it is where a note
-- waits when heatsync can't be reached
keep_note_here = function(ctx, login, text)
    local done = localnotes.put(login, text)
    if NOTE_SAYS[done] then return u.sysmsg(ctx, NOTE_SAYS[done]) end
    if text == "" then
        return u.sysmsg(ctx, done == "cleared" and ("note on " .. login .. " cleared here") or ("no note on " .. login .. " here"))
    end
    if account.logged_in() then
        return u.sysmsg(ctx, "note on " .. login .. " saved on this device: couldn't reach heatsync, so it moves to your account when it can" .. login_hint())
    end
    u.sysmsg(ctx, "note on " .. login .. " saved on this device · /hslogin and it follows you to every heatsync app")
end

local function note_command(ctx)
    local user = ctx.words[2]
    local login = valid_user(ctx, user, "usage: /hsnote <user> [text] · no text shows the note · /hsnote <user> - clears it")
    if not login then return end
    local parts = {}
    for i = 3, #ctx.words do parts[#parts + 1] = ctx.words[i] end
    local text = table.concat(parts, " ")
    if #text > NOTE_MAX then
        return u.sysmsg(ctx, "that note is too long (max " .. NOTE_MAX .. " characters)")
    end
    if login == senders.own_login or account.name() and string.lower(account.name()) == login then
        return u.sysmsg(ctx, "notes are for other people, not yourself")
    end
    local acct = on_account()
    if text == "" then
        if not acct then
            local mine = localnotes.get(login)
            if mine then return say_note(ctx, login, mine) end
            return no_note(ctx, login)
        end
        return resolve_user(ctx, login, function(id) show_note(ctx, login, id) end)
    end
    local body = text == "-" and "" or text
    if not acct then return keep_note_here(ctx, login, body) end
    userid.resolve(login, function(id, why)
        if id then return put_note(ctx, login, id, body) end
        if why == "offline" then return keep_note_here(ctx, login, body) end
        u.sysmsg(ctx, "heatsync doesn't know '" .. login .. "' yet")
    end)
end

-- what the card shows under a name: your note and whether you follow them. logged in that is the
-- account's; signed out it is this device's. `id` is the card's heatsync user id, `shadow` = heatsync
-- only knows them from twitch (no account-side note or follow for them).
function M.card_extras(channel, login, id, shadow)
    local ctx = { channel = channel }
    if not on_account() then
        local mine = localnotes.get(login)
        if mine then u.sysmsg(ctx, "note: " .. u.preview(mine, 200)) end
        if id then
            local sid = type(id) == "number" and string.format("%d", id) or tostring(id)
            u.sysmsg(ctx, localfollows.has(sid) and ("following " .. login)
                or ("not following " .. login .. " · /hsfollow " .. login))
        end
        return
    end
    if shadow or not id then return end
    if id == account.user_id() then return end
    account.request("Get", "/user-notes/" .. string.format("%d", id), nil, function(data)
        local note = type(data) == "table" and net.safe_text(data.note, NOTE_MAX) or nil
        if note and note ~= "" then u.sysmsg(ctx, "note: " .. u.preview(note, 200)) end
    end)
    sync.get_following(function(ids)
        if not ids then return end
        u.sysmsg(ctx, ids[string.format("%d", id)] and ("following " .. login)
            or ("not following " .. login .. " · /hsfollow " .. login))
    end)
end

-- ----- mutes -----
local PLAT = { twitch = "twitch", tw = "twitch", kick = "kick", youtube = "youtube", yt = "youtube", all = false }

local function parse_mute_args(ctx, usage)
    local name = ctx.words[2]
    if type(name) ~= "string" or name == "" or #name > 50 or not string.match(name, "^[%w_%-%.]+$") then
        u.sysmsg(ctx, usage)
        return nil
    end
    local plat = nil
    local p = ctx.words[3]
    if p ~= nil and p ~= "" then
        plat = PLAT[string.lower(p)]
        if plat == nil then
            u.sysmsg(ctx, usage)
            return nil
        end
    end
    return string.lower(name), plat or nil
end

local MUTE_SAYS = {
    full = "you hold the most mutes this device keeps (500): /hsunmute one first",
    failed = "couldn't save that mute: chatterino's plugin data folder isn't writable",
}

local function mute_where(plat) return plat and (" on " .. plat) or " everywhere" end

local function mute_command(ctx)
    local usage = "usage: /hsmute <user> [twitch|kick|yt] · no platform mutes them everywhere"
    local name, plat = parse_mute_args(ctx, usage)
    if not name then return end
    if name == senders.own_login then return u.sysmsg(ctx, "you can't mute yourself") end
    local undo = " · their lines collapse · /hsunmute " .. name .. " to undo"
    -- on this device: signed out that is where a mute lives, and logged in it is where one waits when
    -- heatsync can't be reached (it moves to the account when it can)
    local function keep_here(tail)
        local done = localmutes.add(name, plat)
        if MUTE_SAYS[done] then return u.sysmsg(ctx, MUTE_SAYS[done]) end
        sync.local_mutes_changed()
        -- collapsing a line is a nightly-build feature (render.lua); an older build keeps the list for when it can
        local build = caps.tier == 2 and "" or (" · this chatterino build (" .. caps.name() .. ") can't collapse lines yet: needs a nightly")
        u.sysmsg(ctx, (done == "same" and "already muted " or "muted ") .. name .. mute_where(plat) .. " on this device" .. undo .. build .. tail)
    end
    if not on_account() then
        return keep_here(" · /hslogin and it follows you to every heatsync app" .. login_hint())
    end
    account.request("Post", "/mutes", { username = name, platform = plat }, function(data, err, status, ebody)
        if type(data) ~= "table" then
            if status == nil and err ~= "unsupported method" then
                return keep_here(" · couldn't reach heatsync, so it moves to your account when it can")
            end
            return u.sysmsg(ctx, account.explain(status, ebody, err))
        end
        if localmutes.remove(name, plat) == "unmuted" then sync.local_mutes_changed() end
        u.sysmsg(ctx, "muted " .. name .. mute_where(plat) .. undo)
        sync.mute_changed()
    end)
end

local function unmute_command(ctx)
    local usage = "usage: /hsunmute <user> [twitch|kick|yt]"
    local name, plat = parse_mute_args(ctx, usage)
    if not name then return end
    local was = localmutes.remove(name, plat) == "unmuted"
    if was then sync.local_mutes_changed() end
    local said = "unmuted " .. name .. " · new lines show normally (collapsed ones stay collapsed)"
    if not on_account() then
        return u.sysmsg(ctx, was and said or (name .. " wasn't muted" .. login_hint()))
    end
    local path = "/mutes/" .. net.percent_encode(name) .. (plat and ("?platform=" .. plat) or "")
    account.request("Delete", path, nil, function(data, err, status, ebody)
        if type(data) ~= "table" then
            if status == 404 then return u.sysmsg(ctx, was and said or (name .. " wasn't muted")) end
            return u.sysmsg(ctx, (was and "unmuted here, but your account didn't take it: " or "") ..
                account.explain(status, ebody, err))
        end
        u.sysmsg(ctx, said)
        sync.mute_changed()
    end)
end

local function mute_names(list, out, seen)
    for _, e in ipairs(list) do
        local nm = net.safe_text(e.username, 40)
        if nm then
            local tag = nm .. ((type(e.platform) == "string" and PLAT[e.platform]) and ("@" .. e.platform) or "")
            if not seen[tag] then seen[tag] = true; out[#out + 1] = tag end
        end
    end
end

local function mutelist_command(ctx)
    local mine = {}
    for _, e in ipairs(localmutes.list()) do mine[#mine + 1] = { username = e.name, platform = e.platform } end
    local function show(names)
        if #names == 0 then return u.sysmsg(ctx, "nobody muted · /hsmute <user>") end
        local shown = {}
        for i = 1, math.min(#names, 30) do shown[i] = names[i] end
        u.sysmsg(ctx, tostring(#names) .. " muted: " .. table.concat(shown, " ") ..
            (#names > #shown and (" … +" .. tostring(#names - #shown)) or ""))
    end
    if not on_account() then
        local names = {}
        mute_names(mine, names, {})
        return show(names)
    end
    account.request("Get", "/mutes", nil, function(data, err, status, ebody)
        local list = type(data) == "table" and data.mutes or nil
        if type(list) ~= "table" then return u.sysmsg(ctx, account.explain(status, ebody, err)) end
        local names, seen = {}, {}
        local rows = {}
        for i = 1, #list do if type(list[i]) == "table" then rows[#rows + 1] = list[i] end end
        mute_names(rows, names, seen)
        mute_names(mine, names, seen)
        show(names)
    end)
end

-- ----- no-pings -----
-- local first (works logged out, and is the whole truth then); logged in it is also filed on your
-- account, where the site, extension, desktop app and terminal client honour it. needs a platform:
-- the server keys a person by platform + name, and the plugin only builds the kick/youtube lines.
local function noping_args(ctx, usage)
    local name = ctx.words[2]
    local plat = ctx.words[3] and nopings.PLATFORMS[string.lower(ctx.words[3])]
    if not nopings.valid_name(name) or not plat then
        u.sysmsg(ctx, usage)
        return nil
    end
    return string.lower(name), plat
end

local TW_NOTE = " · a twitch ping is chatterino's own: silence it in chatterino's highlight settings"

local function noping_command(ctx)
    local name, plat = noping_args(ctx, "usage: /hsnoping <user> <twitch|kick|yt> · their lines stay, but never ping you")
    if not name then return end
    if name == senders.own_login then return u.sysmsg(ctx, "you can't no-ping yourself") end
    local fresh = nopings.add(plat, name)
    local tail = plat == "twitch" and TW_NOTE or ""
    if not (account.logged_in() and account.has_scope("account")) then
        return u.sysmsg(ctx, (fresh and "no pings from " or "already no pings from ") .. name .. " on " .. plat ..
            " · /hsunnoping " .. name .. " " .. plat .. " to undo" .. tail)
    end
    account.request("Post", "/ping-ignores", { username = name, platform = plat }, function(data, err, status, ebody)
        if type(data) ~= "table" then
            return u.sysmsg(ctx, "no pings from " .. name .. " on " .. plat .. " here, but your account didn't take it: " ..
                account.explain(status, ebody, err, { [409] = "your no-pings list is full" }))
        end
        u.sysmsg(ctx, "no pings from " .. name .. " on " .. plat .. " · /hsunnoping " .. name .. " " .. plat .. " to undo" .. tail)
        sync.nopings_changed()
    end)
end

local function unnoping_command(ctx)
    local name, plat = noping_args(ctx, "usage: /hsunnoping <user> <twitch|kick|yt>")
    if not name then return end
    local was = nopings.remove(plat, name)
    if not (account.logged_in() and account.has_scope("account")) then
        return u.sysmsg(ctx, was and (name .. " can ping you again on " .. plat) or (name .. " wasn't on your no-pings list here"))
    end
    account.request("Delete", "/ping-ignores/" .. net.percent_encode(name) .. "?platform=" .. plat, nil, function(data, err, status, ebody)
        if type(data) ~= "table" then
            if status == 404 and was then return u.sysmsg(ctx, name .. " can ping you again on " .. plat) end
            return u.sysmsg(ctx, account.explain(status, ebody, err, { [404] = name .. " wasn't on your no-pings list" }))
        end
        u.sysmsg(ctx, name .. " can ping you again on " .. plat)
        sync.nopings_changed()
    end)
end

local function nopinglist_command(ctx)
    local names = nopings.names()
    if #names == 0 then return u.sysmsg(ctx, "no no-pings · /hsnoping <user> <twitch|kick|yt>") end
    local shown = {}
    for i = 1, math.min(#names, 30) do shown[i] = names[i] end
    u.sysmsg(ctx, tostring(#names) .. " no-pings: " .. table.concat(shown, " ") ..
        (#names > #shown and (" … +" .. tostring(#names - #shown)) or ""))
end

-- ----- follow -----
-- signed out: kept on this device by heatsync id, the way the site, the extension and the terminal
-- client keep a signed-out person's follows, and moved to the account at login. a typed name is
-- looked up on the site's public lookup (no token).
local FOLLOW_SAYS = {
    full = "you follow the most people this device keeps (200): /hsunfollow one first",
    failed = "couldn't save that follow: chatterino's plugin data folder isn't writable",
}

local function follow_local(ctx, login)
    userid.lookup(login, function(id, name_or_why)
        local name = name_or_why
        if not id then
            return u.sysmsg(ctx, name_or_why == "offline" and "couldn't reach heatsync: try again"
                or ("couldn't find '" .. login .. "' on twitch or heatsync"))
        end
        local done = localfollows.add(id, name)
        if FOLLOW_SAYS[done] then return u.sysmsg(ctx, FOLLOW_SAYS[done]) end
        if done == "same" then return u.sysmsg(ctx, "already following " .. login) end
        u.sysmsg(ctx, "following " .. login .. " on this device · /hslogin and it moves to your account" .. login_hint())
    end)
end

local function unfollow_local(ctx, login)
    local e = localfollows.named(login)
    if e and localfollows.remove(e.id) then return u.sysmsg(ctx, "unfollowed " .. login) end
    u.sysmsg(ctx, "not following " .. login .. " on this device" .. login_hint())
end

local function follow_command(ctx, verb)
    local usage = "usage: /hs" .. (verb == "Post" and "follow" or "unfollow") .. " <user>"
    local login = valid_user(ctx, ctx.words[2], usage)
    if not login then return end
    if not on_account() then
        if verb == "Post" then return follow_local(ctx, login) end
        return unfollow_local(ctx, login)
    end
    resolve_user(ctx, login, function(id)
        local sid = string.format("%d", id)
        local path = "/follow/" .. sid
        account.request(verb, path, verb == "Post" and {} or nil, function(data, err, status, ebody)
            if type(data) ~= "table" then
                return u.sysmsg(ctx, account.explain(status, ebody, err, {
                    [409] = verb == "Post" and ("already following " .. login) or ("not following " .. login),
                    [400] = "you can't follow yourself",
                    [404] = verb == "Post" and ("heatsync doesn't know '" .. login .. "' yet")
                        or (login .. " isn't someone you follow"),
                }))
            end
            localfollows.remove(sid)
            sync.set_following(id, verb == "Post")
            u.sysmsg(ctx, verb == "Post" and ("following " .. login .. " on heatsync") or ("unfollowed " .. login))
        end)
    end)
end

-- ----- emote block sync (called by /hsblock, /hsunblock, the right-click menu) -----
local function acct_ready()
    return on_account()
end

-- a local block just happened: also block it on the account when we can say which
-- emote it is. says what happened either way (only when logged in).
function M.sync_block(channel, name, hash)
    if not acct_ready() then return end
    local ctx = { channel = channel }
    account.request("Post", "/emote-blocks", { emote_hash = hash }, function(data, err, status, ebody)
        -- 409 = the account already holds this block: it is blocked, that is the answer
        if type(data) ~= "table" and status ~= 409 then
            return u.sysmsg(ctx, notice.say("block", status or 0, name))
        end
        store.add_hash_block(hash)
        u.sysmsg(ctx, notice.say("block", 200, name))
    end)
end

-- returns true when the account path will do the talking (it holds a block on
-- that emote), so the caller doesn't also say "wasn't blocked".
function M.sync_unblock(channel, name, was_local, hash)
    if not acct_ready() then return false end
    if not hash or not store.is_hash_blocked(hash) then return false end
    local ctx = { channel = channel }
    account.request("Delete", "/emote-blocks/" .. net.percent_encode(hash), nil, function(data, err, status, ebody)
        if type(data) ~= "table" and status ~= 404 then
            return u.sysmsg(ctx, notice.say("unblock", status or 0, name))
        end
        store.remove_hash_block(hash)
        u.sysmsg(ctx, notice.say("unblock", 200, name))
    end)
    return not was_local
end

-- ----- pin -----
local PIN_ERR = {
    [403] = "you're not a moderator here",
    [409] = "too new: try again in a few seconds",
    [404] = "heatsync can't find that channel or message",
    [503] = "pinning isn't available right now: try again soon",
}

local function chan_ok(c) return type(c) == "string" and #c >= 1 and #c <= 60 and string.match(c, "^[%w_%-]+$") ~= nil end
local function id_ok(i) return type(i) == "string" and #i >= 1 and #i <= 80 and string.match(i, "^[%w_%-]+$") ~= nil end

function M.can_pin() return acct_ready() end

local PIN_WHY = "everyone in the channel sees a pin, so heatsync has to know you moderate it"

function M.pin_message(channel, platform, chan, message_id)
    local ctx = { channel = channel }
    if not need(ctx, "pinning a message", PIN_WHY) then return end
    chan = type(chan) == "string" and string.lower(chan) or nil
    if (platform ~= "twitch" and platform ~= "kick") or not chan_ok(chan) or not id_ok(message_id) then
        return u.sysmsg(ctx, "can't pin that message")
    end
    account.request("Post", "/pin", { platform = platform, channel = chan, message_id = message_id },
        function(data, err, status, ebody)
            if type(data) ~= "table" then return u.sysmsg(ctx, account.explain(status, ebody, err, PIN_ERR)) end
            u.sysmsg(ctx, "pinned that message in #" .. chan)
        end)
end

-- /hspin clear [kick:<slug>]  (this tab's twitch pin by default)
function M.pin_clear(ctx)
    if not need(ctx, "clearing a pin", PIN_WHY) then return end
    local platform, chan = "twitch", nil
    local arg = ctx.words[3]
    if type(arg) == "string" and arg ~= "" then
        local k = string.match(string.lower(arg), "^kick:([%w_%-]+)$")
        if not k then return u.sysmsg(ctx, "usage: /hspin clear · /hspin clear kick:<slug>") end
        platform, chan = "kick", k
    else
        pcall(function() chan = string.lower(ctx.channel:get_name()) end)
    end
    if not chan_ok(chan) then return u.sysmsg(ctx, "open a twitch channel first, or /hspin clear kick:<slug>") end
    account.request("Delete", "/pin?platform=" .. platform .. "&channel=" .. net.percent_encode(chan), nil,
        function(data, err, status, ebody)
            if type(data) ~= "table" then return u.sysmsg(ctx, account.explain(status, ebody, err, PIN_ERR)) end
            u.sysmsg(ctx, "pin cleared in #" .. chan)
        end)
end

-- ----- register -----
function M.register()
    c2.register_command("/hslogin", function(ctx)
        local n = account.take_notice()
        if n then u.sysmsg(ctx, n) end
        pairing.start(ctx)
    end)
    c2.register_command("/hslogout", logout)
    c2.register_command("/hsnote", note_command)
    c2.register_command("/hsmute", mute_command)
    c2.register_command("/hsunmute", unmute_command)
    c2.register_command("/hsmutelist", mutelist_command)
    c2.register_command("/hsnoping", noping_command)
    c2.register_command("/hsunnoping", unnoping_command)
    c2.register_command("/hsnopinglist", nopinglist_command)
    c2.register_command("/hsfollow", function(ctx) follow_command(ctx, "Post") end)
    c2.register_command("/hsunfollow", function(ctx) follow_command(ctx, "Delete") end)
end

return M
