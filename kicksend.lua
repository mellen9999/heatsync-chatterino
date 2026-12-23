-- one line to a kick room, posted straight to kick's own chat api with the kick login kept on this device
-- (kickdevice.lua): no heatsync account, nothing passes through heatsync. the slug is turned into kick's
-- numeric broadcaster id once (it never changes), then POST /public/v1/chat. a 401 renews the login once and
-- tries again. every outcome comes back as the words the person is told, the same words the terminal and the
-- desktop app use. a line kick would not take says why only when kick said (kickrefusal.lua), never a guess.
local net = require("net")
local kd = require("kickdevice")
local refusal = require("kickrefusal")

local M = {}

local API = "https://api.kick.com/public/v1"

local ids = {} -- slug -> broadcaster id

local NOT_ANSWERING = "kick is not answering — try again in a moment"
local MAYBE = "no answer from kick — the line may still have gone through"
local NOT_RENEWED = "couldn't renew your kick login: heatsync didn't answer — try again in a moment"

-- one call to kick with the login's token. a 401 renews the login once and asks again.
-- cb(data, err, status, ebody, raw), or cb(nil, "login", why) when the login cannot be used ("none" | "ended" | "down")
local function call(verb, url, body, cb, retried)
    local token = kd.token()
    if not token then return cb(nil, "login", "none") end
    net.kick_request(verb, url, body, token, function(data, err, status, ebody, raw)
        if status == 401 and not retried then
            return kd.refused(token, function(ok, why)
                if ok then return call(verb, url, body, cb, true) end
                cb(nil, "login", why)
            end)
        end
        cb(data, err, status, ebody, raw)
    end)
end

-- a failure that is not kick's refusal of the line: the words for it, or nil when it is one
local function login_words(why)
    if why == "down" then return NOT_RENEWED end
    return kd.AGAIN
end

-- the slug's numeric id: cb(id) or cb(nil, words)
local function resolve(slug, cb)
    if ids[slug] then return cb(ids[slug]) end
    call("Get", API .. "/channels?slug=" .. net.percent_encode(slug), nil, function(data, err, status, _, raw)
        if err == "login" then return cb(nil, login_words(status)) end
        if status == 404 then return cb(nil, "kick can't find that channel or user") end
        if type(data) ~= "table" or err ~= nil then
            if status == nil then return cb(nil, NOT_ANSWERING) end
            if status == 401 then return cb(nil, kd.AGAIN) end
            return cb(nil, refusal.words(status, raw))
        end
        local d = data.data
        if type(d) == "table" and d[1] ~= nil then d = d[1] end
        local id = type(d) == "table" and math.tointeger(tonumber(d.broadcaster_user_id)) or nil
        if not id or id <= 0 then return cb(nil, "kick can't find that channel or user") end
        ids[slug] = id
        cb(id)
    end)
end

-- cb(true) when kick took the line, else cb(false, words)
function M.send(slug, text, cb)
    kd.access(function(_, why)
        if not why then
            return resolve(slug, function(id, words)
                if not id then return cb(false, words) end
                call("Post", API .. "/chat", { content = text, type = "user", broadcaster_user_id = id },
                    function(data, err, status, _, raw)
                        if err == "login" then return cb(false, login_words(status)) end
                        local taken = status ~= nil and status >= 200 and status < 300
                        if err ~= nil and not taken then
                            -- no word at all: kick may have had the line, so it is never offered again as unsent
                            if status == nil then return cb(false, MAYBE) end
                            if status == 401 then return cb(false, "not sent — kick did not take it") end
                            return cb(false, refusal.words(status, raw))
                        end
                        -- a 2xx that says it was not delivered is a refusal; no word on it is a line taken
                        local d = type(data) == "table" and data.data or nil
                        if type(d) == "table" and d.is_sent == false then return cb(false, refusal.words(status, raw)) end
                        cb(true)
                    end)
            end)
        end
        if why == "none" then return cb(false, "not logged in — run: /hskicklogin · no heatsync account needed") end
        cb(false, login_words(why))
    end)
end

return M
