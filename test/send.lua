-- /hskick and /hsyt: one line to the kick or youtube source merged into this tab, through your heatsync login
-- (the chat scope). nothing is sent unless you type the command; the line you type in chatterino's own box is
-- never seen. run by test/harness.lua after the plugin is loaded; `lane` carries what the harness owns.
local function run(check, lane)
    local account = require("account")
    local commands, http = lane.commands, lane.http
    local TOKEN = "hscli_sendtesttoken_0123456789"

    local tab = lane.fake_channel("sendtab")
    lane.channels[#lane.channels + 1] = tab
    local bare = lane.fake_channel("baretab")
    lane.channels[#lane.channels + 1] = bare
    local function say(cmd, ch, ...)
        local n = #ch.added
        local words = { cmd, ... }
        commands[cmd]({ words = words, channel = ch })
        local out = {}
        for i = n + 1, #ch.added do out[#out + 1] = tostring(ch.added[i]) end
        return table.concat(out, "\n")
    end
    local function sent_to(path)
        for _, r in ipairs(http.queue) do if r.url:find(path, 1, true) then return r end end
    end
    local function drop_reqs() for i = #http.queue, 1, -1 do if http.queue[i].url:find("/api/cli/", 1, true) then table.remove(http.queue, i) end end end

    commands["/hsmulti"]({ words = { "/hsmulti", "kick:sendroom" }, channel = tab })
    commands["/hsmulti"]({ words = { "/hsmulti", "yt:@sendtube" }, channel = tab })
    account.logout(function() end)
    drop_reqs()

    -- logged out: says what it needs, sends nothing
    local out = say("/hskick", tab, "hello", "there")
    check(out:find("not logged in to kick", 1, true) and out:find("/hskicklogin", 1, true) and out:find("no heatsync account needed", 1, true) and out:find("/hslogin", 1, true) and sent_to("/api/cli/kick/send") == nil, "send: logged out, /hskick says how to log in (kick alone or heatsync) and sends nothing")
    -- a login without the chat scope: says to tick it
    check(account.install(TOKEN, "2099-01-01T00:00:00.000Z", { "account" }, nil, "Mellen", 5), "send: setup install")
    out = say("/hskick", tab, "hello")
    check(out:find("tick 'chat'", 1, true) and out:find("/hskicklogin", 1, true) and sent_to("/api/cli/kick/send") == nil, "send: a login with no chat scope is told to tick it (or to use a kick login), nothing sent")
    check(account.install(TOKEN, "2099-01-01T00:00:00.000Z", { "account", "chat" }, nil, "Mellen", 5), "send: setup install with chat")

    -- the one kick source of this tab, the words after the command as the line
    out = say("/hskick", tab)
    check(out:find("usage: /hskick <text>", 1, true) and sent_to("/api/cli/kick/send") == nil, "send: no text, no request, a usage line")
    out = say("/hskick", bare, "hello")
    check(out:find("no kick chat merged into this tab", 1, true) and out:find("/hsmulti kick:<slug>", 1, true) and sent_to("/api/cli/kick/send") == nil, "send: a tab with no kick source says how to merge one")
    say("/hskick", tab, "hello", "there", "kick")
    local r = sent_to("/api/cli/kick/send")
    check(r and r.method == "POST" and r.headers["Authorization"] == "Bearer " .. TOKEN, "send: one POST to the kick send route, the token as a bearer")
    check(r and r.payload:find('"channel":"sendroom"', 1, true) and r.payload:find('"text":"hello there kick"', 1, true), "send: the body names the room and the words after the command")
    http.answer("/api/cli/kick/send", { success = true, message_id = "m1" })
    check(tab.added[#tab.added]:find("sent to kick/sendroom", 1, true), "send: a sent line says where it went (the line itself comes back through the room)")
    check(not sent_to("/api/cli/youtube/send"), "send: a kick send goes nowhere else")

    -- refusals in plain words
    local function refuse(status, code, body_extra)
        say("/hskick", tab, "x")
        local pl = body_extra or {}
        pl.error_code = code
        http.error("/api/cli/kick/send", status, pl)
        return tab.added[#tab.added]
    end
    check(refuse(403, "not_linked"):find("link kick to your heatsync account", 1, true), "send: kick not linked says to link it")
    check(refuse(429, "rate_limited"):find("too fast", 1, true), "send: sending too fast says so")
    check(refuse(404, "channel_unknown"):find("can't find that kick channel", 1, true), "send: an unknown channel says so")
    check(refuse(400, "rejected", { error = "nope" }):find("kick did not take it", 1, true), "send: a line kick refused says so")
    check(refuse(502, "upstream"):find("not answering", 1, true), "send: kick down says to try again")
    check(refuse(403, "scope_missing", { scope = "chat" }):find("tick 'chat'", 1, true), "send: a token that lost its scope says to tick it")
    check(refuse(500, nil):find("snag", 1, true), "send: a server error says so")
    drop_reqs()

    -- too long: never leaves the plugin
    out = say("/hskick", tab, string.rep("x", 501))
    check(out:find("too long", 1, true) and out:find("501", 1, true) and out:find("500", 1, true) and sent_to("/api/cli/kick/send") == nil, "send: over kick's 500 characters is said before it is sent")
    out = say("/hskick", tab, string.rep("é", 400))
    check(out == "" and sent_to("/api/cli/kick/send") ~= nil, "send: 400 two-byte characters are 400 characters, not 800")
    drop_reqs()
    out = say("/hskick", tab, string.rep("é", 1100))
    check(out:find("too long", 1, true) and sent_to("/api/cli/kick/send") == nil, "send: kick's 2048-byte cap holds too")
    drop_reqs()

    -- two kick sources in one tab: the first word names which
    commands["/hsmulti"]({ words = { "/hsmulti", "kick:otherroom" }, channel = tab })
    out = say("/hskick", tab, "hello")
    check(out:find("sendroom", 1, true) and out:find("otherroom", 1, true) and out:find("/hskick <slug> <text>", 1, true) and sent_to("/api/cli/kick/send") == nil, "send: two kick sources in a tab, it lists them and sends nothing")
    say("/hskick", tab, "otherroom", "hi", "you")
    r = sent_to("/api/cli/kick/send")
    check(r and r.payload:find('"channel":"otherroom"', 1, true) and r.payload:find('"text":"hi you"', 1, true), "send: the first word picks the source, the rest is the line")
    drop_reqs()
    out = say("/hskick", tab, "otherroom")
    check(out:find("usage", 1, true) and sent_to("/api/cli/kick/send") == nil, "send: a source name with no words is a usage line")
    commands["/hsmulti"]({ words = { "/hsmulti", "off" }, channel = tab })
    commands["/hsmulti"]({ words = { "/hsmulti", "kick:sendroom" }, channel = tab })
    commands["/hsmulti"]({ words = { "/hsmulti", "yt:@sendtube" }, channel = tab })

    -- youtube: the @handle of the source, 200 characters
    say("/hsyt", tab, "hello", "yt")
    r = sent_to("/api/cli/youtube/send")
    check(r and r.method == "POST" and r.payload:find('"channel":"@sendtube"', 1, true) and r.payload:find('"text":"hello yt"', 1, true), "send: /hsyt posts to the youtube send route with the source's @handle")
    http.answer("/api/cli/youtube/send", { success = true })
    check(tab.added[#tab.added]:find("sent to youtube/@sendtube", 1, true), "send: a sent youtube line says where it went")
    local function yt_refuse(status, code)
        say("/hsyt", tab, "x")
        http.error("/api/cli/youtube/send", status, { error_code = code })
        return tab.added[#tab.added]
    end
    check(yt_refuse(403, "not_linked"):find("link youtube to your heatsync account", 1, true), "send: youtube not linked says to link it")
    check(yt_refuse(403, "needs_post_permission"):find("allow youtube to post as you", 1, true), "send: youtube posting not allowed says to allow it")
    check(yt_refuse(409, "not_live"):find("not live", 1, true), "send: a stream that is not live says so")
    check(yt_refuse(409, "chat_disabled"):find("chat is off", 1, true), "send: chat off says so")
    check(yt_refuse(429, "quota_exhausted"):find("paused until midnight", 1, true), "send: youtube's daily quota says so")
    check(yt_refuse(400, "rejected"):find("youtube refused it", 1, true), "send: a refused line says so")
    drop_reqs()
    out = say("/hsyt", tab, string.rep("x", 201))
    check(out:find("too long", 1, true) and out:find("201", 1, true) and out:find("200", 1, true) and sent_to("/api/cli/youtube/send") == nil, "send: over youtube's 200 characters is said before it is sent")
    -- a youtube source that is not an @handle cannot be sent to (an id's case is lost in the link)
    commands["/hsmulti"]({ words = { "/hsmulti", "off" }, channel = tab })
    commands["/hsmulti"]({ words = { "/hsmulti", "yt:uc1234567890abcdefghijkl" }, channel = tab })
    out = say("/hsyt", tab, "hi")
    check(out:find("@handle", 1, true) and sent_to("/api/cli/youtube/send") == nil, "send: a youtube source linked by id says to link it by @handle to send")

    -- the token only ever rides to heatsync's own send routes
    for _, q in ipairs(http.queue) do
        if q.headers and q.headers["Authorization"] then check(q.url:find("^https://heatsync.org/api/cli/") ~= nil, "send: the token goes only to /api/cli/ (" .. q.url .. ")") end
    end
    account.logout(function() end)
    drop_reqs()
end

return run
