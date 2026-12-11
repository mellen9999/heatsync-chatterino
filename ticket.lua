-- the emote ticket, read side: how a line sent by someone signed out of heatsync carries the pictures
-- they picked. a port of the strip half of the site's shared/emote-ticket.ts, proven by
-- test/fixtures/emote-ticket.vectors.json (run by test/vectors.lua). pure: no c2, no clock.
--
-- the ticket rides a line's end as a space and three variation selectors from U+E0100-U+E01EF (they
-- draw as nothing), then maybe the dup-bypass char U+E0000, inside a /me wrapper if there is one:
--   [\1ACTION ]text[ TICKET][ U+E0000][\1]
-- every client takes it off every line it reads. the other half (put: a sender adding one) is the
-- sender's; chatterino's plugin api has no hook on an outgoing line, so the vectors' `put` cases are
-- n/a here. ticketpicks.lua asks the server what a ticket holds.
local M = { SPACE = 240 ^ 3 }

local BASE, RADIX = 0xE0100, 240
local DUP = utf8.char(0xE0000)

-- the three selectors and their space at the very end of s: { a, b, c, cut } where cut is the byte
-- length of s without them, or nil
local function tail(s)
    if #s < 13 then return nil end
    local at = #s - 12 -- the space, then three 4-byte chars
    if string.byte(s, at) ~= 32 then return nil end
    local d = {}
    for i = 0, 2 do
        local from = at + 1 + i * 4
        local ok, cp = pcall(utf8.codepoint, s, from)
        if not ok or cp < BASE or cp >= BASE + RADIX or utf8.offset(s, 2, from) ~= from + 4 then return nil end
        d[#d + 1] = cp - BASE
    end
    return { d[1], d[2], d[3], at - 1 }
end

-- the line as a person wrote it, and its ticket number if it carries one. takes the dup-bypass char
-- too, and works on a body with or without the /me wrapper (the wrapper stays where it was). anything
-- else is left as it came.
function M.strip(wire)
    if type(wire) ~= "string" then return wire, nil end
    local s = wire
    local action = #s >= 2 and s:sub(-1) == "\1" and s:byte(1) == 1
    if action then s = s:sub(1, -2) end
    if s:sub(-#DUP) == DUP then
        s = s:sub(1, -#DUP - 1)
        if s:sub(-1) == " " then s = s:sub(1, -2) end
    end
    local ticket = nil
    local d = tail(s)
    if d then
        ticket = (d[1] * RADIX + d[2]) * RADIX + d[3]
        s = s:sub(1, d[4])
    end
    return action and (s .. "\1") or s, ticket
end

-- a ticket as the url and the store name it: base 36, lower case
function M.id(n)
    if type(n) ~= "number" or n < 0 or n >= M.SPACE or n ~= math.floor(n) then return nil end
    if n == 0 then return "0" end
    local digits, out = "0123456789abcdefghijklmnopqrstuvwxyz", ""
    while n > 0 do
        local r = n % 36
        out = digits:sub(r + 1, r + 1) .. out
        n = (n - r) // 36
    end
    return out
end

return M
