-- /hsnamed: the lines that said your name while you were away, read on kick, youtube and twitch. the
-- list is the site's (`GET /api/own-name`, here its terminal twin `GET /api/cli/own-name`, the same
-- answer, the same 50 newest, your own data only). reading it marks it seen (`POST /own-name/seen`),
-- which clears the count on the site, the extension, the desktop app and the terminal too.
-- needs the account scope: the list is made from the names linked to your heatsync account.
-- chatterino can't open a tab on a stored line, so each line is a link to the site's log page for it.
local net = require("net")
local account = require("account")
local u = require("cmdutil")

local M = {}

local SHOW = 12 -- lines printed; the rest are one click away on the site
local WHY = "heatsync reads the names linked to your account"
local PLAT = { twitch = "twitch", kick = "kick", youtube = "yt" }

-- "now" / "5m" / "3h" / "2d": how long ago, from the line's own time. nothing printed is longer than 4 chars
local function age(at)
    local then_ms, wall = net.iso_to_ms(at), net.wall_ms()
    if not then_ms or not wall then return "·" end
    local s = math.floor((wall - then_ms) / 1000)
    if s < 60 then return "now" end
    if s < 3600 then return tostring(math.floor(s / 60)) .. "m" end
    if s < 86400 then return tostring(math.floor(s / 3600)) .. "h" end
    return tostring(math.min(math.floor(s / 86400), 999)) .. "d"
end

-- one list row as a printable line, or nil when the answer can't place it (a hostile or half-made row)
local function line_of(h)
    if type(h) ~= "table" then return nil end
    local plat = type(h.platform) == "string" and PLAT[h.platform] or nil
    local room = net.safe_text(h.channel, 40)
    local who = net.safe_text(h.display_name, 40) or net.safe_text(h.username, 40) or "someone"
    local words = type(h.row) == "table" and net.safe_text(h.row.message, 160) or nil
    words = words or net.safe_text(h.snippet, 160)
    if not plat or not room or not words then return nil end
    local url = type(h.url) == "string" and h.url or nil
    if url and string.sub(url, 1, #net.ORIGIN + 1) ~= net.ORIGIN .. "/" then url = nil end
    return age(h.matched_at) .. " " .. who .. " in " .. plat .. "#" .. room .. ": " .. words, url
end

local function why_not(status, ebody, err)
    if status == 404 then return "heatsync doesn't have this yet: try again after its next update" end
    if status == 403 and type(ebody) == "table" and ebody.error_code == "consent_outdated" then
        return "log in again to allow this: /hslogin"
    end
    return account.explain(status, ebody, err)
end

local NOTE = {
    off = "said-your-name is switched off on your heatsync account: turn it on in heatsync's settings",
    ["no-name"] = "no twitch, kick or youtube name is linked to your heatsync account yet: link one on heatsync.org",
    ["setting-up"] = "setting up your name list: ask again in a minute",
}

local function show(ctx, data)
    local note = type(data.state) == "string" and NOTE[data.state] or nil
    if note then return u.sysmsg(ctx, note) end
    local hits = type(data.hits) == "table" and data.hits or {}
    local lines = {}
    for i = 1, math.min(#hits, 50) do
        local text, url = line_of(hits[i])
        if text then lines[#lines + 1] = { text = text, url = url } end
    end
    local unread = type(data.unread) == "number" and data.unread == data.unread and math.max(0, math.min(math.floor(data.unread), 999)) or 0
    if #lines == 0 then
        return u.sysmsg(ctx, data.state == "pending" and "still looking back over the last day: ask again in a minute"
            or "nobody said your name while you were away")
    end
    u.sysmsg(ctx, tostring(#lines) .. " said your name" .. (unread > 0 and (" · " .. tostring(unread) .. " new") or "") ..
        " · newest first, click one for its log")
    for i = 1, math.min(#lines, SHOW) do
        if lines[i].url then u.linkmsg(ctx, lines[i].text, lines[i].url) else u.sysmsg(ctx, lines[i].text) end
    end
    if #lines > SHOW then u.sysmsg(ctx, "… +" .. tostring(#lines - SHOW) .. " more on the site's said-your-name list") end
    -- opening it is looking at it: the count clears everywhere (a failure only means it shows as new again)
    if unread > 0 then account.request("Post", "/own-name/seen", {}, function() end) end
end

local function named_command(ctx)
    if not account.require_scope(ctx, "account", "the said-your-name list", WHY) then return end
    account.request("Get", "/own-name", nil, function(data, err, status, ebody)
        if type(data) ~= "table" then return u.sysmsg(ctx, why_not(status, ebody, err)) end
        show(ctx, data)
    end)
end

function M.register()
    c2.register_command("/hsnamed", named_command)
end

return M
