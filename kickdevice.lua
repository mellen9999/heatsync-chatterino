-- a kick login that lives on this device and nowhere else: no heatsync account. the pairing (pairing.lua) hands
-- the plugin kick's own token once; heatsync keeps no copy. it is kept in kicklogin.txt in the plugin's data
-- folder (plain text, like any chat client's token), sent only to kick's chat api (net.kick_request), and
-- renewed through heatsync.org/api/cli/platform/refresh, which swaps the refresh token and stores nothing.
-- the same life the terminal and the desktop app give this login: renewed shortly before it ends and once
-- after kick turns it down, ended at kick on logout, dropped in plain words when it can no longer be renewed.
-- tokens are never logged or printed (net.add_secret scrubs them from every log line and system message).
local net = require("net")
local lf = require("localfile")
local u = require("cmdutil")

local M = {}

local FILE = "kicklogin.txt"
local TOKEN_MAX = 2048
local RENEW_AHEAD_MS = 600 * 1000
local KICK_REVOKE = "https://id.kick.com/oauth/revoke"
local REFRESH_URL = net.ORIGIN .. "/api/cli/platform/refresh"

M.AGAIN = "your kick login ended — log in again: /hskicklogin"

local st = nil          -- { user, access, refresh, expires_ms, exp_mono }
local held = nil        -- a login that came back and waits for "is that you?": memory only, never on disk
local renewing = nil    -- the callbacks waiting on a renewal in flight

local function token_ok(t)
    return type(t) == "string" and #t >= 8 and #t <= TOKEN_MAX and not string.find(t, "[%c%s]")
end

local function secrets(h, add)
    for _, t in ipairs({ h.access or "", h.refresh or "" }) do
        if add then net.add_secret(t) else net.drop_secret(t) end
    end
end

local function now_exp(expires_in)
    local n = tonumber(expires_in)
    if not n or n ~= n or n < 1 or n > 315360000 then return nil, nil end
    local wall = net.wall_ms()
    return wall and (wall + n * 1000) or nil, net.now() + n
end

local function save()
    if not st then return true end
    local rows = {
        { "user", st.user or "" },
        { "access", st.access },
        { "refresh", st.refresh or "" },
        { "expires_ms", st.expires_ms and string.format("%d", math.floor(st.expires_ms)) or "" },
    }
    return lf.write(FILE, rows)
end

local function wipe() return lf.write(FILE, {}) end

function M.logged_in() return st ~= nil end
function M.name() return st and st.user ~= "" and st.user or nil end
function M.token() return st and st.access or nil end
function M.waiting_name() return held and (held.user ~= "" and held.user or "?") or nil end

function M.load()
    local kv = {}
    for _, row in ipairs(lf.read(FILE, 8)) do kv[row[1] or ""] = row[2] or "" end
    if not token_ok(kv.access) then
        if kv.access then net.log_warn("kick login file unreadable; ignoring it") end
        return
    end
    st = {
        user = lf.clean(kv.user, 60) or "",
        access = kv.access,
        refresh = token_ok(kv.refresh) and kv.refresh or nil,
        expires_ms = tonumber(kv.expires_ms),
    }
    secrets(st, true)
end

-- end the login here: memory, file, the scrub. `why` (optional) is said once.
local function drop(why)
    if not st then return end
    local gone = st
    st = nil
    secrets(gone, false)
    if not wipe() then net.log_warn("could not clear the kick login file") end
    if why then u.notify(why) end
end

-- end a login at kick: the refresh token first (it can mint more), then the access token. cb(true) only when kick
-- took every token this login holds. kick answers 200 for any token it is asked to forget, so only a 200 counts.
local function revoke(h, cb)
    local function one(token, hint, next_cb)
        if not token_ok(token) then return next_cb(true) end
        local t = net.percent_encode(token)
        local form = "token=" .. t .. "&token_hint_type=" .. hint
        net.post_form(KICK_REVOKE .. "?" .. form, form, function(_, err, status)
            next_cb(err == nil and status ~= nil and status >= 200 and status < 300)
        end)
    end
    one(h.refresh, "refresh_token", function(a)
        one(h.access, "access_token", function(b) cb(a and b) end)
    end)
end

-- ===== the login that came back from the pairing =====

-- the pairing's grant: kick's own login, parked until the person says it is theirs. false = not a kick login.
function M.hold(g)
    if type(g) ~= "table" or g.platform ~= "kick" or not token_ok(g.access_token) then return false end
    local expires_ms, exp_mono = now_exp(g.expires_in)
    local old = held
    held = {
        user = string.lower(lf.clean(g.login, 60) or ""),
        access = g.access_token,
        refresh = token_ok(g.refresh_token) and g.refresh_token or nil,
        expires_ms = expires_ms,
        exp_mono = exp_mono,
    }
    secrets(held, true)
    if old then revoke(old, function() secrets(old, false) end) end -- a second login asked before the first was answered
    return true
end

-- "is that you?": yes keeps it (cb("kept", saved)), no ends it at kick and keeps nothing (cb("ended") or cb("local"))
function M.answer(yes, cb)
    local h = held
    if not h then return cb("none") end
    held = nil
    if yes then
        local old = st
        st = { user = h.user, access = h.access, refresh = h.refresh, expires_ms = h.expires_ms, exp_mono = h.exp_mono }
        local saved = save()
        if old and old.access ~= h.access then revoke(old, function() secrets(old, false) end) end
        return cb("kept", saved)
    end
    revoke(h, function(ended)
        secrets(h, false)
        cb(ended and "ended" or "local")
    end)
end

function M.logout(cb)
    local gone = st
    if not gone then return cb(nil) end
    st = nil
    if not wipe() then net.log_warn("could not clear the kick login file") end
    revoke(gone, function(ended)
        secrets(gone, false)
        cb(ended)
    end)
end

-- ===== renewal =====

local function due()
    if not st then return false end
    local wall = net.wall_ms()
    if st.expires_ms and wall then return st.expires_ms - wall < RENEW_AHEAD_MS end
    if st.exp_mono then return net.now() >= st.exp_mono - RENEW_AHEAD_MS / 1000 end
    return false -- an end that is not known is never "due": a 401 still renews
end

local function finish(list, ok, why)
    for _, fn in ipairs(list) do
        local good, err = pcall(fn, ok, why)
        if not good then net.log_warn("kick login callback failed: " .. tostring(err)) end
    end
end

-- swap the refresh token for fresh ones at heatsync (which keeps nothing). cb(true) or cb(false, "ended" | "down").
-- "ended" = kick refused the login for good, or there is nothing to renew with. "down" = no word: keep it, ask later.
local function renew(cb)
    if renewing then renewing[#renewing + 1] = cb; return end
    if not st then return cb(false, "ended") end
    if not st.refresh then
        drop(M.AGAIN)
        return cb(false, "ended")
    end
    local used = st
    renewing = { cb }
    net.post_json(REFRESH_URL, { platform = "kick", refresh_token = used.refresh }, 10000, function(data, _, status, ebody)
        local list = renewing
        renewing = nil
        if st ~= used then return finish(list, false, "ended") end -- logged out while asking
        if type(data) == "table" and token_ok(data.access_token) then
            local old_a, old_r = used.access, used.refresh
            st.access = data.access_token
            -- kick rotates its refresh token; a platform that does not leaves the one held good
            if token_ok(data.refresh_token) then st.refresh = data.refresh_token end
            st.expires_ms, st.exp_mono = now_exp(data.expires_in)
            net.drop_secret(old_a)
            if old_r ~= st.refresh then net.drop_secret(old_r) end
            secrets(st, true)
            if not save() then u.notify("couldn't save your renewed kick login — you may need to log in again next time") end
            return finish(list, true)
        end
        -- only kick turning the login down ends it; heatsync or kick not answering is not the person's fault
        if status == 401 and type(ebody) == "table" and ebody.error_code == "refresh_refused" then
            drop(M.AGAIN)
            return finish(list, false, "ended")
        end
        finish(list, false, "down")
    end)
end

-- the token to use now, renewed first when it is near its end. cb(token) or cb(nil, "none" | "ended" | "down")
function M.access(cb)
    if not st then return cb(nil, "none") end
    if not due() then return cb(st.access) end
    renew(function(ok, why)
        if ok and st then return cb(st.access) end
        -- not renewed but not over: the token held may still work, and kick says if it does not
        if why == "down" and st then return cb(st.access) end
        cb(nil, why or "ended")
    end)
end

-- kick turned `used` down (a 401): renew once. cb(true) = a fresh token is held (M.token()), cb(false, "ended" | "down")
function M.refused(used, cb)
    if not st then return cb(false, "ended") end
    if st.access ~= used then return cb(true) end -- already renewed since
    renew(cb)
end

function M.status_line()
    if held then return "kick login: waiting for your answer · /hskicklogin yes or /hskicklogin no" end
    if not st then return "kick login: none (/hskicklogin · no heatsync account needed)" end
    return "kick login: " .. (M.name() or "signed in") .. " · kept on this device, no heatsync account"
end

return M
