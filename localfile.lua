-- the small tab-separated files the plugin keeps on this device for what needs no heatsync login:
-- notes, mutes, follows (and the no-pings list, which predates this). one row per line, fields
-- split on tab. a hostile or damaged file reads as fewer rows, never as an error, and a write says
-- whether it really landed so a command can say so instead of pretending.
local net = require("net")

local M = {}

local MAX_BYTES = 1024 * 1024 -- past this the file is not ours: it reads as empty

-- one clean line of text: control characters (a tab or newline would split the file) become spaces,
-- trimmed, cut to `max` characters. nil when nothing is left
function M.clean(s, max)
    local t = net.safe_text(s, max)
    if not t then return nil end
    t = string.match(t, "^%s*(.-)%s*$")
    if t == "" then return nil end
    return t
end

-- every row of `file` as an array of fields, at most `max_rows`. a blank line is skipped
function M.read(file, max_rows)
    local raw = net.read_data(file)
    if type(raw) ~= "string" or raw == "" or #raw > MAX_BYTES then return {} end
    local rows = {}
    for line in string.gmatch(raw, "[^\r\n]+") do
        if #rows >= max_rows then break end
        local fields = {}
        for f in string.gmatch(line .. "\t", "([^\t]*)\t") do fields[#fields + 1] = f end
        rows[#rows + 1] = fields
    end
    return rows
end

-- write `rows` (arrays of strings) to `file`. true only when the file was opened, written and closed
function M.write(file, rows)
    local lines = {}
    for i, row in ipairs(rows) do lines[i] = table.concat(row, "\t") end
    local body = #lines > 0 and (table.concat(lines, "\n") .. "\n") or ""
    local ok, done = pcall(function()
        local f = io.open(file, "w")
        if not f then return false end
        local w = f:write(body)
        local closed = f:close()
        return w ~= nil and closed ~= nil
    end)
    return ok and done == true
end

return M
