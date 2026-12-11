-- who you follow, kept on this device (follows.txt) while you're signed out of heatsync: the same
-- list the site, the extension and the terminal client keep, by heatsync id (200 at most, one id
-- grammar). at login each one is moved to the account, one at a time (account_sync.move_local).
local lf = require("localfile")

local M = {}

local FILE = "follows.txt" -- "id<TAB>name" per line
M.CAP = 200

local list, n = {}, 0 -- array of { id, name }

-- an id the follow route takes: twitch digits, kick_<digits>, a heatsync user id
function M.plain_id(id)
    return type(id) == "string" and #id >= 1 and #id <= 50 and string.match(id, "^[%w_%-]+$") ~= nil
end

local function index_of(id)
    for i, e in ipairs(list) do if e.id == id then return i end end
    return nil
end

local function persist()
    local rows = {}
    for i, e in ipairs(list) do rows[i] = { e.id, e.name } end
    return lf.write(FILE, rows)
end

function M.load()
    list, n = {}, 0
    for _, row in ipairs(lf.read(FILE, M.CAP)) do
        local id = row[1]
        if M.plain_id(id) and not index_of(id) then
            list[#list + 1] = { id = id, name = lf.clean(row[2], 100) or "" }
            n = #list
        end
    end
end

function M.has(id) return index_of(id) ~= nil end

-- the entry followed under this name, any case
function M.named(name)
    if type(name) ~= "string" or name == "" then return nil end
    name = string.lower((string.gsub(name, "^@", "")))
    for _, e in ipairs(list) do
        if e.name ~= "" and string.lower(e.name) == name then return e end
    end
    return nil
end

-- "followed" | "same" | "full" | "bad" | "failed"
function M.add(id, name)
    if not M.plain_id(id) then return "bad" end
    if index_of(id) then return "same" end
    if n >= M.CAP then return "full" end
    list[#list + 1] = { id = id, name = lf.clean(name, 100) or "" }
    n = #list
    if not persist() then list[#list] = nil; n = #list; return "failed" end
    return "followed"
end

-- true when it was there
function M.remove(id)
    local i = index_of(id)
    if not i then return false end
    table.remove(list, i)
    n = #list
    persist()
    return true
end

function M.list()
    local out = {}
    for i, e in ipairs(list) do out[i] = e end
    return out
end

function M.count() return n end

M.load()

return M
