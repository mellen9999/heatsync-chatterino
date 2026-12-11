-- a twitch login -> a heatsync user id, from the public profile lookup (no token, nothing but the
-- login is sent). the account's notes and follows are keyed by that id. shadow profiles (people
-- heatsync only knows from twitch) have none to give, so they resolve to nothing.
local net = require("net")

local M = {}

local TTL_S = 600
local CACHE_MAX = 100

local users = {}   -- login -> { id, ts }
local users_n = 0

-- cb(id) on a known person; cb(nil, "unknown") when heatsync doesn't know them, cb(nil, "offline") when
-- the lookup itself failed (worth trying again)
function M.resolve(login, cb)
    local hit = users[login]
    if hit and (net.now() - hit.ts) < TTL_S then return cb(hit.id) end
    net.get_json(net.ORIGIN .. "/api/profile/" .. net.percent_encode(login) .. "?platform=twitch", 8000,
        function(payload, err, status)
            local p = type(payload) == "table" and payload.profile or nil
            local id = type(p) == "table" and tonumber(p.id) or nil
            if not id or id ~= id or id <= 0 or math.floor(id) ~= id or p.is_shadow == true
                or p.is_shadow_profile == true then
                if p == nil and status ~= 404 and err then return cb(nil, "offline") end
                return cb(nil, "unknown")
            end
            id = math.floor(id)
            if users_n >= CACHE_MAX then users, users_n = {}, 0 end
            if users[login] == nil then users_n = users_n + 1 end
            users[login] = { id = id, ts = net.now() }
            cb(id)
        end)
end

-- the site's public lookup (GET /api/lookup/twitch/<login>): any real twitch account, heatsync
-- member or not, as { id = "<digits or heatsync id>", name }. what a signed-out follow is kept by.
-- cb(id, name) | cb(nil, "unknown") | cb(nil, "offline")
function M.lookup(login, cb)
    net.get_json(net.ORIGIN .. "/api/lookup/twitch/" .. net.percent_encode(login), 8000,
        function(payload, err, status)
            local raw = type(payload) == "table" and payload.userId or nil
            local id = nil
            if type(raw) == "number" and raw == raw and raw > 0 and raw < 1e15 and math.floor(raw) == raw then
                id = string.format("%d", raw)
            elseif type(raw) == "string" and #raw >= 1 and #raw <= 50 and string.match(raw, "^[%w_%-]+$") then
                id = raw
            end
            if not id then
                if status == 404 or (payload ~= nil and err == nil) then return cb(nil, "unknown") end
                return cb(nil, "offline")
            end
            local name = nil
            for _, k in ipairs({ "displayName", "twitchUsername", "username" }) do
                name = name or net.safe_text(payload[k], 40)
            end
            cb(id, name or login)
        end)
end

function M.clear() users, users_n = {}, 0 end

return M
