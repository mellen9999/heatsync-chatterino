-- the no-pings list: people whose lines still show but never ping you (site: /api/cli/ping-ignores,
-- the same list the site, extension, desktop app and terminal client keep).
--
-- two lists, one answer. yours-on-this-machine (nopings.txt, /hsnoping) is the whole truth logged out;
-- logged in, the account's list is read too (account_sync) and never written to disk. the account never
-- takes anything away from the local list.
--
-- what it can stop: the highlight on merged kick/youtube lines (mention.fields), which the plugin
-- builds itself. a twitch line's ping (sound, flash, the mentions tab) fires inside chatterino before a
-- plugin sees the line, so a twitch entry is kept (and synced to your account, where the other
-- clients honour it) but chatterino's own highlight blacklist is the only thing that silences it here.
local net = require("net")

local M = {}

local FILE = "nopings.txt" -- one "platform<TAB>username" per line
local MAX = 500            -- the server's own cap
local PLATFORMS = { twitch = "twitch", tw = "twitch", kick = "kick", youtube = "youtube", yt = "youtube" }

M.PLATFORMS = PLATFORMS

local mine = { twitch = {}, kick = {}, youtube = {} }
local acct = { twitch = {}, kick = {}, youtube = {} }
local mine_n = 0

local function valid_name(s)
    return type(s) == "string" and #s >= 1 and #s <= 32 and string.match(s, "^[%w_%-]+$") ~= nil
end
M.valid_name = valid_name

local function persist()
    local rows = {}
    for plat, set in pairs(mine) do
        for name in pairs(set) do rows[#rows + 1] = plat .. "\t" .. name end
    end
    table.sort(rows)
    net.write_data(FILE, table.concat(rows, "\n"))
end

function M.load()
    mine = { twitch = {}, kick = {}, youtube = {} }
    mine_n = 0
    local raw = net.read_data(FILE)
    if type(raw) ~= "string" then return end
    for plat, name in string.gmatch(raw, "([^\t\r\n]+)\t([^\t\r\n]+)") do
        if mine[plat] and valid_name(name) and mine_n < MAX and not mine[plat][string.lower(name)] then
            mine[plat][string.lower(name)] = true
            mine_n = mine_n + 1
        end
    end
end

-- is `username` on `platform` ("twitch" | "kick" | "youtube") on either list
function M.is(platform, username)
    if type(username) ~= "string" then return false end
    local name = string.lower(username)
    local m, a = mine[platform], acct[platform]
    return (m ~= nil and m[name] == true) or (a ~= nil and a[name] == true)
end

-- add / remove on this machine. false = nothing changed (already there / not there / full)
function M.add(platform, username)
    if not mine[platform] or not valid_name(username) or mine_n >= MAX then return false end
    local name = string.lower(username)
    if mine[platform][name] then return false end
    mine[platform][name] = true
    mine_n = mine_n + 1
    persist()
    return true
end

function M.remove(platform, username)
    if not mine[platform] or type(username) ~= "string" then return false end
    local name = string.lower(username)
    if not mine[platform][name] then return false end
    mine[platform][name] = nil
    mine_n = mine_n - 1
    persist()
    return true
end

-- the account's list (GET /api/cli/ping-ignores → { ignores = [{ username, platform }] }); nil clears it
function M.set_account(list)
    acct = { twitch = {}, kick = {}, youtube = {} }
    local n = 0
    if type(list) == "table" then
        for i = 1, math.min(#list, MAX) do
            local e = list[i]
            local p = type(e) == "table" and type(e.platform) == "string" and PLATFORMS[string.lower(e.platform)] or nil
            if p and valid_name(e.username) then
                acct[p][string.lower(e.username)] = true
                n = n + 1
            end
        end
    end
    return n
end

function M.count()
    local a = 0
    for _, set in pairs(acct) do for _ in pairs(set) do a = a + 1 end end
    return mine_n, a
end

-- the names, for /hsnopinglist: "name@platform"
function M.names()
    local out = {}
    for _, src in ipairs({ mine, acct }) do
        for plat, set in pairs(src) do
            for name in pairs(set) do out[name .. "@" .. plat] = true end
        end
    end
    local list = {}
    for k in pairs(out) do list[#list + 1] = k end
    table.sort(list)
    return list
end

M.load()

return M
