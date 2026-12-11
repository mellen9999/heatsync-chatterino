-- seasons for the emote law: which month a holiday lives in, and which emote names belong to it.
-- a port of the site's shared/emote-seasons.ts; the law vectors (test/fixtures/emote-law.vectors.json)
-- run it through law.lua. pure: no clock, no c2 calls. the caller picks the season from the month.
--
-- name rule: a season word counts in a name when it sits at a word edge: it starts the name, follows a
-- non-letter, starts a camelCase hump, or ends the name (pepexmas). `witch` is start-edge only, because
-- it ends `twitch` and `switch`. a word buried mid-lowercase (pepesantahat) is not matched: a miss
-- costs one slot in a list, a false hit costs a wrong emote at the top of it.
-- letters are ascii: lua has no unicode case tables, and every name the plugin handles passes
-- net.is_safe_name; a non-ascii name simply has no edges (a missed holiday twin, never a wrong one).
local M = {}

M.SEASONS = {
    christmas = { months = { 12 }, words = { "xmas", "christmas", "santa", "holiday", "festive", "snowman", "reindeer", "grinch", "jingle", "candycane", "mistletoe" } },
    halloween = { months = { 10 }, words = { "halloween", "spooky", "pumpkin", "witch", "vampire", "candycorn", "trickortreat" } },
}
local ORDER = { "christmas", "halloween" }
local START_ONLY = { witch = true }

-- the season a local month (1-12) is in, or nil
function M.season_of(month)
    for _, s in ipairs(ORDER) do
        for _, m in ipairs(M.SEASONS[s].months) do
            if m == month then return s end
        end
    end
    return nil
end

local function is_upper(c) return c ~= nil and c >= "A" and c <= "Z" end
local function is_lower(c) return c ~= nil and c >= "a" and c <= "z" end
local function is_letter(c) return is_upper(c) or is_lower(c) end

-- does the word at 1-based `pos` sit at a word edge: the start, after a non-letter, a camelCase hump,
-- or the end (unless start-only)
local function at_edge(name, lower, word, pos)
    local prev = pos > 1 and name:sub(pos - 1, pos - 1) or nil
    if pos == 1 or not is_letter(prev) then return true end
    if is_upper(name:sub(pos, pos)) and is_lower(prev) then return true end
    return pos + #word - 1 == #lower and not START_ONLY[word]
end

local function has_word(name, lower, word)
    local pos = lower:find(word, 1, true)
    while pos do
        if at_edge(name, lower, word, pos) then return true end
        pos = lower:find(word, pos + 1, true)
    end
    return false
end

local function in_words(row, tag)
    if type(tag) ~= "string" then return false end
    local l = tag:lower()
    for _, w in ipairs(row.words) do if w == l then return true end end
    return false
end

-- does this name, or one of its 7tv tags, belong to this season
function M.is_seasonal(name, season, tags)
    local row = M.SEASONS[season]
    if not row then return false end
    if tags then
        for _, t in ipairs(tags) do if in_words(row, t) then return true end end
    end
    local lower = name:lower()
    for _, w in ipairs(row.words) do
        if has_word(name, lower, w) then return true end
    end
    return false
end

-- is `name` the season's own version of the word `typed`: seasonal, and with one season word taken
-- out at the edge (and the `_`/`-` left at that seam) it spells `typed`, any case.
-- pepeXmas, XmasPepe, pepe_santa, pepexmas are christmas twins of pepe; pepeHatXmas is not.
function M.is_season_twin(name, typed, season, tags)
    local want = typed:lower()
    if want == "" or not M.is_seasonal(name, season, tags) then return false end
    local lower = name:lower()
    for _, word in ipairs(M.SEASONS[season].words) do
        local pos = lower:find(word, 1, true)
        while pos do
            if at_edge(name, lower, word, pos) then
                local head = name:sub(1, pos - 1):gsub("[_%-]+$", "")
                local tail = name:sub(pos + #word):gsub("^[_%-]+", "")
                local rest = head .. tail
                if rest ~= "" and rest:lower() == want then return true end
            end
            pos = lower:find(word, pos + 1, true)
        end
    end
    return false
end

return M
