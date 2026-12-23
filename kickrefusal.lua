-- what kick's answer to a refused chat line means, in plain words. one reading for every heatsync app: the
-- site's own law (shared/kick-refusal.ts), vendored as vectors (test/fixtures/kick-refusal.vectors.json) and
-- run by test/vectors.lua. the words are kick's `message` (else `status.message`, else `error`, else the plain
-- body), lowercase, at most 400 characters, `_` and `-` read as breaks, whole words only. what is about the LINE
-- (a banned or blocked word, term, phrase or link, anything naming an emote) is not about you and reads as no
-- reason at all. the status answers first for too fast (429) and kick down (5xx). nothing here is guessed.
local json = require("chatterino.json")

local M = {}

local MAX_WAIT_MS = 3600000 -- an hour; more is not a wait a person should be counting

local function cut(s, n)
    local len = utf8 and utf8.len and utf8.len(s)
    if type(len) == "number" then
        if len > n then s = string.sub(s, 1, utf8.offset(s, n + 1) - 1) end
    elseif #s > n then
        s = string.sub(s, 1, n)
    end
    return s
end

-- the message text of kick's answer, lowercase
local function said(raw)
    raw = type(raw) == "string" and raw or ""
    local text = raw
    local ok, b = pcall(json.parse, raw)
    if not ok then b = nil end
    if type(b) == "table" then
        local st = type(b.status) == "table" and b.status.message or nil
        for _, m in ipairs({ b.message or false, st or false, b.error or false }) do
            if type(m) == "string" and m ~= "" then text = m; break end
        end
    end
    return cut(string.lower(text), 400)
end

-- the whole words (runs of a-z and 0-9), each with where it starts and ends
local function toks(w)
    local t = {}
    for s, word, e in string.gmatch(w, "()([a-z0-9]+)()") do t[#t + 1] = { word = word, s = s, e = e } end
    return t
end

local THING = { word = true, words = true, term = true, terms = true, phrase = true, phrases = true,
    link = true, links = true, url = true, urls = true }
local VERDICT = { banned = true, blocked = true, prohibited = true, forbidden = true, restricted = true }

-- "banned" / "followers_only" / "subs_only" / "slow_mode", or nil. the law is in the file's header.
function M.reason(raw)
    local w = string.gsub(said(raw), "[_%-]+", " ")
    local t = toks(w)
    local set = {}
    for _, k in ipairs(t) do set[k.word] = true end
    if set.emote or set.emotes then return nil end
    for i = 1, #t - 1 do
        -- "banned word", "blocked emote": a word of the line named as the thing refused
        if VERDICT[t[i].word] and (THING[t[i + 1].word] or t[i + 1].word == "emote" or t[i + 1].word == "emotes")
            and string.match(string.sub(w, t[i].e, t[i + 1].s - 1), "^%s+$") then
            return nil
        end
    end
    for i = 1, #t do
        -- "links are banned", "that word is blocked": the thing first, the verdict after, on one line
        if THING[t[i].word] then
            for j = i + 1, #t do
                if t[j].word == "banned" or t[j].word == "blocked" then
                    local between = string.sub(w, t[i].e, t[j].s - 1)
                    if not string.find(between, "[\n\r]") and not string.find(between, "\226\128[\168\169]") then return nil end
                end
            end
        end
    end
    if set.banned or set.ban then return "banned" end
    if (set.follower or set.followers) and set.only then return "followers_only" end
    if (set.subscriber or set.subscribers or set.sub or set.subs) and set.only then return "subs_only" end
    for _, k in ipairs(t) do
        if string.sub(k.word, 1, 4) == "slow" then return "slow_mode" end
    end
    return nil
end

local UNITS = { second = true, seconds = true, sec = true, secs = true, s = true }

-- how long kick says to wait, in ms: "N seconds" (or `Ns`, `N secs`) in its words, the first one only; nil
-- when it says none. (a plugin cannot read kick's retry-after header, so the words are all it has.)
function M.wait_ms(raw)
    local text = said(raw)
    local from = 1
    while true do
        local s, e = string.find(text, "%f[%w_]%d+", from)
        if not s then return nil end
        if e - s < 4 then -- one to four digits
            local unit = string.match(text, "^%s*([%w_]*)", e + 1)
            if unit and UNITS[unit] then
                local n = tonumber(string.sub(text, s, e))
                return n > 0 and math.min(MAX_WAIT_MS, n * 1000) or nil
            end
        end
        from = e + 1
    end
end

-- a non-2xx answer (or a 2xx that says the line was not delivered, status 2xx): the words the person is told
local function wait_words(base, ms)
    if ms and ms > 0 then return base .. " — wait " .. math.ceil(ms / 1000) .. "s" end
    return nil
end

local REASON_WORDS = {
    banned = "you are banned from this channel",
    followers_only = "followers-only mode — follow the channel to chat",
    subs_only = "subscribers-only — sub to chat here",
}

-- the status first for too fast and kick down, then kick's own words, then no permission (403)
function M.words(status, raw)
    local ms = M.wait_ms(raw)
    if status == 429 then return wait_words("too fast", ms) or "too fast — wait a moment" end
    if type(status) == "number" and status >= 500 then return "kick had a problem — try again in a minute" end
    local why = M.reason(raw)
    if why == "slow_mode" then return wait_words("slow mode", ms) or "slow mode — please wait a moment" end
    if why then return REASON_WORDS[why] end
    if status == 403 then return "this login can't do that — run: /hskicklogin" end
    return "not sent — kick did not take it"
end

return M
