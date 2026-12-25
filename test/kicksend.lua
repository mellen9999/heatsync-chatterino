-- /hskicklogin and /hskick with a kick login kept on this device: no heatsync account. the pairing hands the
-- plugin kick's own login once, the person answers "is that you?", and a line goes straight to kick's chat api.
-- run by test/harness.lua after the plugin is loaded; `lane` carries what the harness owns.
local function run(check, lane)
    local account = require("account")
    local kd = require("kickdevice")
    local net = require("net")
    local commands, http, advance = lane.commands, lane.http, lane.advance

    local A1, R1 = "KICKACCESS_one_0123456789", "KICKREFRESH_one_0123456789"
    local A2, R2 = "KICKACCESS_two_0123456789", "KICKREFRESH_two_0123456789"
    local A3, R3 = "KICKACCESS_three_012345678", "KICKREFRESH_three_01234567"
    local KICK_API = "https://api.kick.com/public/v1/"

    local tab = lane.fake_channel("kicksendtab")
    lane.channels[#lane.channels + 1] = tab
    local function say(cmd, ...)
        local n = #tab.added
        commands[cmd]({ words = { cmd, ... }, channel = tab })
        local out = {}
        for i = n + 1, #tab.added do out[#out + 1] = tostring(tab.added[i]) end
        return table.concat(out, "\n")
    end
    local function last() return tostring(tab.added[#tab.added]) end
    local function find(pattern)
        for _, r in ipairs(http.queue) do if r.url:find(pattern, 1, true) then return r end end
    end
    local function clear()
        for i = #http.queue, 1, -1 do table.remove(http.queue, i) end
    end
    local function file() return net.read_data("kicklogin.txt") or "" end
    -- the revoke's json body names the platform, the token and which kind it is
    local function revokes(r, token, hint)
        local p = r and r.payload or ""
        return p:find('"platform":"kick"', 1, true) and p:find('"token":"' .. token .. '"', 1, true) and p:find('"token_type_hint":"' .. hint .. '"', 1, true)
    end
    local function grant(a, r, extra)
        local g = { platform = "kick", access_token = a, refresh_token = r, expires_in = 3600, login = "Me_own", user_id = "7" }
        for k, v in pairs(extra or {}) do g[k] = v end
        return { status = "grant", grant = g }
    end
    -- a full login: start, the code typed, the grant polled, the answer
    local function login(a, r, extra, answer)
        clear()
        say("/hskicklogin")
        http.answer("/api/cli/pair/start", { device_code = "devcode-kick-12345", user_code = "KICK-1234", verification_uri = "https://heatsync.org/cli", interval = 2, expires_in = 300 })
        advance(2100)
        http.answer("/api/cli/pair/poll", grant(a, r, extra))
        if answer then return say("/hskicklogin", answer) end
    end

    account.logout(function() end)
    kd.logout(function() end)
    clear()
    commands["/hsmulti"]({ words = { "/hsmulti", "kick:kroom" }, channel = tab })
    commands["/hsmulti"]({ words = { "/hsmulti", "kick:otherkroom" }, channel = tab })
    commands["/hsmulti"]({ words = { "/hsmulti", "kick:otherkroom" }, channel = tab }) -- again: still one source each
    commands["/hsmulti"]({ words = { "/hsmulti", "off" }, channel = tab })
    commands["/hsmulti"]({ words = { "/hsmulti", "kick:kroom" }, channel = tab })

    -- ---- logged out: says how, sends nothing ----
    local out = say("/hskick", "hello")
    check(out:find("not logged in to kick", 1, true) and out:find("/hskicklogin", 1, true) and not find("kick.com"), "kick login: with no login /hskick says to run /hskicklogin and sends nothing")
    check(say("/hskicklogout"):find("not logged in: kick", 1, true), "kick login: logging out with no login says so")
    check(say("/hskicklogin", "maybe"):find("usage", 1, true), "kick login: an odd word after /hskicklogin is a usage line")
    check(say("/hskicklogin", "yes"):find("nothing to answer", 1, true), "kick login: yes with nothing waiting says so")

    -- ---- the pairing: a grant pair, no heatsync token ----
    say("/hskicklogin")
    local start = find("/api/cli/pair/start")
    check(start and start.method == "POST" and start.headers["Authorization"] == nil and start.payload:find('"grant":"kick"', 1, true) and start.payload:find('"label":"chatterino"', 1, true),
        "kick login: start is a tokenless POST asking for a kick grant, labelled chatterino")
    http.answer("/api/cli/pair/start", { device_code = "devcode-kick-12345", user_code = "KICK-1234", verification_uri = "https://heatsync.org/cli", interval = 2, expires_in = 300 })
    local said = table.concat((function() local t = {} for _, m in ipairs(tab.added) do t[#t + 1] = tostring(m) end return t end)(), "\n")
    check(said:find("KICK-1234", 1, true) and said:find("not a heatsync account", 1, true) and said:find("heatsync makes no account", 1, true),
        "kick login: shows the code and says it is a kick login, not a heatsync account")
    local linked = false
    for _, m in ipairs(tab.added) do
        if type(m) == "table" and m.init then
            for _, e in ipairs(m.init.elements) do if e.link and e.link.type == c2.LinkType.Url and e.link.value == "https://heatsync.org/cli" then linked = true end end
        end
    end
    check(linked, "kick login: a clickable link to heatsync.org/cli is offered")
    -- a heatsync logout does not end a kick pairing
    say("/hslogout")
    advance(2100)
    check(find("/api/cli/pair/poll") ~= nil, "kick login: /hslogout leaves a kick pairing alone")
    http.answer("/api/cli/pair/poll", { status = "pending" })
    advance(2100)
    check(find("/api/cli/pair/poll") ~= nil, "kick login: pending polls again")
    http.answer("/api/cli/pair/poll", { status = "grant", grant = { platform = "twitch", access_token = A1, refresh_token = R1, expires_in = 3600, login = "x" } })
    check(last():find("unexpected", 1, true) and not kd.logged_in() and file() == "", "kick login: a grant for another platform is refused, nothing kept")
    advance(10000)
    check(find("/api/cli/pair/poll") == nil, "kick login: polling stops once a grant came")

    -- ---- held until the person answers; never on disk before ----
    login(A1, R1)
    check(last():find("signed in as me_own on kick", 1, true) and last():find("is that you?", 1, true) and last():find("/hskicklogin yes", 1, true), "kick login: asks whose login it is before keeping it")
    check(not kd.logged_in() and file() == "", "kick login: nothing is written before the answer")
    check(say("/hskick", "hi"):find("answer first", 1, true) and find("kick.com") == nil, "kick login: a send before the answer says to answer, sends nothing")
    check(not net.redact("x " .. A1 .. " y"):find(A1, 1, true) and not net.redact(R1):find(R1, 1, true), "kick login: a waiting login's tokens are scrubbed from the log")

    -- no: ended at kick, nothing kept
    out = say("/hskicklogin", "no")
    local rv = find("/api/cli/platform/revoke")
    check(rv and rv.url == "https://heatsync.org/api/cli/platform/revoke" and rv.method == "POST" and rv.headers["Content-Type"] == "application/json" and rv.headers["Authorization"] == nil and rv.headers["Origin"] == nil
        and revokes(rv, R1, "refresh_token"),
        "kick login: no ends it through heatsync by the refresh token, json, with no heatsync token")
    http.answer("/api/cli/platform/revoke", { revoked = true })
    check(find("/api/cli/platform/revoke") == nil and find("id.kick.com") == nil, "kick login: one call, and none to kick's own revoke")
    check(last():find("not saved", 1, true) and last():find("was ended", 1, true) and not kd.logged_in() and file() == "", "kick login: no keeps nothing and says the login was ended")
    -- no, and heatsync cannot be reached: said, with where to end it
    login(A1, R1)
    say("/hskicklogin", "no")
    http.fail("/api/cli/platform/revoke")
    check(last():find("could not be reached", 1, true) and last():find("kick.com", 1, true) and file() == "", "kick login: no, with kick unreachable, says where to end it by hand")

    -- ---- yes: kept ----
    login(A1, R1)
    out = say("/hskicklogin", "yes")
    check(out:find("logged in ✓ — kick: me_own · no heatsync account needed", 1, true) and kd.logged_in() and kd.name() == "me_own", "kick login: yes keeps it, in the terminal's words")
    check(file():find(A1, 1, true) and file():find(R1, 1, true), "kick login: it is kept in the plugin's data folder")
    check(not account.logged_in(), "kick login: no heatsync login was made")
    check(require("kickdevice").status_line():find("me_own", 1, true) and not require("kickdevice").status_line():find(A1, 1, true), "kick login: the status line names the login and never the token")

    -- ---- a send: slug -> id once, then the line ----
    clear()
    say("/hskick", "hello", "there")
    local ch = find("/public/v1/channels?slug=kroom")
    check(ch and ch.method == "GET" and ch.headers["Authorization"] == "Bearer " .. A1 and find("heatsync.org") == nil, "kick send: asks kick for the room's id with the login's token, nothing goes to heatsync")
    http.answer("/public/v1/channels", { data = { { broadcaster_user_id = 555, slug = "kroom" } } })
    local post = find("/public/v1/chat")
    check(post and post.method == "POST" and post.url == KICK_API .. "chat" and post.headers["Authorization"] == "Bearer " .. A1, "kick send: one POST to kick's chat api as a bearer")
    check(post and post.payload:find('"content":"hello there"', 1, true) and post.payload:find('"broadcaster_user_id":555', 1, true) and not post.payload:find("555.0", 1, true) and post.payload:find('"type":"user"', 1, true),
        "kick send: the words, type user, the id as a whole number")
    http.answer("/public/v1/chat", { data = { is_sent = true, message_id = "m1" }, message = "OK" })
    check(last():find("sent to kick/kroom", 1, true), "kick send: a taken line says where it went")
    say("/hskick", "again")
    check(find("/public/v1/channels") == nil and find("/public/v1/chat") ~= nil, "kick send: the room's id is asked once")
    http.answer("/public/v1/chat", { data = { is_sent = true } })
    -- no word on a taken line is a taken line
    say("/hskick", "quiet")
    http.answer("/public/v1/chat", {})
    check(last():find("sent to kick/kroom", 1, true), "kick send: a 2xx that says nothing of the line is a line taken")

    -- ---- too long: said before it leaves ----
    out = say("/hskick", string.rep("x", 501))
    check(out:find("too long", 1, true) and find("/public/v1/chat") == nil, "kick send: over kick's 500 characters is said before it is sent")

    -- ---- refusals, in the words the terminal uses ----
    local function refuse(status, body)
        say("/hskick", "x")
        http.error("/public/v1/chat", status, body)
        return last()
    end
    check(refuse(400, { message = "FOLLOWERS_ONLY_ERROR" }) == "[heatsync] followers-only mode — follow the channel to chat", "kick send: followers-only room")
    check(refuse(403, { message = "USER_BANNED_ERROR" }):find("you are banned from this channel", 1, true), "kick send: a ban is said as a ban, not a missing permission")
    check(refuse(400, "subscribers only"):find("subscribers-only — sub to chat here", 1, true), "kick send: a plain-text body is read too")
    check(refuse(400, { message = "slow mode: wait 7 seconds" }):find("slow mode — wait 7s", 1, true), "kick send: slow mode says how long kick said")
    check(refuse(400, { message = "slow mode" }):find("slow mode — please wait a moment", 1, true), "kick send: slow mode with no number")
    check(refuse(429, {}):find("too fast — wait a moment", 1, true), "kick send: too fast")
    check(refuse(429, { message = "try again in 3 seconds" }):find("too fast — wait 3s", 1, true), "kick send: too fast with the wait kick named")
    check(refuse(502, "<html>"):find("kick had a problem — try again in a minute", 1, true), "kick send: kick down")
    check(refuse(403, {}):find("this login can't do that — run: /hskicklogin", 1, true), "kick send: no permission says to log in again")
    check(refuse(400, { message = "bad request" }):find("not sent — kick did not take it", 1, true), "kick send: words kick did not give are not guessed")
    check(refuse(400, { message = "Your message contains a banned word" }):find("not sent — kick did not take it", 1, true), "kick send: a banned word is not a ban on you")
    say("/hskick", "x")
    http.answer("/public/v1/chat", { data = { is_sent = false }, message = "you are banned" })
    check(last():find("you are banned from this channel", 1, true), "kick send: a 200 that says it was not delivered is a refusal")
    say("/hskick", "x")
    http.error("/public/v1/chat", nil, nil) -- the connection went with no status at all
    check(last():find("no answer from kick — the line may still have gone through", 1, true), "kick send: no answer at all says the line may have gone through")

    -- ---- an unknown room ----
    commands["/hsmulti"]({ words = { "/hsmulti", "off" }, channel = tab })
    commands["/hsmulti"]({ words = { "/hsmulti", "kick:ghostroom" }, channel = tab })
    say("/hskick", "hi")
    http.error("/public/v1/channels", 404, { message = "not found" })
    check(last():find("kick can't find that channel or user", 1, true) and find("/public/v1/chat") == nil, "kick send: an unknown room says so and sends nothing")
    commands["/hsmulti"]({ words = { "/hsmulti", "off" }, channel = tab })
    commands["/hsmulti"]({ words = { "/hsmulti", "kick:kroom" }, channel = tab })

    -- ---- a 401 renews once through heatsync, which stores nothing, and tries again ----
    clear()
    say("/hskick", "after renew")
    http.error("/public/v1/chat", 401, { message = "unauthenticated" })
    local rf = find("/api/cli/platform/refresh")
    check(rf and rf.method == "POST" and rf.headers["Authorization"] == nil and rf.payload:find('"platform":"kick"', 1, true) and rf.payload:find(R1, 1, true), "kick renew: the refresh token goes to heatsync's refresh route with no heatsync token")
    http.answer("/api/cli/platform/refresh", { access_token = A2, refresh_token = R2, expires_in = 3600, expires_at = "2099-01-01T00:00:00.000Z" })
    local again = find("/public/v1/chat")
    check(again and again.headers["Authorization"] == "Bearer " .. A2 and again.payload:find("after renew", 1, true), "kick renew: the same line is tried once more with the fresh token")
    http.answer("/public/v1/chat", { data = { is_sent = true } })
    check(last():find("sent to kick/kroom", 1, true), "kick renew: and it goes")
    check(file():find(A2, 1, true) and file():find(R2, 1, true) and not file():find(A1, 1, true) and not file():find(R1, 1, true), "kick renew: the renewed login replaces the old on disk")
    check(not net.redact(A2):find(A2, 1, true) and not net.redact(R2):find(R2, 1, true), "kick renew: the new tokens are scrubbed from the log")
    -- a second 401 after a renew is not a loop
    say("/hskick", "x")
    http.error("/public/v1/chat", 401, {})
    http.answer("/api/cli/platform/refresh", { access_token = A3, refresh_token = R3, expires_in = 3600 })
    http.error("/public/v1/chat", 401, {})
    check(last():find("not sent — kick did not take it", 1, true) and find("/api/cli/platform/refresh") == nil and find("/public/v1/chat") == nil, "kick renew: a line refused again after a renew is said, not retried again")

    -- renew down (heatsync does not answer): the login is kept
    say("/hskick", "x")
    http.error("/public/v1/chat", 401, {})
    http.error("/api/cli/platform/refresh", 503, { error_code = "upstream" })
    check(last():find("couldn't renew your kick login", 1, true) and kd.logged_in(), "kick renew: heatsync not answering keeps the login and says to try again")

    -- renew refused (kick turned the login down for good): ended in plain words
    say("/hskick", "x")
    http.error("/public/v1/chat", 401, {})
    http.error("/api/cli/platform/refresh", 401, { error_code = "refresh_refused" })
    check(last():find("your kick login ended — log in again: /hskicklogin", 1, true) and not kd.logged_in() and file() == "", "kick renew: a refused renewal ends the login in plain words and wipes the file")
    check(say("/hskick", "x"):find("not logged in to kick", 1, true), "kick renew: afterwards /hskick asks for a login")

    -- ---- a token near its end is renewed before it is used ----
    login(A1, R1, { expires_in = 300 }, "yes")
    clear()
    say("/hskick", "early")
    check(find("/api/cli/platform/refresh") ~= nil and find("/public/v1/chat") == nil, "kick renew: a token near its end is renewed before the line goes")
    http.answer("/api/cli/platform/refresh", { access_token = A2, refresh_token = R2, expires_in = 3600 })
    http.answer("/public/v1/channels", { data = { { broadcaster_user_id = 555 } } })
    check(find("/public/v1/chat") and find("/public/v1/chat").headers["Authorization"] == "Bearer " .. A2, "kick renew: the line goes with the fresh token")
    http.answer("/public/v1/chat", { data = { is_sent = true } })

    -- ---- a heatsync login with the chat scope is used first, like the terminal ----
    clear()
    check(account.install("hscli_kicksendtoken_0123456789", "2099-01-01T00:00:00.000Z", { "account", "chat" }, nil, "Me_own", 5), "kick send: setup a heatsync login")
    say("/hskick", "via heatsync")
    check(find("/api/cli/kick/send") and not find("api.kick.com"), "kick send: a heatsync login with the chat scope sends through heatsync as before")
    clear()
    account.logout(function() end)
    clear()
    -- a heatsync login without it falls to the kick login on this device
    check(account.install("hscli_kicksendtoken_0123456789", "2099-01-01T00:00:00.000Z", { "account" }, nil, "Me_own", 5), "kick send: setup a heatsync login with no chat scope")
    say("/hskick", "own login")
    check(find("/public/v1/chat") and not find("/api/cli/kick/send"), "kick send: with no chat scope the kick login on this device sends")
    http.answer("/public/v1/chat", { data = { is_sent = true } })
    account.logout(function() end)
    clear()

    -- ---- logout: ended at kick, forgotten here ----
    out = say("/hskicklogout")
    check(find("/api/cli/platform/revoke") ~= nil and find("id.kick.com") == nil and not kd.logged_in() and file() == "", "kick logout: forgotten here at once, and ended through heatsync")
    http.answer("/api/cli/platform/revoke", { revoked = true })
    check(last():find("logged out ✓ — kick", 1, true), "kick logout: says so when kick took it")
    check(say("/hskick", "x"):find("not logged in to kick", 1, true), "kick logout: a send after it asks for a login")
    for _, how in ipairs({ { 404, {} }, { 502, { error_code = "upstream" } }, { "timeout" } }) do
        login(A1, R1, nil, "yes")
        say("/hskicklogout")
        check(not kd.logged_in() and file() == "", "kick logout: forgotten before any answer (" .. how[1] .. ")")
        if how[2] then http.error("/api/cli/platform/revoke", how[1], how[2]) else http.fail("/api/cli/platform/revoke") end
        check(last():find("logged out here. kick could not be reached", 1, true) and last():find("kick.com", 1, true) and find("/api/cli/platform/revoke") == nil and file() == "",
            "kick logout: " .. how[1] .. " says where to end the login by hand, and is not retried")
    end
    -- with no refresh token the access token ends it
    login(A1, nil, nil, "yes")
    say("/hskicklogout")
    check(revokes(find("/api/cli/platform/revoke"), A1, "access_token"), "kick logout: a login with no refresh token is ended by its access token")
    http.answer("/api/cli/platform/revoke", { revoked = true })

    -- ---- the law of where a token goes ----
    local bad = {}
    for _, r in ipairs(http.all) do
        local url, auth, body = r.url, r.headers and r.headers["Authorization"], r.payload or ""
        local with_kick = url:find("KICKACCESS", 1, true) or url:find("KICKREFRESH", 1, true) or body:find("KICKACCESS", 1, true) or body:find("KICKREFRESH", 1, true) or (auth and auth:find("KICKACCESS", 1, true))
        if auth and auth:find("KICKACCESS", 1, true) and url:sub(1, #KICK_API) ~= KICK_API then bad[#bad + 1] = "bearer to " .. url end
        if with_kick and not (url:sub(1, #KICK_API) == KICK_API or url == "https://heatsync.org/api/cli/platform/refresh" or url == "https://heatsync.org/api/cli/platform/revoke") then
            bad[#bad + 1] = "a kick token to " .. url
        end
        if url:find("^https://heatsync%.org/api/cli/platform/refresh") and auth then bad[#bad + 1] = "a heatsync token on a renewal" end
        -- the access token goes to heatsync only to end a login that has no refresh token
        if url:find("^https://heatsync%.org") and (url:find("KICKACCESS", 1, true) or (body:find("KICKACCESS", 1, true) and not url:find("/platform/revoke$"))) then bad[#bad + 1] = "a kick access token to heatsync" end
        if url:find("id.kick.com", 1, true) then bad[#bad + 1] = "a call to kick's revoke" end
    end
    check(#bad == 0, "kick tokens: the access token rides only to kick, the rest only to heatsync's renewal and revoke routes" .. (#bad > 0 and (" — " .. table.concat(bad, "; ")) or ""))
    account.logout(function() end)
    kd.logout(function() end)
    clear()
end

return run
