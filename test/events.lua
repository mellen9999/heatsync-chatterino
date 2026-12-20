-- stream events the server fans out on a room: redeems, raids out, hype trains, polls, predictions, the
-- day's kick notices on a room link, and the youtube pinned banner. run by test/harness.lua after the plugin
-- is loaded; `lane` carries what the harness owns (the open twitch tab, the socket, the command table).
local function run(check, lane)
    local brand = require("brand")
    local store = require("store")
    local chan, commands = lane.chan, lane.commands

    -- a kick source merged into the open twitch tab (the room these frames belong to), and a youtube one
    commands["/hsmulti"]({ words = { "/hsmulti", "kick:evroom" }, channel = chan })
    commands["/hsmulti"]({ words = { "/hsmulti", "yt:@evtube" }, channel = chan })

    local function rows_since(n) -- plugin rows added after the n-th entry
        local out = {}
        for i = n + 1, #chan.added do
            local m = chan.added[i]
            if type(m) == "table" and m.init then out[#out + 1] = m.init end
        end
        return out
    end
    local function text_of(init) return init.message_text or "" end

    -- ===== redeems: kick rows with cost and typed words, on by default, one switch =====
    check(store.redeems_enabled() == true, "events: redeem rows are on by default")
    local n = #chan.added
    lane.frame({ type = "stream:redeem", platform = "kick", channel = "evroom", user = "viewer1", title = "hydrate", cost = 200, input = "drink water" })
    local got = rows_since(n)
    check(#got == 1, "events: a kick redeem draws one row in the tab the room is merged into")
    check(got[1] and got[1].highlight_color == brand.fills.teal, "events: a redeem is a teal row (channel points)")
    check(got[1] and text_of(got[1]):find('viewer1 redeemed "hydrate" (200): drink water', 1, true) ~= nil, "events: the row reads <user> redeemed \"<title>\" (<cost>): <typed words>")
    check(got[1] and text_of(got[1]):find("[K]", 1, true) ~= nil, "events: a kick redeem is tagged [K]")
    check(got[1] and (got[1].flags & c2.MessageFlag.System) ~= 0, "events: a redeem is a system row")

    n = #chan.added
    lane.frame({ type = "stream:redeem", platform = "kick", channel = "evroom", user = "viewer2", title = "sit up", cost = 50 })
    got = rows_since(n)
    check(#got == 1 and text_of(got[1]):find('viewer2 redeemed "sit up" (50)', 1, true) ~= nil and not text_of(got[1]):find("(50):", 1, true), "events: no typed words, no colon")
    n = #chan.added
    lane.frame({ type = "stream:redeem", platform = "kick", channel = "evroom", user = "viewer3", title = "free one", cost = 0 })
    got = rows_since(n)
    check(#got == 1 and not text_of(got[1]):find("(0)", 1, true), "events: a free redeem shows no cost")
    n = #chan.added
    lane.frame({ type = "stream:redeem", platform = "kick", channel = "evroom", user = "viewer3", title = "free one", cost = 0 })
    check(#rows_since(n) == 0, "events: the same redeem seen twice in a minute draws once")

    -- the typed words are a stranger's: clamped, control bytes gone, never a link
    n = #chan.added
    lane.frame({ type = "stream:redeem", platform = "kick", channel = "evroom", user = "viewer4", title = "say", cost = 1, input = "a\nb\0c " .. string.rep("x", 5000) })
    got = rows_since(n)
    check(#got == 1 and #text_of(got[1]) < 700 and not text_of(got[1]):find("%c"), "events: typed words are clamped and have no control bytes")
    local body = got[1] and got[1].elements[#got[1].elements]
    check(body and body.link == nil, "events: the typed words are plain text, never a link")

    -- a redeem for a room nobody merged, or in a shape that is not one, draws nothing and never throws
    n = #chan.added
    lane.frame({ type = "stream:redeem", platform = "kick", channel = "notmerged", user = "u", title = "t", cost = 1 })
    lane.frame({ type = "stream:redeem", platform = "kick", channel = "evroom", user = 5, title = "t", cost = 1 })
    lane.frame({ type = "stream:redeem", platform = "kick", channel = "evroom", user = "u" })
    lane.frame({ type = "stream:redeem", platform = "myspace", channel = "evroom", user = "u", title = "t" })
    lane.frame({ type = "stream:redeem", channel = "evroom", user = "u", title = "t" })
    lane.frame({ type = "stream:redeem", platform = "kick", channel = {}, user = "u", title = "t" })
    check(#rows_since(n) == 0, "events: a redeem for an unmerged room or a broken shape draws nothing")

    -- a connected twitch streamer's redeem: the open tab of that channel, no [K] tag
    n = #chan.added
    lane.frame({ type = "stream:redeem", platform = "twitch", channel = "SomeChannel", user = "tviewer", title = "hello", cost = 100 })
    got = rows_since(n)
    check(#got == 1 and text_of(got[1]):find('tviewer redeemed "hello" (100)', 1, true) ~= nil and not text_of(got[1]):find("[K]", 1, true), "events: a twitch redeem draws in that channel's own tab, untagged")
    n = #chan.added
    lane.frame({ type = "stream:redeem", platform = "twitch", channel = "noopentab", user = "tviewer", title = "hello", cost = 100 })
    check(#rows_since(n) == 0, "events: a twitch redeem for a channel with no open tab draws nothing")

    -- the switch: /hsredeems off silences them, on brings them back
    local said = {}
    local sysctx = { words = { "/hsredeems", "off" }, channel = { add_system_message = function(_, m) said[#said + 1] = m end, add_message = function() end, get_name = function() return "x" end } }
    commands["/hsredeems"](sysctx)
    check(store.redeems_enabled() == false, "events: /hsredeems off turns redeem rows off")
    n = #chan.added
    lane.frame({ type = "stream:redeem", platform = "kick", channel = "evroom", user = "viewer5", title = "quiet", cost = 5 })
    check(#rows_since(n) == 0, "events: with the switch off a redeem draws nothing")
    sysctx.words = { "/hsredeems" }
    commands["/hsredeems"](sysctx)
    check(said[#said] and said[#said]:find("off", 1, true) and said[#said]:find("/hsredeems on|off", 1, true), "events: a bare /hsredeems says it is off and how to switch")
    sysctx.words = { "/hsredeems", "on" }
    commands["/hsredeems"](sysctx)
    check(store.redeems_enabled() == true, "events: /hsredeems on turns them back on")
    lane.frame({ type = "stream:redeem", platform = "kick", channel = "evroom", user = "viewer5", title = "quiet", cost = 5 })
    check(#rows_since(n) == 1, "events: back on, the redeem draws")
end

return run
