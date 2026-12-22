-- the plugin's state, as the emote law reads it (law.lua). the plugin keeps emote sets as plain
-- maps (name -> { url, w, h, zw, hash, a, u }); the law reads NameIndexes of Emotes. this wraps a
-- map in a read-through proxy, so a set that grows in place (a live broadcast) never goes stale and
-- nothing is copied: an Emote is made once per row, on first read, and dropped with the row.
-- pure of c2: needs only law.lua.
local law = require("law")

local M = {}

local EMPTY = {}
local emotes = setmetatable({}, { __mode = "k" }) -- rec -> Emote
local proxies = setmetatable({}, { __mode = "k" }) -- map -> NameIndex

-- the Emote for one stored row. a picture is its hash (an upload is one picture under any name);
-- a row with none is keyed by its name, which is all there is to say about it
local function emote_of(rec, name)
    local e = emotes[rec]
    if e and e.name == name then return e end
    local id = rec.hash and (rec.hash .. ":" .. name) or name
    e = { key = "hs:" .. id, name = name, provider = "hs", id = id, zeroWidth = rec.zw == true, hash = rec.hash, real = rec.real, rec = rec }
    emotes[rec] = e
    return e
end

-- a NameIndex over `map`: indexing and pairs() read the map as it is now
function M.index(map)
    if type(map) ~= "table" then return EMPTY end
    local p = proxies[map]
    if p then return p end
    p = setmetatable({}, {
        __index = function(_, name)
            local rec = map[name]
            if type(rec) ~= "table" then return nil end
            return emote_of(rec, name)
        end,
        __pairs = function()
            return function(_, k)
                local nk, rec = next(map, k)
                while nk ~= nil and type(rec) ~= "table" do nk, rec = next(map, nk) end
                if nk == nil then return nil end
                return nk, emote_of(rec, nk)
            end, nil, nil
        end,
    })
    proxies[map] = p
    return p
end

-- a zero-width reading of a row that is not zero-width itself (`KEKW0` reading KEKW): the law
-- stacks it, a plugin element can't layer, so it draws inline and says so
local function overlay_rec(rec)
    return setmetatable({ zw = true }, { __index = rec })
end

-- the read side for one line: read(word) -> rec, name | nil. the room's set answers first, then the
-- sender's own heatsync set (the law's order; the plugin has no 7tv personal set and no globals:
-- chatterino draws those words itself before the plugin ever sees them as text).
-- law.read_word is only asked when some set holds the word or its `0`-less base: where nothing
-- does, the law's answer is nil, and the common word of a busy chat costs two table lookups.
function M.reader(room_map, sender_map)
    local ctx = {
        room = room_map and { platform = "twitch", channel = "", loaded = true, names = M.index(room_map) } or nil,
        sender = sender_map and { inventory = M.index(sender_map), personal = EMPTY, native = EMPTY } or nil,
        globals = EMPTY,
    }
    local function holds(w)
        return (room_map and room_map[w] ~= nil) or (sender_map and sender_map[w] ~= nil)
    end
    return function(word)
        if not holds(word) then
            if #word < 2 or string.byte(word, -1) ~= 48 or not holds(string.sub(word, 1, -2)) then return nil end
        end
        local hit = law.read_word(word, ctx)
        if not hit or not hit.emote then return nil end
        local rec = hit.emote.rec
        if hit.overlay and rec.zw ~= true then rec = overlay_rec(rec) end
        return rec, hit.emote.name
    end
end

return M
