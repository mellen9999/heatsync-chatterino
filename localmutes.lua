-- who you muted, kept on this device (muted.txt) while you're signed out of heatsync: their lines
-- collapse the way an account mute does (mutes.set_local). logged in, a mute lives on your account
-- and anything left here is moved up at login (account_sync.move_local), then it's the account's.
local lf = require("localfile")
local mutes = require("mutes")

local M = {}

local FILE = "muted.txt" -- "name<TAB>platform" per line; platform empty = everywhere
local MAX = 500
local PLATFORMS = { twitch = true, kick = true, youtube = true }

local list, n = {}, 0 -- key "name\tplatform" -> { name, platform }

local function valid_name(s)
    return type(s) == "string" and #s >= 1 and #s <= 50 and string.match(s, "^[%w_%-%.]+$") ~= nil
end

local function key(name, plat) return name .. "\t" .. (plat or "") end

local function apply()
    local rows = {}
    for _, e in pairs(list) do rows[#rows + 1] = { username = e.name, platform = e.platform } end
    mutes.set_local(mutes.parse(rows))
end

local function persist()
    local rows = {}
    for _, e in pairs(list) do rows[#rows + 1] = { e.name, e.platform or "" } end
    table.sort(rows, function(a, b) return a[1] .. a[2] < b[1] .. b[2] end)
    return lf.write(FILE, rows)
end

function M.load()
    list, n = {}, 0
    for _, row in ipairs(lf.read(FILE, MAX)) do
        local name, plat = row[1], row[2] ~= "" and row[2] or nil
        if valid_name(name) and (plat == nil or PLATFORMS[plat]) then
            name = string.lower(name)
            if list[key(name, plat)] == nil then
                list[key(name, plat)] = { name = name, platform = plat }
                n = n + 1
            end
        end
    end
    apply()
end

-- "muted" | "same" | "full" | "bad" | "failed"
function M.add(name, plat)
    if not valid_name(name) or (plat ~= nil and not PLATFORMS[plat]) then return "bad" end
    name = string.lower(name)
    local k = key(name, plat)
    if list[k] then return "same" end
    if n >= MAX then return "full" end
    list[k] = { name = name, platform = plat }
    n = n + 1
    if not persist() then list[k], n = nil, n - 1; return "failed" end
    apply()
    return "muted"
end

-- "unmuted" | "same" | "bad"  (a failed write still unmutes this session: the file keeps the old row)
function M.remove(name, plat)
    if not valid_name(name) then return "bad" end
    local k = key(string.lower(name), plat)
    if not list[k] then return "same" end
    list[k], n = nil, n - 1
    persist()
    apply()
    return "unmuted"
end

-- [{ name, platform }] sorted
function M.list()
    local out = {}
    for _, e in pairs(list) do out[#out + 1] = e end
    table.sort(out, function(a, b) return key(a.name, a.platform) < key(b.name, b.platform) end)
    return out
end

function M.count() return n end

M.load()

return M
