-- does a chat line mention a name or word. the site's rule (server/lib/alert-match.ts matchesWord),
-- proven by test/fixtures/mention-match.vectors.json (run by test/vectors.lua). pure: no c2.
--
-- a hit counts only when the character before and after it is not a letter, digit, combining mark or
-- underscore in any script, read by code point, walking every occurrence so a mid-word hit never
-- hides a later standalone one. han, hiragana and katakana have no spaces, so they never join: a
-- name inside a run of cjk is a hit. text and needle are compared as given: the caller folds case
-- first (mention.lua lowercases both).
local ranges = require("mention_joins")

local M = {}

local NR = #ranges // 2

-- does this code point join a word
local function joins(cp)
    if cp < 128 then
        return (cp >= 48 and cp <= 57) or (cp >= 65 and cp <= 90) or (cp >= 97 and cp <= 122) or cp == 95
    end
    local lo, hi = 1, NR
    while lo <= hi do
        local mid = (lo + hi) // 2
        local a, b = ranges[mid * 2 - 1], ranges[mid * 2]
        if cp < a then hi = mid - 1
        elseif cp > b then lo = mid + 1
        else return true end
    end
    return false
end

-- the code point ending just before byte `pos`, or nil at the start
local function before(s, pos)
    if pos <= 1 then return nil end
    local start = utf8.offset(s, 0, pos - 1)
    if not start then return nil end
    local ok, cp = pcall(utf8.codepoint, s, start, start, true)
    return ok and cp or nil
end

local function after(s, pos)
    if pos > #s then return nil end
    local ok, cp = pcall(utf8.codepoint, s, pos, pos, true)
    return ok and cp or nil
end

function M.matches(text, needle)
    if type(text) ~= "string" or type(needle) ~= "string" or needle == "" or #text < #needle then return false end
    local from = 1
    while true do
        local s, e = string.find(text, needle, from, true)
        if not s then return false end
        local b, a = before(text, s), after(text, e + 1)
        if not (b and joins(b)) and not (a and joins(a)) then return true end
        from = s + 1
    end
end

return M
