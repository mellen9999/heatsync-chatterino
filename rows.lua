-- brand notice rows: a solid-fill system line (olive stream events, teal
-- announcements) — label keeps its colour, body white. palette is brand.lua
-- (generated, never hand-edited). falls back to a plain system line if the row
-- can't be built, so a missing api degrades, never errors.
local net = require("net")
local brand = require("brand")

local M = {}

-- the row as a message (raises if the client can't build one)
local function build(fill, label, label_color, body, link)
    local text = label .. " " .. body
    local f = c2.MessageFlag
    local bodyel = { type = "text", text = body, color = brand.palette.white }
    if link then
        bodyel.link = { type = c2.LinkType.Url, value = link }
        bodyel.tooltip = link
    end
    return net.new_message({
        flags = f and ((f.System or 0) | (f.Highlighted or 0)) or nil,
        highlight_color = brand.fills[fill],
        message_text = text, search_text = text,
        elements = { { type = "text", text = label, color = label_color }, bodyel },
    })
end

-- ch: channel · fill: brand.fills key · label/label_color: leading tag · body: rest
function M.add(ch, fill, label, label_color, body, link)
    local ok = pcall(function() ch:add_message(build(fill, label, label_color, body, link)) end)
    if not ok then pcall(function() ch:add_system_message("[heatsync] " .. label .. " " .. body) end) end
end

-- re-word a row already in the channel, found by the exact words it was drawn with (the newest such row in the
-- last `scan` messages). true = replaced; false = not there (the caller adds a fresh row)
function M.reword(ch, old_text, fill, label, label_color, body, scan)
    local ok, done = pcall(function()
        local snap = ch:message_snapshot(scan or 200)
        for i = #snap, 1, -1 do
            if snap[i].message_text == old_text then
                ch:replace_message(snap[i], build(fill, label, label_color, body))
                return true
            end
        end
        return false
    end)
    return ok and done == true
end

return M
