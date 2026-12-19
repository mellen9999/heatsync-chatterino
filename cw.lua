-- content-warning gate: a flagged emote never draws as a picture and is never offered, unless the
-- viewer switched that category on here.
--
-- the site, the extension and the terminal app all hide flagged emotes until the viewer opts a
-- category in. heatsync's token api serves no account preference for it (the `viewer_show_*`
-- switches are device-local on every client), so this plugin keeps the same switches on this
-- device (store.lua, /hscontent) and starts with every one off.
--
-- fail closed: a row names its flags in any spelling the server or 7tv uses (`nsfw`, `cw_cats`);
-- a category this file does not know, a flag whose shape is odd, and a switch that is off all hide
-- the emote. nothing here reads the network or the disk, so it has no requires and can sit under net.
local M = {}

-- the categories a viewer can switch on, in the order /hscontent lists them
M.CATEGORIES = { "sexual", "gore", "drugs", "hate", "weapons" }

-- every spelling of a category the server, 7tv or the scanner uses -> its switch
local CANON = {
    nsfw = "sexual", sexual = "sexual",
    violence = "gore", gore = "gore",
    drugs = "drugs", drug = "drugs",
    hate = "hate",
    weapons = "weapons", weapon = "weapons",
}

-- a flag field on a wire row: the server's `cw_cats` / `nsfw`, a stub's `cw`, the inventory columns
local LIST_KEYS = { "cw", "cw_cats", "cwCats", "mod_flagged_categories" }
local BOOL_KEYS = { "nsfw", "nsfw_flagged" }

local shown = {} -- category -> true; empty = everything hidden (the default)

-- the canonical category for a name in any spelling, or nil when it is not one a switch covers
function M.canon(name)
    if type(name) ~= "string" then return nil end
    return CANON[string.lower(name)]
end

-- replace the shown set. `set` maps category (or an alias) -> true; anything else is ignored
function M.set_shown(set)
    shown = {}
    if type(set) ~= "table" then return end
    for k, v in pairs(set) do
        local c = M.canon(k)
        if c and v == true then shown[c] = true end
    end
end

function M.is_shown(cat) return shown[cat] == true end

-- the categories a flag value names, added to `out` ("?" for a name or shape nobody can read)
local function add_cats(v, out)
    local t = type(v)
    if v == nil or v == false then return end
    if t == "string" then
        if v ~= "" then out[#out + 1] = M.canon(v) or "?" end
        return
    end
    if t == "number" then
        if v ~= 0 then out[#out + 1] = "?" end
        return
    end
    if t == "table" then
        for k, x in pairs(v) do
            if math.type(k) ~= "integer" or type(x) ~= "string" then out[#out + 1] = "?"
            else out[#out + 1] = M.canon(x) or "?" end
        end
        return
    end
    out[#out + 1] = "?" -- true, a function, anything else: a flag with no name
end

-- every category a wire row is flagged for ("?" = one no switch covers)
local function cats_of(e)
    local out = {}
    for _, k in ipairs(BOOL_KEYS) do
        local v = e[k]
        if v == true then out[#out + 1] = "sexual"
        elseif v ~= nil and v ~= false and not (type(v) == "table" and next(v) == nil) then out[#out + 1] = "?" end
    end
    for _, k in ipairs(LIST_KEYS) do add_cats(e[k], out) end
    return out
end

-- is this row held back from this viewer: flagged for any category they have not switched on, or
-- for one nobody can switch on? an unflagged row, and a non-table, are not
function M.blocked(e)
    if type(e) ~= "table" then return false end
    for _, c in ipairs(cats_of(e)) do
        if c == "?" or not shown[c] then return true end
    end
    return false
end

-- ----- the stub: what a held emote draws instead of its picture -----
-- the site and the extension replace it with a boxed category word in the category's colour; a
-- plugin text element has no box (no border, dashed or otherwise), so it is the same word in
-- brackets, same colour. the picture is never asked for.
local STUB_COLORS = { sexual = "#ff00ff", gore = "#ff0000", drugs = "#00ff00", hate = "#ffffff" }
local STUB_OTHER = "#00ffff"

-- the word a held row shows: its first category the viewer has off (`hidden` when none can be read)
function M.stub_word(e)
    if type(e) ~= "table" then return nil end
    for _, c in ipairs(cats_of(e)) do
        if c == "?" then return "hidden" end
        if not shown[c] then return c end
    end
    return nil
end

function M.stub_color(word) return STUB_COLORS[word] or STUB_OTHER end

-- the text element for one held emote `name`, click-to-paste like a drawn emote
function M.stub_init(word, name)
    local tip = name .. " · " .. word .. " · hidden"
    if CANON[word] then tip = tip .. " · /hscontent " .. word .. " on" end
    return {
        type = "text",
        text = "[" .. word .. "]",
        color = M.stub_color(word),
        tooltip = tip,
        link = { type = c2.LinkType.InsertText, value = name .. " " },
    }
end

return M
