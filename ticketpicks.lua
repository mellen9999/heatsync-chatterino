-- other people's emote tickets, drawn. a line from someone signed out of heatsync ends in an
-- invisible ticket (ticket.lua takes it off); GET /api/emote-tickets/<id> is public and answers
-- the picks they filed before sending: { refs = { word = { p, id, url, z?, a? } } }.
--   - 200 with refs: those words draw as the sender's picks on that line
--   - 200 with no refs (a "hello" ticket): the sender uses heatsync, the line stays plain
--   - 404: no such ticket (never filed, or past its two hours): plain, asked once
--   - anything else (down, slow, rate-limited): retried later, never hidden or guessed
-- a ticket's refs never change once minted, so an answer is kept for as long as the ticket lives.
-- nothing about the viewer is sent: the id is the only thing asked.
local net = require("net")
local lookup = require("lookup")

local M = {}

local REF_MAX = 40       -- the server's own cap on a ticket's picks
local TTL_S = 7200       -- a ticket lives two hours
local BATCH = 4          -- requests in the air per flush beat, never more
local ID_RE = "^[0-9a-z][0-9a-z]?[0-9a-z]?[0-9a-z]?[0-9a-z]?$"

-- { word = ref } -> the sender's map for those words (the plugin's emote record), or {} for none.
-- every ref is judged on its own: a bad one is one word left as text, never the whole answer
function M.parse(refs)
    local map = {}
    if type(refs) ~= "table" then return map end
    local n = 0
    for word, ref in pairs(refs) do
        if n >= REF_MAX then break end
        if type(word) == "string" and net.is_safe_name(word) and type(ref) == "table" and net.is_safe_url(ref.url) then
            n = n + 1
            map[word] = {
                url = ref.url,
                h = 32, -- every heatsync picture is the cdn's 1x tier (see net.parse_emote_row)
                zw = ref.z == true,
                hash = ref.p == "hs" and net.safe_hash(ref.id) or nil,
            }
        end
    end
    return map
end

local cache = lookup.new({
    ttl = TTL_S,
    fail_ttl = 30,
    cache_max = 500,
    pending_max = 100,
    batch_max = BATCH,
    fetch = function(ids, done)
        local results, left = {}, #ids
        for _, id in ipairs(ids) do
            net.get_json(net.ORIGIN .. "/api/emote-tickets/" .. id, 6000, function(payload, err, status)
                if type(payload) == "table" and type(payload.refs) == "table" then
                    results[id] = M.parse(payload.refs)
                elseif status == 404 then
                    results[id] = false
                else
                    net.log_warn("emote ticket lookup failed: " .. tostring(status or err))
                    results[id] = lookup.RETRY
                end
                left = left - 1
                if left == 0 then done(results) end
            end)
        end
    end,
})

-- the picks of ticket `id` (the base-36 id from ticket.id): a map of word -> record (possibly empty:
-- a hello ticket), false when there is no such ticket, nil while it is not known yet (a lookup is queued)
function M.resolve(id)
    if type(id) ~= "string" or not string.match(id, ID_RE) then return false end
    return cache:resolve(id)
end

-- a ticket's answer landed (render back-pass)
function M.set_on_loaded(fn)
    cache.on_loaded = function(id, picks)
        if picks then fn(id, picks) end
    end
end

function M.flush() cache:flush() end
function M.clear() cache:clear() end
function M.stats() return cache:stats() end

return M
