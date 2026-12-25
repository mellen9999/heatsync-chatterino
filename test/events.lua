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
    -- ===== raids out, hype trains, polls, predictions: one row each, each its own switch, all on =====
    local function switch(cmd, arg)
        local said2 = {}
        local c = { words = { cmd, arg }, channel = { add_system_message = function(_, m) said2[#said2 + 1] = m end, add_message = function() end, get_name = function() return "x" end } }
        commands[cmd](c)
        return said2
    end
    check(store.raids_enabled() and store.hype_enabled() and store.polls_enabled() and store.predictions_enabled(), "events: raid, hype, poll and prediction rows are all on by default")

    n = #chan.added
    lane.frame({ type = "stream:raid", platform = "twitch", channel = "SomeChannel", target = "OtherStreamer", viewers = 1234 })
    got = rows_since(n)
    check(#got == 1 and text_of(got[1]):find("somechannel raided OtherStreamer with 1234 viewers", 1, true) ~= nil, "events: a raid out reads <channel> raided <target> with <n> viewers")
    check(got[1] and got[1].highlight_color == brand.fills.purple, "events: a raid is a purple row")
    n = #chan.added
    lane.frame({ type = "stream:raid", platform = "twitch", channel = "SomeChannel", target = "OtherStreamer", viewers = 1234 })
    check(#rows_since(n) == 0, "events: the same raid seen twice draws once")
    lane.frame({ type = "stream:raid", platform = "twitch", channel = "SomeChannel", target = 5, viewers = 3 })
    lane.frame({ type = "stream:raid", platform = "twitch", channel = "SomeChannel", viewers = 3 })
    lane.frame({ type = "stream:raid", platform = "twitch", channel = "noopentab", target = "x", viewers = 3 })
    check(#rows_since(n) == 0, "events: a raid with no target, or in a channel with no open tab, draws nothing")
    n = #chan.added
    lane.frame({ type = "stream:raid", platform = "twitch", channel = "SomeChannel", target = "Tiny", viewers = "x" })
    got = rows_since(n)
    check(#got == 1 and text_of(got[1]):find("raided Tiny", 1, true) and not text_of(got[1]):find("with", 1, true), "events: a raid with no usable viewer count just says who")

    -- a kick channel landing on the room: a raid row like a raid out, held by the same /hsraids switch (the
    -- terminal words it "<from> raided in with <n> viewers")
    n = #chan.added
    lane.frame({ type = "stream:raid-in", platform = "kick", channel = "evroom", from = "Big_Raider", viewers = 346 })
    got = rows_since(n)
    check(#got == 1 and text_of(got[1]):find("Big_Raider raided in with 346 viewers", 1, true) ~= nil, "events: a kick raid in reads <from> raided in with <n> viewers")
    check(got[1] and got[1].highlight_color == brand.fills.purple and text_of(got[1]):find("[K]", 1, true) ~= nil, "events: a raid in is a purple row, tagged [K]")
    n = #chan.added
    lane.frame({ type = "stream:raid-in", platform = "kick", channel = "evroom", from = "Big_Raider", viewers = 346 })
    lane.frame({ type = "stream:raid-in", platform = "kick", channel = "evroom", viewers = 3 })
    lane.frame({ type = "stream:raid-in", platform = "kick", channel = "evroom", from = 5, viewers = 3 })
    lane.frame({ type = "stream:raid-in", platform = "twitch", channel = "SomeChannel", from = "x", viewers = 3 })
    lane.frame({ type = "stream:raid-in", platform = "kick", channel = "notmerged", from = "x", viewers = 3 })
    check(#rows_since(n) == 0, "events: a repeat, a raid in with no name, a twitch one (its own irc has it) or an unmerged room draws nothing")
    n = #chan.added
    lane.frame({ type = "stream:raid-in", platform = "kick", channel = "evroom", from = "Tiny", viewers = "x" })
    got = rows_since(n)
    check(#got == 1 and text_of(got[1]):find("Tiny raided in", 1, true) and not text_of(got[1]):find("with", 1, true), "events: a raid in with no usable count just says who")
    switch("/hsraids", "off")
    n = #chan.added
    lane.frame({ type = "stream:raid-in", platform = "kick", channel = "evroom", from = "Other", viewers = 9 })
    check(#rows_since(n) == 0, "events: /hsraids off silences raids in")
    switch("/hsraids", "on")

    -- kick's room modes (twitch's come as chatterino's own roomstate lines): the modes that moved, one plain
    -- system line each in the terminal's words, tagged [K]
    n = #chan.added
    lane.frame({ type = "stream:room-mode", platform = "kick", channel = "evroom", slow = 30, followers = 10, emote = true, subs = false })
    local lines = {}
    for i = n + 1, #chan.added do lines[#lines + 1] = chan.added[i] end
    check(#lines == 4 and lines[1] == "[K] slow mode 30s" and lines[2] == "[K] followers-only 10m" and lines[3] == "[K] emote-only on" and lines[4] == "[K] sub-only off",
        "events: each kick mode that moved is its own plain system line")
    n = #chan.added
    lane.frame({ type = "stream:room-mode", platform = "kick", channel = "evroom", slow = 0, followers = -1 })
    lane.frame({ type = "stream:room-mode", platform = "kick", channel = "evroom", followers = 0 })
    check(chan.added[n + 1] == "[K] slow mode off" and chan.added[n + 2] == "[K] followers-only off" and chan.added[n + 3] == "[K] followers-only on",
        "events: slow 0 and followers -1 read as off, followers 0 as on")
    n = #chan.added
    lane.frame({ type = "stream:room-mode", platform = "kick", channel = "evroom", slow = 30, followers = 10, emote = true, subs = false })
    check(#chan.added == n, "events: the same change seen twice in a minute (a webhook retry) draws once")
    n = #chan.added
    lane.frame({ type = "stream:room-mode", platform = "kick", channel = "evroom" })
    lane.frame({ type = "stream:room-mode", platform = "kick", channel = "evroom", slow = "x", emote = "yes" })
    lane.frame({ type = "stream:room-mode", platform = "twitch", channel = "SomeChannel", slow = 5 })
    lane.frame({ type = "stream:room-mode", platform = "kick", channel = "notmerged", slow = 5 })
    check(#chan.added == n, "events: no mode, a mode of the wrong type, a twitch frame or an unmerged room draws nothing")

    n = #chan.added
    lane.frame({ type = "stream:hype-start", platform = "twitch", channel = "SomeChannel", level = 3 })
    lane.frame({ type = "stream:hype-end", platform = "twitch", channel = "SomeChannel", level = 5 })
    got = rows_since(n)
    check(#got == 2 and text_of(got[1]):find("somechannel hype train started (level 3)", 1, true) ~= nil and text_of(got[2]):find("somechannel hype train ended at level 5", 1, true) ~= nil,
        "events: a hype train's start and end each draw a row")
    check(got[1] and got[1].highlight_color == brand.fills.olive, "events: a hype train is an olive row (stream event)")
    check(store.hype_enabled() == true, "events: hype rows are on by default (me_own's call 12-20)")
    n = #chan.added
    lane.frame({ type = "stream:hype-start", platform = "twitch", channel = "SomeChannel", level = "x" })
    check(#rows_since(n) == 1 and text_of(rows_since(n)[1]):find("(level 1)", 1, true), "events: a hype level that is no number reads as level 1")
    switch("/hshype", "off")
    n = #chan.added
    lane.frame({ type = "stream:hype-start", platform = "twitch", channel = "SomeChannel", level = 7 })
    check(#rows_since(n) == 0, "events: /hshype off silences the hype train")
    local say = switch("/hshype", nil)
    check(say[#say] and say[#say]:find("hype train rows", 1, true) and say[#say]:find("off", 1, true) and say[#say]:find("/hshype on|off", 1, true), "events: a bare /hshype says what it is, that it is off, and how to switch it")
    switch("/hshype", "on")
    lane.frame({ type = "stream:hype-start", platform = "twitch", channel = "SomeChannel", level = 7 })
    check(#rows_since(n) == 1, "events: /hshype on brings it back")

    -- where the train stands re-words its one row in place (the client finds it in the tab by its words)
    local function seen() -- what the tab holds: every drawn row's words, as chatterino's snapshot would give them
        chan.msgs = {}
        for i = 1, #chan.added do
            local m = chan.added[i]
            if type(m) == "table" and m.init then chan.msgs[#chan.msgs + 1] = { message_text = m.init.message_text } end
        end
    end
    lane.frame({ type = "stream:hype-end", platform = "twitch", channel = "SomeChannel", level = 9 })
    n = #chan.added
    lane.frame({ type = "stream:hype-start", platform = "twitch", channel = "SomeChannel", level = 11 })
    seen()
    local nrep = #chan.replaced
    lane.frame({ type = "stream:hype-progress", platform = "twitch", channel = "SomeChannel", level = 2, percent = 40 })
    check(#chan.replaced == nrep + 1 and #rows_since(n) == 1, "events: a hype standing re-words the train's open row, it adds none")
    local rep = chan.replaced[#chan.replaced]
    check(rep and rep.new and text_of(rep.new.init):find("somechannel hype train level 2 · 40%", 1, true) ~= nil, "events: the standing reads <channel> hype train level N · P%")
    check(rep and rep.new.init.highlight_color == brand.fills.olive, "events: the standing is an olive row")
    chan.msgs[#chan.msgs] = { message_text = rep.new.init.message_text } -- the client now holds the re-worded row
    n = #chan.added
    lane.frame({ type = "stream:hype-progress", platform = "twitch", channel = "SomeChannel", level = 2, percent = 55.9 })
    local nrep2 = #chan.replaced
    check(nrep2 == nrep + 2 and #rows_since(n) == 0 and text_of(chan.replaced[nrep2].new.init):find("level 2 · 55%", 1, true) ~= nil, "events: the next standing re-words again, a whole percent")
    lane.frame({ type = "stream:hype-progress", platform = "twitch", channel = "SomeChannel", level = 2, percent = 55 })
    check(#chan.replaced == nrep2, "events: the same standing twice draws once")
    for _, bad in ipairs({ { level = 2 }, { level = 2, percent = -1 }, { level = 2, percent = 101 }, { level = 2, percent = "x" } }) do
        lane.frame({ type = "stream:hype-progress", platform = "twitch", channel = "SomeChannel", level = bad.level, percent = bad.percent })
    end
    check(#chan.replaced == nrep2 and #rows_since(n) == 0, "events: a standing with no usable percent draws nothing")
    -- the row was never there to find (scrolled off): the standing is a row of its own, never an error
    chan.msgs = {}
    lane.frame({ type = "stream:hype-progress", platform = "twitch", channel = "SomeChannel", level = 3, percent = 10 })
    check(#chan.replaced == nrep2 and #rows_since(n) == 1 and text_of(rows_since(n)[1]):find("level 3 · 10%", 1, true) ~= nil, "events: a train row that is gone gets a fresh row for the standing")
    lane.frame({ type = "stream:hype-end", platform = "twitch", channel = "SomeChannel", level = 3 })
    n = #chan.added
    lane.frame({ type = "stream:hype-progress", platform = "twitch", channel = "SomeChannel", level = 1, percent = 5 })
    check(#chan.replaced == nrep2 and #rows_since(n) == 1, "events: after the end the next standing is a fresh row, the ended train is not rewritten")
    switch("/hshype", "off")
    n = #chan.added
    lane.frame({ type = "stream:hype-progress", platform = "twitch", channel = "SomeChannel", level = 4, percent = 20 })
    check(#rows_since(n) == 0 and #chan.replaced == nrep2, "events: /hshype off silences the standing too")
    switch("/hshype", "on")

    -- shoutouts ride the raids switch
    n = #chan.added
    lane.frame({ type = "stream:shoutout", platform = "twitch", channel = "SomeChannel", dir = "out", user = "BigFriend", viewers = 80 })
    lane.frame({ type = "stream:shoutout", platform = "twitch", channel = "SomeChannel", dir = "in", user = "OtherFriend", viewers = 12 })
    got = rows_since(n)
    check(#got == 2 and text_of(got[1]):find("somechannel shoutout to BigFriend", 1, true) ~= nil and text_of(got[2]):find("somechannel OtherFriend shouted us out", 1, true) ~= nil, "events: a shoutout reads shoutout to <name> / <name> shouted us out")
    check(got[1] and got[1].highlight_color == brand.fills.olive, "events: a shoutout is an olive row")
    n = #chan.added
    lane.frame({ type = "stream:shoutout", platform = "twitch", channel = "SomeChannel", dir = "out", user = "BigFriend", viewers = 80 })
    lane.frame({ type = "stream:shoutout", platform = "twitch", channel = "SomeChannel", dir = "sideways", user = "x" })
    lane.frame({ type = "stream:shoutout", platform = "twitch", channel = "SomeChannel", dir = "out" })
    lane.frame({ type = "stream:shoutout", platform = "twitch", channel = "SomeChannel", dir = "out", user = 5 })
    check(#rows_since(n) == 0, "events: a repeat shoutout, a bad direction or a nameless one draws nothing")
    switch("/hsraids", "off")
    lane.frame({ type = "stream:shoutout", platform = "twitch", channel = "SomeChannel", dir = "out", user = "Quiet" })
    check(#rows_since(n) == 0, "events: /hsraids off silences shoutouts")
    switch("/hsraids", "on")

    n = #chan.added
    lane.frame({ type = "stream:poll", platform = "twitch", channel = "SomeChannel", phase = "begin", id = "poll-1", message = "poll: best snack? — chips / fruit" })
    lane.frame({ type = "stream:poll", platform = "twitch", channel = "SomeChannel", phase = "begin", id = "poll-1", message = "poll: best snack? — chips / fruit" })
    lane.frame({ type = "stream:poll", platform = "twitch", channel = "SomeChannel", phase = "end", id = "poll-1", message = "poll ended: best snack? — chips 60% · fruit 40%" })
    got = rows_since(n)
    check(#got == 2 and text_of(got[1]):find("poll: best snack? — chips / fruit", 1, true) and text_of(got[2]):find("poll ended: best snack?", 1, true), "events: a poll's open and close draw a row each, a repeat of one draws once")
    check(got[1] and got[1].highlight_color == brand.fills.olive, "events: a poll is an olive row")
    n = #chan.added
    lane.frame({ type = "stream:poll", platform = "twitch", channel = "SomeChannel", phase = "begin", id = "poll-2", message = string.rep("p", 5000) })
    got = rows_since(n)
    check(#got == 1 and #text_of(got[1]) < 700, "events: the server's words are clamped on arrival")
    lane.frame({ type = "stream:poll", platform = "twitch", channel = "SomeChannel", phase = "begin", id = "poll-3" })
    lane.frame({ type = "stream:poll", platform = "twitch", channel = "SomeChannel", phase = "begin", id = "poll-4", message = 5 })
    check(#rows_since(n) == 1, "events: a poll with no words draws nothing")

    n = #chan.added
    for _, ph in ipairs({ { "begin", "prediction: win? — yes / no" }, { "lock", "prediction locked: win?" }, { "end", "prediction result: win? — yes won" } }) do
        lane.frame({ type = "stream:prediction", platform = "twitch", channel = "SomeChannel", phase = ph[1], id = "pred-1", message = ph[2] })
    end
    got = rows_since(n)
    check(#got == 3 and text_of(got[2]):find("prediction locked", 1, true) and got[3].highlight_color == brand.fills.olive, "events: a prediction's three phases draw three olive rows")
    switch("/hspolls", "off")
    switch("/hspredictions", "off")
    n = #chan.added
    lane.frame({ type = "stream:poll", platform = "twitch", channel = "SomeChannel", phase = "begin", id = "poll-9", message = "poll: off?" })
    lane.frame({ type = "stream:prediction", platform = "twitch", channel = "SomeChannel", phase = "begin", id = "pred-9", message = "prediction: off?" })
    check(#rows_since(n) == 0, "events: /hspolls off and /hspredictions off silence them")
    switch("/hspolls", "on")
    switch("/hspredictions", "on")
    lane.frame({ type = "stream:poll", platform = "twitch", channel = "SomeChannel", phase = "begin", id = "poll-9", message = "poll: off?" })
    check(#rows_since(n) == 1, "events: back on, a poll draws again")
    switch("/hsraids", "off")
    n = #chan.added
    lane.frame({ type = "stream:raid", platform = "twitch", channel = "SomeChannel", target = "NewTarget", viewers = 9 })
    check(#rows_since(n) == 0, "events: /hsraids off silences raids")
    switch("/hsraids", "on")
    lane.frame({ type = "stream:raid", platform = "twitch", channel = "SomeChannel", target = "NewTarget", viewers = 9 })
    check(#rows_since(n) == 1, "events: /hsraids on brings them back")

    -- ===== the day's kick subs and kicks, sent once on a room link =====
    local navy = brand.fills.navy
    n = #chan.added
    lane.frame({ type = "kick-sub-event", platform = "kick", channel = "evroom", eventType = "new", username = "liveone", message = "liveone subscribed", id = "kn-live", timestamp = 5 })
    check(#rows_since(n) == 1, "events: a live kick sub draws (as before)")
    n = #chan.added
    lane.frame({ type = "kick-notices-backfill", channel = "evroom", notices = {
        { type = "kick-kicks-event", platform = "kick", channel = "evroom", id = "kn-b2", timestamp = 20, username = "gifty", amount = 50, giftName = "Rage", message = "" },
        { type = "kick-sub-event", platform = "kick", channel = "evroom", id = "kn-b1", timestamp = 10, eventType = "renewal", username = "oldsub", message = "oldsub resubscribed" },
        { type = "kick-sub-event", platform = "kick", channel = "evroom", id = "kn-live", timestamp = 5, eventType = "new", username = "liveone", message = "liveone subscribed" },
        { type = "kick-chat-message", id = "no" }, "junk", 7,
    } })
    got = rows_since(n)
    check(#got == 2, "events: the day's notices draw, a line already seen live does not draw twice, junk is skipped")
    check(got[1] and text_of(got[1]):find("oldsub resubscribed", 1, true) and got[2] and text_of(got[2]):find("50 KICKs", 1, true), "events: they come oldest first")
    check(got[1] and got[1].highlight_color == navy, "events: a notice is a navy row, like the live one")
    n = #chan.added
    lane.frame({ type = "kick-notices-backfill", channel = "evroom", notices = { { type = "kick-sub-event", platform = "kick", channel = "evroom", id = "kn-b1", timestamp = 10, eventType = "renewal", username = "oldsub", message = "oldsub resubscribed" } } })
    lane.frame({ type = "kick-sub-event", platform = "kick", channel = "evroom", eventType = "renewal", username = "oldsub", message = "oldsub resubscribed", id = "kn-b1", timestamp = 10 })
    check(#rows_since(n) == 0, "events: a rejoin's backfill and a replayed live frame of the same id draw nothing new")
    n = #chan.added
    lane.frame({ type = "kick-notices-backfill", channel = "unmerged", notices = { { type = "kick-sub-event", platform = "kick", channel = "unmerged", id = "kn-z", eventType = "new", username = "z", message = "z subscribed" } } })
    lane.frame({ type = "kick-notices-backfill", channel = "evroom", notices = "nope" })
    lane.frame({ type = "kick-notices-backfill", channel = "evroom" })
    check(#rows_since(n) == 0, "events: a backfill for an unmerged room, or of a broken shape, draws nothing")
    check(store.subs_enabled() == true, "events: sub and KICKs rows are on by default")
    switch("/hssubs", "off")
    n = #chan.added
    lane.frame({ type = "kick-sub-event", platform = "kick", channel = "evroom", eventType = "new", username = "quietsub", message = "quietsub subscribed", id = "kn-q1", timestamp = 30 })
    lane.frame({ type = "kick-kicks-event", platform = "kick", channel = "evroom", username = "quietgift", amount = 10, giftName = "x", message = "", id = "kn-q2", timestamp = 31 })
    lane.frame({ type = "kick-notices-backfill", channel = "evroom", notices = { { type = "kick-sub-event", platform = "kick", channel = "evroom", id = "kn-q3", eventType = "new", username = "q3", message = "q3 subscribed" } } })
    check(#rows_since(n) == 0, "events: /hssubs off silences kick subs, KICKs and the backfill")
    switch("/hssubs", "on")
    lane.frame({ type = "kick-sub-event", platform = "kick", channel = "evroom", eventType = "new", username = "loudsub", message = "loudsub subscribed", id = "kn-l1", timestamp = 32 })
    check(#rows_since(n) == 1, "events: /hssubs on brings them back")
    store.set_backfill(false)
    n = #chan.added
    lane.frame({ type = "kick-notices-backfill", channel = "evroom", notices = { { type = "kick-sub-event", platform = "kick", channel = "evroom", id = "kn-nb", eventType = "new", username = "nb", message = "nb subscribed" } } })
    check(#rows_since(n) == 0, "events: with history backfill off the day's notices are not loaded")
    store.set_backfill(true)

    -- ===== youtube's own pinned banner, in the tab the youtube source is merged into =====
    local function pin_rows(since)
        local out = {}
        for i = since + 1, #chan.added do
            local m = chan.added[i]
            out[#out + 1] = type(m) == "table" and m.init and m.init.message_text or tostring(m)
        end
        return out
    end
    n = #chan.added
    lane.frame({ type = "pin:set", platform = "youtube", channel = "@EvTube", source = "youtube",
        pin = { id = "yt:A1", message_id = "ChwKGkNOdi1", username = "Mod Person", display_name = "Mod Person", content = "read the rules", ts = 1, pinned_at = 2 } })
    local pr = pin_rows(n)
    check(#pr == 1 and pr[1]:find("read the rules", 1, true) and pr[1]:find("Mod Person", 1, true), "events: a youtube pinned banner shows in the tab the youtube source is merged into")
    local pel = chan.added[#chan.added].init.elements
    check(pel[1].text == "[Y]" and pel[2].text == "📌 pinned", "events: a youtube pin is tagged [Y]")
    check(pel[#pel].link == nil, "events: a youtube pin has no jump link (its message is not in a twitch tab)")
    n = #chan.added
    lane.frame({ type = "pin:set", platform = "youtube", channel = "@evtube", source = "youtube",
        pin = { id = "yt:A1", username = "Mod Person", content = "read the rules" } })
    check(#pin_rows(n) == 0, "events: the same youtube pin id shows once")
    lane.frame({ type = "pin:clear", platform = "youtube", channel = "@evtube", source = "youtube" })
    pr = pin_rows(n)
    check(#pr == 1 and pr[1]:find("[Y]", 1, true) and pr[1]:find("pin cleared", 1, true), "events: a cleared youtube pin says so")
    n = #chan.added
    lane.frame({ type = "pin:set", platform = "youtube", channel = "@notmerged", source = "youtube", pin = { id = "yt:B", username = "m", content = "x" } })
    lane.frame({ type = "pin:set", platform = "youtube", channel = 5, pin = { id = "yt:C", username = "m", content = "x" } })
    lane.frame({ type = "pin:set", platform = "youtube", channel = "@evtube", pin = "nope" })
    check(#pin_rows(n) == 0, "events: a youtube pin for an unmerged room or a broken shape shows nothing")
    require("store").set_pin(false)
    lane.frame({ type = "pin:set", platform = "youtube", channel = "@evtube", source = "youtube", pin = { id = "yt:D", username = "m", content = "off" } })
    check(#pin_rows(n) == 0, "events: /hspin off hides a youtube pin too")
    require("store").set_pin(true)
end

return run
