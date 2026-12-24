-- where an emote really comes from, in the words every heatsync app says: the provider on its tooltip.
-- pure: no c2, no clock. the same decision as the site's shared/emote-source-label.ts, read off the picture's
-- own address (this plugin's emote records carry no provider of their own):
--   a provider's own cdn          -> that provider (7tv, bttv, ffz, twitch, kick, youtube)
--   heatsync's mirror of one's    -> that provider (`heatsync.org/e/7tv/<id>` is 7tv's emote, kept on our disk)
--   anything else on heatsync's   -> heatsync: it was uploaded to our servers
--   an address that names nobody  -> nil. no provider is shown; never a guess, never heatsync by default
-- a saved copy, a ticket's pick or a device list says nothing: a claim of "heatsync" is no evidence, so a
-- sender cannot relabel a picture by how they filed it.
local M = {}

-- provider hosts, matched whole (`cdn.7tv.app.evil.example` is nobody's)
local HOSTS = {
    { "7tv.app", "7tv" }, { "betterttv.net", "bttv" }, { "frankerfacez.com", "ffz" }, { "jtvnw.net", "twitch" },
    { "kick.com", "kick" }, { "ggpht.com", "youtube" }, { "googleusercontent.com", "youtube" },
}
-- the provider words heatsync's mirror files copies under (`/e/<this>/<id>`)
local MIRROR = { ["7tv"] = "7tv", bttv = "bttv", ffz = "ffz", twitch = "twitch", kick = "kick", yt = "youtube" }

local function ours(host) return host == "heatsync.org" or string.sub(host, -#".heatsync.org") == ".heatsync.org" end

-- the provider a root-relative or heatsync-hosted path names: a mirror's, else heatsync
local function on_ours(path)
    local p = string.match(path, "^/e/([^/]+)/[^/?#]")
    return p and MIRROR[p] or "heatsync"
end

-- the provider a picture's address names, or nil
function M.of_url(url)
    if type(url) ~= "string" then return nil end
    if string.sub(url, 1, 1) == "/" and string.sub(url, 2, 2) ~= "/" then return on_ours(url) end
    local authority, path = string.match(url, "^https://([^/?#]*)(.*)$")
    -- a bare host only: no userinfo, port or stray delimiters (the classic ways to make one host read as another)
    if not authority or not string.match(authority, "^[%w%.%-]+$") then return nil end
    local host = string.lower(authority)
    if ours(host) then return on_ours(path) end
    for _, h in ipairs(HOSTS) do
        if host == h[1] or string.sub(host, -(#h[1] + 1)) == "." .. h[1] then return h[2] end
    end
    return nil
end

-- the providers a claim may name and be believed (a set is built per provider; a server vouches for a ref).
-- "heatsync", "inventory", "hs", "upload" and the rest are only claims: the address decides
local REAL = { ["7tv"] = true, bttv = true, ffz = true, twitch = true, kick = true, youtube = true }

-- what an emote is: a real provider it is filed under, else what its address names, else nil
function M.of(url, claim)
    if type(claim) == "string" and REAL[string.lower(claim)] then return string.lower(claim) end
    return M.of_url(url)
end

-- the tooltip for an emote the plugin draws: `word · provider`, or the word alone when nothing says
function M.tooltip(word, url, claim)
    local p = M.of(url, claim)
    return p and (word .. " · " .. p) or word
end

-- the words a tooltip may end in when it names one of the emotes this plugin drew (menu.lua's fallback for a
-- client that drops the link): kick and youtube are left out, their own emotes are drawn with the same words
M.SUFFIXES = { "heatsync", "7tv", "bttv", "ffz", "twitch" }

return M
