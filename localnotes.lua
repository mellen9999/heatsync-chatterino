-- your notes on people, kept on this device (notes.txt) while you're signed out of heatsync. logged
-- in, a note lives on your account (where the site, extension, desktop app and terminal client read
-- it) and anything left here is moved up at login (account_sync.move_local). keyed by twitch login:
-- naming a person needs no lookup, so a note works with no network at all.
local lf = require("localfile")

local M = {}

local FILE = "notes.txt" -- "login<TAB>note" per line
local MAX = 500
M.NOTE_MAX = 2000        -- the account's own cap

local notes, n = {}, 0

function M.valid_login(s)
    return type(s) == "string" and #s >= 1 and #s <= 25 and string.match(s, "^[%w_]+$") ~= nil
end

local function persist()
    local rows = {}
    for login, text in pairs(notes) do rows[#rows + 1] = { login, text } end
    table.sort(rows, function(a, b) return a[1] < b[1] end)
    return lf.write(FILE, rows)
end

function M.load()
    notes, n = {}, 0
    for _, row in ipairs(lf.read(FILE, MAX)) do
        local login, text = row[1], lf.clean(row[2], M.NOTE_MAX)
        if M.valid_login(login) and text and notes[string.lower(login)] == nil then
            notes[string.lower(login)] = text
            n = n + 1
        end
    end
end

function M.get(login)
    return type(login) == "string" and notes[string.lower(login)] or nil
end

-- "saved" | "cleared" | "same" | "full" | "bad" | "failed" (could not write the file: the note is not kept)
function M.put(login, text)
    if not M.valid_login(login) then return "bad" end
    login = string.lower(login)
    text = lf.clean(text, M.NOTE_MAX)
    local was = notes[login]
    if text == nil then
        if not was then return "same" end
        notes[login], n = nil, n - 1
        if not persist() then notes[login], n = was, n + 1; return "failed" end
        return "cleared"
    end
    if was == text then return "same" end
    if not was and n >= MAX then return "full" end
    notes[login] = text
    if not was then n = n + 1 end
    if not persist() then
        notes[login] = was
        if not was then n = n - 1 end
        return "failed"
    end
    return "saved"
end

-- a note that has reached the account (or never can): off this device
function M.forget(login)
    if type(login) ~= "string" or notes[string.lower(login)] == nil then return false end
    notes[string.lower(login)], n = nil, n - 1
    persist()
    return true
end

-- [{ login, text }] sorted by login
function M.list()
    local out = {}
    for login, text in pairs(notes) do out[#out + 1] = { login = login, text = text } end
    table.sort(out, function(a, b) return a.login < b.login end)
    return out
end

function M.count() return n end

M.load()

return M
