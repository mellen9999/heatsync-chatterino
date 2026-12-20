-- kick role badges as short coloured words before the name of a merged kick line, the same words the
-- extension and the desktop app draw (their BADGE_SHORT): mod, vip, sub, bc, fdr, og, gift, vrfd. a role
-- with no word here (a channel's own badge id) draws nothing. chatterino draws twitch's badges itself; a
-- kick line is the plugin's own, so its badges are too.
local brand = require("brand")

local M = {}

local MAX_READ = 64 -- entries of one frame's badge list looked at: it rides an untrusted socket
local P = brand.palette

-- the roles, in the order they are drawn: { kick's badge name, the word, its colour }
local ROLES = {
    { "broadcaster", "bc", P.red },
    { "moderator", "mod", brand.brand.mod },
    { "vip", "vip", P.magenta },
    { "founder", "fdr", P.magenta },
    { "og", "og", P.green },
    { "subscriber", "sub", P.magenta },
    { "sub_gifter", "gift", P.magenta },
    { "verified", "vrfd", P.green },
    { "staff", "staff", P.yellow },
}

-- the badge elements for a kick line's badge list (and its channel-verified mark), or nil when none
function M.chips(badges, verified)
    if verified ~= true and (type(badges) ~= "table" or next(badges) == nil) then return nil end -- the common line: nothing to draw
    local have = {}
    if type(badges) == "table" then
        for i, b in ipairs(badges) do
            if i > MAX_READ then break end
            if type(b) == "table" and type(b.name) == "string" then have[b.name] = true end
        end
    end
    if verified == true then have.verified = true end
    local out
    local flags = c2.MessageElementFlag and c2.MessageElementFlag.Badges or nil
    for _, r in ipairs(ROLES) do
        if have[r[1]] then
            out = out or {}
            out[#out + 1] = { type = "text", text = r[2], color = r[3], flags = flags, tooltip = r[1] .. " · kick" }
        end
    end
    return out
end

return M
