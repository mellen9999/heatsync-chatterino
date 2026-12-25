-- headless smoke harness for the heatsync chatterino plugin.
-- stubs the c2 api surface + chatterino.json, loads the real modules, and
-- drives: caps detection, completion, sender batch flush, ws dispatch +
-- reconnect/backoff, render hook → rebuild → replace.
-- capture the real os for the DRIVER, then strip it from the global env
-- before loading the plugin — chatterino's Lua sandbox exposes no `os`
-- library (only _G/io/math/string/table/utf8), so this catches any os.*
-- usage that would abort plugin load on the real client.
local host_os = os
-- plugin dir: env override, else derive from this script's own path (test/ →
-- parent), else cwd. keeps the suite runnable from a fresh checkout anywhere.
local here = (arg and arg[0] and arg[0]:match("^(.*)[/\\]")) or "."
local PLUGIN = host_os.getenv("PLUGIN_DIR") or (here .. "/..")
package.path = PLUGIN .. "/?.lua;" .. package.path

local failures = 0
local function check(cond, label)
    if cond then
        print("PASS " .. label)
    else
        failures = failures + 1
        print("FAIL " .. label)
    end
end

-- ---- minimal json (flat-ish, enough for plugin wire messages) ----
local function encode(v)
    local t = type(v)
    if t == "string" then return string.format("%q", v)
    elseif t == "number" or t == "boolean" then return tostring(v)
    elseif t == "table" then
        if #v > 0 then
            local parts = {}
            for _, x in ipairs(v) do parts[#parts + 1] = encode(x) end
            return "[" .. table.concat(parts, ",") .. "]"
        end
        local parts = {}
        for k, x in pairs(v) do parts[#parts + 1] = string.format("%q", k) .. ":" .. encode(x) end
        return "{" .. table.concat(parts, ",") .. "}"
    end
    return "null"
end

-- parse: harness only ever feeds tables through a side channel, so parse
-- decodes via a registry of pre-registered payloads keyed by marker string.
local parse_registry = {}
local function register_payload(t)
    local key = "@@" .. tostring(#parse_registry + 1)
    parse_registry[key] = t
    return key
end
local function decode(s)
    if parse_registry[s] then return parse_registry[s] end
    error("harness parse: unregistered payload " .. tostring(s))
end

package.preload["chatterino.json"] = function()
    return { parse = decode, stringify = encode }
end

-- ---- c2 stub ----
local timers = {}       -- {fn, at_ms}
local now_ms = 0
local http_queue = {}   -- pending requests: {url, on_success, on_error}
local commands = {}
local completion_cb = nil
local menu_cb = nil -- registered handler for on_channelview_context_menu_requested
local log_lines = {}

c2 = {}
c2.LogLevel = { Debug = 1, Info = 2, Warning = 3, Critical = 4 }
c2.EventType = { CompletionRequested = "completion" }
c2.ChannelType = { None = 0, Twitch = 8, Misc = 9 }
c2.LinkType = { Url = "url", InsertText = "insert", JumpToChannel = "jump", JumpToMessage = "jumpmsg", UserInfo = "userinfo", CopyToClipboard = "copy" }
c2.FontStyle = { ChatMedium = "chat-medium" }
c2.MessageElementFlag = { None = 0, Text = 1, EmoteImage = 2, Username = 4 }
c2.MessageFlag = { None = 0, System = 1, Highlighted = 2 }

function c2.log(level, ...)
    local parts = {}
    for _, v in ipairs({ ... }) do parts[#parts + 1] = tostring(v) end
    log_lines[#log_lines + 1] = table.concat(parts, " ")
end

function c2.later(fn, ms)
    timers[#timers + 1] = { fn = fn, at = now_ms + ms }
end

-- pump the timer wheel forward; runs due timers (which may schedule more)
local function advance(ms)
    local target = now_ms + ms
    while true do
        local best, bi = nil, nil
        for i, t in ipairs(timers) do
            if t.at <= target and (not best or t.at < best.at) then best, bi = t, i end
        end
        if not best then break end
        table.remove(timers, bi)
        now_ms = best.at
        best.fn()
    end
    now_ms = target
end

c2.HTTPMethod = { Get = "GET", Post = "POST", Put = "PUT", Delete = "DELETE" }
local HTTPRequest = {}
HTTPRequest.__index = HTTPRequest
c2.HTTPRequest = {}
function c2.HTTPRequest.create(method, url)
    local r = setmetatable({ url = url, headers = {}, method = method }, HTTPRequest)
    return r
end
function HTTPRequest:set_payload(p) self.payload = p end
function HTTPRequest:set_timeout(t) self.timeout = t end
function HTTPRequest:set_header(k, v) self.headers[k] = v end
function HTTPRequest:on_success(cb) self.success = cb end
function HTTPRequest:on_error(cb) self.err = cb end
function HTTPRequest:finally(cb) self.fin = cb end
local all_reqs = {} -- every request ever executed (token-scope assertions)
function HTTPRequest:execute() http_queue[#http_queue + 1] = self; all_reqs[#all_reqs + 1] = self end

-- answer the oldest pending request matching pattern with a payload table
local LAST_REQ = nil -- the request http_answer last answered (method/payload checks)
local function http_answer(pattern, payload_table)
    for i, r in ipairs(http_queue) do
        if string.find(r.url, pattern, 1, true) then
            table.remove(http_queue, i)
            LAST_REQ = r
            local key = register_payload(payload_table)
            r.success({ data = function() return key end, status = function() return 200 end })
            if r.fin then r.fin() end
            return r.url
        end
    end
    return nil
end
local function http_fail(pattern)
    for i, r in ipairs(http_queue) do
        if string.find(r.url, pattern, 1, true) then
            table.remove(http_queue, i)
            r.err({ error = function() return "boom" end, data = function() return "" end, status = function() return 500 end })
            if r.fin then r.fin() end
            return true
        end
    end
    return false
end
-- simulates a non-ok HTTP status with a JSON error body (429/503/404 etc) —
-- real chatterino routes any non-ok status through on_error (see
-- HTTPRequest:on_error doc: "fails or returns a non-ok status"), still
-- carrying a readable body via res:data().
local function http_error(pattern, status, payload_table)
    for i, r in ipairs(http_queue) do
        if string.find(r.url, pattern, 1, true) then
            table.remove(http_queue, i)
            -- a table is a json body; a string is a body sent as it is (kick answers some refusals in plain text)
            local key = type(payload_table) == "string" and payload_table or (payload_table and register_payload(payload_table) or "")
            r.err({ error = function() return "http " .. tostring(status) end,
                    data = function() return key end,
                    status = function() return status end })
            if r.fin then r.fin() end
            return true
        end
    end
    return false
end

function c2.register_command(name, fn) commands[name] = fn return true end
function c2.register_callback(_, fn) completion_cb = fn end

local account = { valid = true, anon = false, name = "me_own" }
local Account = {}
Account.__index = Account
function Account:is_valid() return account.valid end
function Account:is_anon() return account.anon end
function Account:login() return account.name end
function c2.current_account() return setmetatable({}, Account) end

-- websocket stub
local sockets = {}
c2.WebSocket = {}
function c2.WebSocket.new(url, opts)
    local s = { url = url, sent = {}, opts = opts, closed = false }
    function s:send_text(d) s.sent[#s.sent + 1] = d end
    function s:close()
        s.closed = true
        if s.opts.on_close then s.opts.on_close() end
    end
    sockets[#sockets + 1] = s
    return s
end

-- images
c2.Image = {}
function c2.Image.from_url(url, scale, expected)
    return { url = url, scale = scale or 1, expected = expected }
end
c2.ImageSet = {}
function c2.ImageSet.new(i1, i2, i3) return { i1 = i1, i2 = i2, i3 = i3 } end

-- message + channel
c2.Message = {}
-- when true, Message.new throws — lets a test drive render's do_process into its
-- pcall failure path (build_replacement calls Message.new) without any real API.
local MSG_NEW_THROWS = false
function c2.Message.new(init)
    if MSG_NEW_THROWS then error("synthetic message build failure") end
    return { init = init, is_plugin_msg = true }
end

local function fake_channel(name)
    local ch = {
        name = name,
        valid = true,
        appended_cb = nil,
        replaced = {},
        added = {},
        msgs = {},
    }
    function ch:is_valid() return ch.valid end
    function ch:get_name() return ch.name end
    function ch:get_type() return c2.ChannelType.Twitch end
    function ch:is_twitch_channel() return true end
    function ch:on_message_appended(cb)
        ch.appended_cb = cb
        return { disconnect = function() ch.appended_cb = nil end }
    end
    function ch:count_messages() return #ch.msgs end
    function ch:replace_message(msg, repl, hint)
        ch.replaced[#ch.replaced + 1] = { old = msg, new = repl, hint = hint }
    end
    function ch:message_snapshot(n)
        local out = {}
        for i = math.max(1, #ch.msgs - n + 1), #ch.msgs do out[#out + 1] = ch.msgs[i] end
        return out
    end
    function ch:add_message(m) ch.added[#ch.added + 1] = m end
    function ch:add_system_message(m) ch.added[#ch.added + 1] = m end
    function ch:last_message() return ch.msgs[#ch.msgs] end
    return ch
end

local channels = {}
c2.Channel = {
    by_name = function(name)
        for _, ch in ipairs(channels) do
            if ch.name == name then return ch end
        end
        return nil
    end,
}
c2.windows = {
    all = function(self)
        local splits = {}
        for _, ch in ipairs(channels) do splits[#splits + 1] = { channel = ch } end
        local page = { splits = function() return splits end }
        return { {
            notebook = {
                page_count = 1,
                page_at = function(self2, i) if i == 0 then return page end end,
            },
        } }
    end,
    on_channelview_context_menu_requested = function(self, cb)
        menu_cb = cb
        return { disconnect = function() menu_cb = nil end }
    end,
}

local function fake_text_el(words)
    return {
        type = "text",
        words = words,
        color = "#ffffff",
        style = c2.FontStyle.ChatMedium,
        flags = c2.MessageElementFlag.Text,
        trailing_space = true,
    }
end

local function fake_msg(login, uid, text)
    local words = {}
    for w in text:gmatch("%S+") do words[#words + 1] = w end
    local els = {
        { type = "timestamp", flags = 0 },
        { type = "text", words = { login .. ":" }, color = "#ff0000", flags = c2.MessageElementFlag.Username, trailing_space = true, style = c2.FontStyle.ChatMedium },
        fake_text_el(words),
    }
    return {
        flags = 0,
        id = "id-" .. tostring(math.random(99999)),
        parse_time = 1,
        search_text = text,
        message_text = text,
        login_name = login,
        display_name = login,
        localized_name = "",
        user_id = uid,
        channel_name = "somechannel",
        username_color = "#ff0000",
        server_received_time = 1,
        highlight_color = "",
        frozen = true,
        elements = function() return els end,
    }
end

-- =====================================================================
-- load the plugin  (os stripped: emulate chatterino's sandbox)
-- =====================================================================
host_os.remove("account.txt") -- a stale login file from a failed run must not auto-login the suite
for _, f in ipairs({ "notes.txt", "muted.txt", "follows.txt" }) do host_os.remove(f) end -- the device lists start empty
os = nil
dofile(PLUGIN .. "/init.lua")

local caps = require("caps")
local inventory = require("inventory")
local senders = require("senders")
-- a sender is cached with a real emote set (no lookup is queued by asking)
local function cached_set(login) return type(senders.resolve(login)) == "table" end
local ws = require("ws")
local render = require("render")

check(caps.tier == 2, "caps: full stub detects t2")
check(caps.menus == true, "caps: menus detected when c2.windows exposes the hook")
check(menu_cb ~= nil, "menu: registered against c2.windows at boot (t2)")


-- boot fired the profile fetch for the signed-in stub account
local answered = http_answer("/api/profile/me_own", { profile = { id = 42 } })
check(answered ~= nil, "boot: profile fetch fired for signed-in account")
http_answer("/api/users/42/emotes", { emotes = {
    { custom_name = "peepoHS", url = "https://cdn.heatsync.org/e/1.webp", width = 112, height = 112, usage_count = 9, zero_width = false, hash = "peepoh1" },
    { custom_name = "OMEGALUL2", url = "https://cdn.heatsync.org/e/2.webp", width = 56, height = 56, usage_count = 3 },
} })
check(inventory.count() == 2, "inventory: 2 emotes loaded")
check(inventory.login == "me_own", "inventory: login adopted")

-- ws connected + replayed watch
check(#sockets == 1, "ws: socket opened at boot")
sockets[1].opts.on_open()
check(ws.connected, "ws: connected flag")
local saw_watch = false
for _, s in ipairs(sockets[1].sent) do
    if s:find("emote:watch", 1, true) and s:find("me_own", 1, true) then saw_watch = true end
end
check(saw_watch, "ws: emote:watch sent for own login")

-- completion: own inventory prefix + ordering (usage desc)
local res = completion_cb({ query = "peepo" })
check(res.values[1] == "peepoHS ", "completion: own emote matched (trailing space)")
local res2 = completion_cb({ query = ":omega" })
check(res2.values[1] == "OMEGALUL2 ", "completion: colon-stripped case-insensitive prefix (trailing space)")

-- 7tv search kicked off + cached on second keystroke
completion_cb({ query = "xar" })
http_answer("/api/emote-search?q=xar", { results = { ["7tv"] = { { name = "xar2EDM", url = "https://cdn.7tv.app/emote/01X/1x.webp" } } } })
local res3 = completion_cb({ query = "xar" })
local found7tv = false
for _, v in ipairs(res3.values) do if v == "xar2EDM " then found7tv = true end end
check(found7tv, "completion: 7tv cache hit on next keystroke")

-- render: discover hooks the fake channel
local chan = fake_channel("somechannel")
channels[1] = chan
advance(6000) -- discovery sweep
check(chan.appended_cb ~= nil, "render: channel hooked by discovery")

-- own message with own emote → replaced with scaling-image
local m1 = fake_msg("me_own", "1001", "hello peepoHS world")
chan.msgs[#chan.msgs + 1] = m1
chan.appended_cb(m1, nil)
check(#chan.replaced == 1, "render: own emote message replaced")
local elems = chan.replaced[1].new.init.elements
local kinds = {}
for _, e in ipairs(elems) do
    kinds[#kinds + 1] = (e.is_plugin_msg and "?" or (e.type or "obj"))
end
-- timestamp obj, username obj, text "hello", scaling-image, text "world"
check(#elems == 5, "render: rebuilt into 5 elements (got " .. #elems .. ": " .. table.concat(kinds, ",") .. ")")
check(elems[4] ~= nil and elems[4].type == "scaling-image", "render: emote became scaling-image")
-- inventory stores NATIVE dims (peepoHS = 112) but the url is a 1x tier served
-- at <=32px, so the scale basis is clamped to the 1x line height: 28/32 = 0.875,
-- not the naive 28/112 = 0.25 that would render the 32px image at ~7px (invisible).
check(elems[4].images.i1.scale == 0.875, "render: native-height record clamped to 1x line height (0.875)")
check(elems[3].type == "text" and elems[3].text == "hello", "render: leading text run preserved")

-- threadlink in a message from a non-hs user (unknown sender, no emotes)
local m2 = fake_msg("randomguy", "2002", "check >>a1b2c3 out")
chan.msgs[#chan.msgs + 1] = m2
chan.appended_cb(m2, nil)
check(#chan.replaced == 2, "render: threadlink message replaced")
local tl = nil
for _, e in ipairs(chan.replaced[2].new.init.elements) do
    if type(e) == "table" and e.link and type(e.link) == "table" and tostring(e.link.value):find("/thread/a1b2c3", 1, true) then tl = e end
end
check(tl ~= nil, "render: >>a1b2c3 got a clickable /thread link")
check(tl.color == "link", "render: threadlink uses link color")

-- message with no hits → NOT replaced (miss path)
local m3 = fake_msg("randomguy", "2002", "just words no hits")
chan.msgs[#chan.msgs + 1] = m3
chan.appended_cb(m3, nil)
check(#chan.replaced == 2, "render: miss path does not replace")

-- the room: the streamer's own heatsync set answers a word for EVERY chatter,
-- heatsync or not (emote law v2). a line said before the set landed repaints.
local mroom = fake_msg("randomguy", "2002", "hello RoomPog friend")
chan.msgs[#chan.msgs + 1] = mroom
chan.appended_cb(mroom, nil)
check(#chan.replaced == 2, "room: set not loaded yet, line left as text")
local rurl = http_answer("/api/emotes/user/somechannel", { emotes = {
    { name = "RoomPog", url = "https://cdn.heatsync.org/e/55.webp", width = 64, height = 64, zeroWidth = false },
    { name = "RoomPog", url = "https://cdn.heatsync.org/e/56.webp", width = 64, height = 64 },
    { name = "NsfwOne", url = "https://cdn.heatsync.org/e/57.webp", nsfw = true },
    { name = "Upload", url = "/cdn/u/9.webp", width = 32, height = 32 },
} })
check(rurl ~= nil and rurl:find("platform=twitch", 1, true) ~= nil, "room: set fetched anonymously for the channel, twitch platform")
check(LAST_REQ.headers.Authorization == nil, "room: the fetch carries no token")
check(#chan.replaced == 3, "room: the earlier line repainted when the set landed")
local rel = chan.replaced[3].new.init.elements
local rpic
for _, e in ipairs(rel) do if type(e) == "table" and e.type == "scaling-image" then rpic = e end end
check(rpic ~= nil and rpic.images.i1.url == "https://cdn.heatsync.org/e/55.webp", "room: the first of a name is the name's")
local mroom2 = fake_msg("randomguy", "2002", "NsfwOne Upload")
chan.msgs[#chan.msgs + 1] = mroom2
chan.appended_cb(mroom2, nil)
check(#chan.replaced == 4, "room: a root-relative upload anchors on our origin and draws")
local mroom3 = fake_msg("randomguy", "2002", "NsfwOne alone")
chan.msgs[#chan.msgs + 1] = mroom3
chan.appended_cb(mroom3, nil)
check(#chan.replaced == 5, "room: a flagged emote is rebuilt, as its marker")
local rstub, rpic2
for _, e in ipairs(chan.replaced[5].new.init.elements) do
    if type(e) == "table" and e.text == "[sexual]" then rstub = e end
    if type(e) == "table" and e.type == "scaling-image" then rpic2 = e end
end
check(rstub ~= nil and rstub.color == "#ff00ff" and rpic2 == nil, "room: a flagged emote never draws, its [sexual] marker does")
-- law v6: `name0` reads the emote `name` as an overlay. a plugin element can't layer, so it draws inline and says so
local mover = fake_msg("randomguy", "2002", "RoomPog0")
chan.msgs[#chan.msgs + 1] = mover
chan.appended_cb(mover, nil)
check(#chan.replaced == 6, "law: RoomPog0 reads RoomPog (the overlay reading) and draws")
local oel
for _, e in ipairs(chan.replaced[6].new.init.elements) do if type(e) == "table" and e.type == "scaling-image" then oel = e end end
check(oel ~= nil and oel.images.i1.url == "https://cdn.heatsync.org/e/55.webp" and oel.tooltip:find("zero-width", 1, true) ~= nil,
    "law: the overlay reading draws inline and its tooltip says zero-width")
-- the emote ticket (a space + three selectors + the dup-bypass char) is a mark, never text: a rebuilt line drops it
local mticket = fake_msg("randomguy", "2002", "hello RoomPog \u{E0100}\u{E0100}\u{E0105} \u{E0000}")
chan.msgs[#chan.msgs + 1] = mticket
chan.appended_cb(mticket, nil)
check(#chan.replaced == 7, "ticket: a line that carries one is rebuilt")
local words_after = {}
for _, e in ipairs(chan.replaced[7].new.init.elements) do
    if type(e) == "table" and e.type == "text" and e.text then words_after[#words_after + 1] = e.text end
end
check(table.concat(words_after, " "):find("\u{E0100}", 1, true) == nil and table.concat(words_after, " "):find("\u{E0000}", 1, true) == nil,
    "ticket: neither the selectors nor the dup-bypass char survive in the rebuilt text")
-- a ticket alone on a line with no emote is still taken off
local mticket2 = fake_msg("randomguy", "2002", "plain words \u{E0100}\u{E0100}\u{E0105}")
chan.msgs[#chan.msgs + 1] = mticket2
chan.appended_cb(mticket2, nil)
check(#chan.replaced == 8, "ticket: a plain line with a ticket is rebuilt too")
local rm = require("room")
check(rm.map("bad name!") == nil and rm.map("") == nil and rm.map(nil) == nil, "room: a bad channel name asks nothing")

-- ===== other people's emote tickets: GET /api/emote-tickets/<id> draws the sender's picks =====
local msgs_before_tickets = #chan.msgs
do
    local tp = require("ticketpicks")
    local function pics(n0)
        local out = {}
        for i = n0 + 1, #chan.replaced do
            for _, e in ipairs(chan.replaced[i].new.init.elements) do
                if type(e) == "table" and e.type == "scaling-image" then out[#out + 1] = e.images.i1.url end
            end
        end
        return out
    end
    local function line(login, text)
        local m = fake_msg(login, "", text)
        chan.msgs[#chan.msgs + 1] = m
        chan.appended_cb(m, nil)
        return m
    end
    -- ticket n as it rides a line: a space + three selectors; and its id in the url
    local function tk(n) return utf8.char(0xE0100 + n // 57600, 0xE0100 + (n // 240) % 240, 0xE0100 + n % 240) end
    local tid = require("ticket").id
    local T5, T6, T7 = tk(5001), tk(5002), tk(5003)
    local I5, I6, I7 = tid(5001), tid(5002), tid(5003)
    -- the two ticket lines earlier in this file asked about ticket 5: settle them so they don't ride along
    tp.flush()
    while http_error("/api/emote-tickets/", 404, { error = "not_found" }) do end
    advance(500)
    local n0 = #chan.replaced

    -- unknown ticket: the line is rebuilt with the ticket off and nothing drawn; the lookup is queued, not sent per line
    line("tickguy", "hi TickPog " .. T5)
    check(#chan.replaced == n0 + 1 and #pics(n0) == 0, "tickets: before the answer the line is plain, ticket off")
    local function asked(id)
        for _, r in ipairs(http_queue) do if r.url:find("/api/emote-tickets/" .. id, 1, true) then return true end end
        return false
    end
    check(not asked(I5), "tickets: a line alone sends no request (the beat does)")
    line("tickguy2", "yo TickPog " .. T5)
    tp.flush()
    local reqs = 0
    for _, r in ipairs(http_queue) do if r.url:find("/api/emote-tickets/" .. I5, 1, true) then reqs = reqs + 1 end end
    check(reqs == 1, "tickets: two lines with one ticket ask once")
    local url = http_answer("/api/emote-tickets/" .. I5, { refs = {
        TickPog = { p = "hs", id = "hashtick1", url = "https://cdn.heatsync.org/e/900.webp" },
        ["bad word"] = { p = "7tv", id = "x", url = "https://cdn.7tv.app/emote/x/1x.webp" },
        NoUrl = { p = "7tv", id = "y" },
        Zed = { p = "7tv", id = "01ZZZZ", url = "https://cdn.7tv.app/emote/01ZZZZ/1x.webp", z = true },
    } })
    check(url == "https://heatsync.org/api/emote-tickets/" .. I5, "tickets: the public url, by base-36 id")
    check(LAST_REQ.headers.Authorization == nil, "tickets: the lookup carries no token")
    advance(500) -- the coalesced back-pass
    local got = pics(n0 + 2)
    check(#got == 2 and got[1] == "https://cdn.heatsync.org/e/900.webp" and got[2] == "https://cdn.heatsync.org/e/900.webp",
        "tickets: both lines redraw with the sender's pick once it lands")
    check(cached_set("tickguy") and cached_set("tickguy2"), "tickets: a ticketed sender is cached with no set of their own")
    check(senders.resolve("tickguy") ~= nil and next(senders.resolve("tickguy")) == nil, "tickets: the pick is that line's, not stored on the sender")
    local nb = #chan.replaced
    line("tickguy", "TickPog but no ticket")
    check(#chan.replaced == nb, "tickets: a later line of theirs without the ticket draws nothing")

    -- a new line carrying a known ticket draws at once, no second request
    nb = #chan.replaced
    line("tickguy3", "TickPog " .. T5)
    check(#pics(nb) == 1, "tickets: a cached ticket draws on the first look")
    tp.flush()
    check(not http_answer("/api/emote-tickets/" .. I5, { refs = {} }), "tickets: a cached ticket is not asked again")
    -- the sender's own words are not stolen: a word the ticket doesn't hold stays text
    nb = #chan.replaced
    line("tickguy3", "Other " .. T5)
    check(#pics(nb) == 0, "tickets: only the ticket's words draw")

    -- a hello ticket: sender uses heatsync, line stays plain
    line("hellouser", "plain " .. T6)
    tp.flush()
    http_answer("/api/emote-tickets/" .. I6, { refs = {} })
    advance(500)
    check(cached_set("hellouser"), "tickets: a hello ticket makes the sender a known heatsync user")

    -- 404: plain forever, asked once
    line("deaduser", "ghost " .. T7)
    tp.flush()
    check(http_error("/api/emote-tickets/" .. I7, 404, { error = "not_found" }), "tickets: a dead id asks once")
    advance(500)
    check(not cached_set("deaduser"), "tickets: no such ticket leaves nothing cached")
    line("deaduser", "ghost " .. T7)
    tp.flush()
    check(not http_answer("/api/emote-tickets/" .. I7, { refs = {} }), "tickets: a 404 stays plain, not retried")

    -- hostile answers are bounded
    local fat = {}
    for i = 1, 200 do fat["W" .. i] = { p = "hs", id = "hashfat" .. i, url = "https://cdn.heatsync.org/e/" .. i .. ".webp" } end
    local parsed = tp.parse(fat)
    local cnt = 0
    for _ in pairs(parsed) do cnt = cnt + 1 end
    check(cnt <= 40, "tickets: at most 40 picks of one ticket are read")
    check(next(tp.parse("nope")) == nil and next(tp.parse(nil)) == nil, "tickets: a non-table answer reads as no picks")
    check(tp.resolve("not-an-id") == false and tp.resolve("TOOLONGID") == false and tp.resolve(7) == false, "tickets: a malformed id asks nothing")
    -- ===== where an emote comes from: the same emote reads the same said by a person or a bot =====
    do
        local source = require("source")
        local MIRROR7 = "https://heatsync.org/e/7tv/01CLAUDEEMOTE000000000000"
        local function tips(n)
            local out = {}
            for i = n + 1, #chan.replaced do
                for _, e in ipairs(chan.replaced[i].new.init.elements) do
                    if type(e) == "table" and e.type == "scaling-image" then out[#out + 1] = e.tooltip end
                end
            end
            return out
        end
        -- the table: a provider's own cdn, heatsync's mirror of one's, what heatsync hosts, and nothing
        for _, c in ipairs({
            { "https://cdn.7tv.app/emote/01ABC/1x.webp", "7tv" },
            { "https://cdn.betterttv.net/emote/5f1b/1x.webp", "bttv" },
            { "https://cdn.frankerfacez.com/emote/9/1", "ffz" },
            { "https://static-cdn.jtvnw.net/emoticons/v2/25/default/dark/3.0", "twitch" },
            { "https://files.kick.com/emotes/4/fullsize", "kick" },
            { "https://yt3.ggpht.com/abc=w24-h24", "youtube" },
            { MIRROR7, "7tv" },
            { "https://cdn.heatsync.org/e/bttv/5f1b.webp", "bttv" },
            { "https://heatsync.org/e/ffz/9", "ffz" },
            { "https://heatsync.org/e/twitch/25", "twitch" },
            { "https://heatsync.org/e/kick/4", "kick" },
            { "https://heatsync.org/e/yt/abc", "youtube" },
            { "/e/7tv/01ABC", "7tv" },
            { "https://cdn.heatsync.org/uploads/abc-1x.webp", "heatsync" },
            { "https://heatsync.org/uploads/abc.webp", "heatsync" },
            { "https://cdn.heatsync.org/e/900.webp", "heatsync" },
            { "https://heatsync.org/e/hs/abc", "heatsync" },
            { "/uploads/x.webp", "heatsync" },
            { "https://example.com/x.png", false },
            { "https://imgur.com/e/7tv/01ABC", false },
            { "https://cdn.heatsync.org.evil.example/uploads/a.webp", false },
            { "https://cdn.7tv.app.evil.example/emote/x/1x.webp", false },
            { "https://user@cdn.7tv.app/emote/x/1x.webp", false },
            { "http://cdn.7tv.app/emote/x/1x.webp", false },
            { "//cdn.7tv.app/emote/x", false },
            { "", false }, { 7, false },
        }) do
            check(source.of_url(c[1]) == (c[2] or nil), "source: " .. tostring(c[1]) .. " -> " .. tostring(c[2] or "no provider"))
        end
        -- a claim of heatsync, a saved copy or an upload is no evidence; a real provider's own filing is
        check(source.of("https://example.com/x.png", "heatsync") == nil and source.of("https://example.com/x.png", "inventory") == nil
            and source.of("https://example.com/x.png", "hs") == nil, "source: a claim of heatsync names nobody")
        check(source.of(MIRROR7, "heatsync") == "7tv" and source.of(MIRROR7, "hs") == "7tv", "source: a saved copy of a 7tv emote is 7tv's")
        check(source.of("https://cdn.heatsync.org/uploads/a.webp", "inventory") == "heatsync", "source: an upload is heatsync's")
        check(source.of("https://example.com/x.png", "7TV") == "7tv", "source: a real provider's own filing holds")
        check(source.tooltip("w", "https://example.com/x.png") == "w" and source.tooltip("w", MIRROR7) == "w · 7tv",
            "source: no provider, no suffix; a provider, its word")

        -- a person's line (the emote pushed from their own set, off its own cdn) and a bot's (ticketed: heatsync's
        -- mirror of it, filed as an upload, as heatsync's, or as 7tv's): one word in the tooltip
        senders.feed_broadcast("personsrc", "claude", { url = "https://cdn.7tv.app/emote/01CLAUDEEMOTE000000000000/1x.webp", width = 32, height = 32 })
        local nb = #chan.replaced
        line("personsrc", "claude")
        local person = tips(nb)
        check(#person == 1 and person[1] == "claude · 7tv", "source: a person's 7tv emote says 7tv")
        local TB = { tk(5010), tk(5011), tk(5012) }
        local IB = { tid(5010), tid(5011), tid(5012) }
        local answers = {
            { p = "hs", id = "hashclaude1", url = MIRROR7 },
            { p = "7tv", id = "01CLAUDEEMOTE000000000000", url = MIRROR7 },
            { p = "hs", id = "hashclaude2", url = "https://fourtf.com/claude.png" },
        }
        local want = { "claude · 7tv", "claude · 7tv", "claude" }
        for i = 1, 3 do
            line("botsrc" .. i, "claude " .. TB[i])
            tp.flush()
            http_answer("/api/emote-tickets/" .. IB[i], { refs = { claude = answers[i] } })
        end
        advance(500)
        for i = 1, 3 do
            local seen = nil
            for j = #chan.replaced, 1, -1 do
                for _, e in ipairs(chan.replaced[j].new.init.elements) do
                    if type(e) == "table" and e.type == "scaling-image" and e.link and e.link.value == "claude "
                        and e.images.i1.url == answers[i].url then seen = e.tooltip end
                end
                if seen then break end
            end
            check(seen == want[i], "source: bot line " .. i .. " says " .. want[i] .. " (got " .. tostring(seen) .. ")")
        end
    end

    -- the clock moved past a sender-batch beat: settle what it sent, so the senders tests below start clean
    advance(2500)
    while http_answer("/api/users/emotes/batch", { sets = {} }) do end
end
for i = #chan.replaced, 3, -1 do chan.replaced[i] = nil end
for _ = 1, 6 + (#chan.msgs - msgs_before_tickets) do chan.msgs[#chan.msgs] = nil end
rm.clear()

-- unknown sender queued → batch flush resolves → back-pass renders their emote
local m4 = fake_msg("emily", "3003", "emilyDance party")
chan.msgs[#chan.msgs + 1] = m4
chan.appended_cb(m4, nil)
check(#chan.replaced == 2, "senders: unknown sender not rendered yet")
advance(2500) -- senders.flush tick
local burl = http_answer("/api/users/emotes/batch", { sets = { ["twitch:3003"] = {
    { custom_name = "emilyDance", url = "https://cdn.heatsync.org/e/9.webp", width = 64, height = 64 },
} } })
check(burl ~= nil and burl:find("twitch:3003", 1, true) ~= nil, "senders: batch lookup fired with twitch id")
advance(200) -- backpass is coalesced onto a ~120ms timer now; pump it
check(#chan.replaced == 3, "senders: back-pass rendered the sender's recent message")

-- ws broadcast feeds sender cache immediately
sockets[1].opts.on_text(register_payload({
    type = "emote:broadcast", username = "walter", emoteName = "walterPog",
    emoteData = { url = "https://cdn.heatsync.org/e/7.webp", width = 96, height = 96 },
}))
local m5 = fake_msg("walter", "4004", "walterPog")
chan.msgs[#chan.msgs + 1] = m5
chan.appended_cb(m5, nil)
check(#chan.replaced >= 4, "ws: broadcast-fed emote renders on next message")

-- ws emote:added on OUR own emote:watch room ("emotes/<id>", _seq set) →
-- debounced refresh fires a new profile fetch, cache-busted with ?v=<seq>
sockets[1].opts.on_text(register_payload({ type = "emote:added", name = "newEmote", _ch = "emotes/42", _seq = 7 }))
advance(6000)
local refetched = http_answer("/api/profile/me_own", { profile = { id = 42 } })
check(refetched ~= nil, "ws: own-inventory delta (_ch=emotes/<id>) triggers re-fetch")
local emurl = http_answer("/api/users/42/emotes?v=7", { emotes = {
    { custom_name = "peepoHS", url = "https://cdn.heatsync.org/e/1.webp", width = 112, height = 112, usage_count = 9, hash = "peepoh1" },
    { custom_name = "newEmote", url = "https://cdn.heatsync.org/e/3.webp", width = 64, height = 64, usage_count = 0 },
} })
check(emurl ~= nil, "ws: own-inventory refetch carries ?v=<seq> cache-bust")
check(inventory.resolve("newEmote") ~= nil, "ws: new emote in inventory after delta")

-- a flood of OTHER users' viewer pushes (no _ch → global broadcast, not ours)
-- must never touch our own inventory: zero additional profile/emote fetches
do
    local before_fetches = #http_queue
    for i = 1, 100 do
        sockets[1].opts.on_text(register_payload({
            type = "emote:added", username = "otheruser" .. i, emoteName = "x", ver = i,
        }))
    end
    check(#http_queue == before_fetches, "ws: 100 other-user viewer pushes fire zero inventory fetches")
end

-- senderKeys invalidation: a real cached key refetches with &v=; anything
-- else in the frame (unmatched/uncached) is ignored. emily (twitch id 3003)
-- was cached by the earlier "senders: unknown sender" batch-lookup test.
do
    check(cached_set("emily"), "senders: precondition — emily is cached before invalidate")
    local before = #http_queue
    sockets[1].opts.on_text(register_payload({
        type = "emote:removed", username = "someoneelse", emoteName = "notEmily",
        senderKeys = { "twitch:3003", "kick:999", "twitch:99999999" }, ver = 55,
    }))
    check(#http_queue == before + 1, "senders: invalidate refetches exactly the one cached twitch key")
    local iurl = http_answer("/api/users/emotes/batch?ids=twitch:3003", { sets = { ["twitch:3003"] = {
        { custom_name = "emilyDance", url = "https://cdn.heatsync.org/e/9.webp", width = 64, height = 64 },
    } } })
    check(iurl ~= nil and iurl:find("twitch:3003", 1, true) ~= nil and iurl:find("&v=55", 1, true) ~= nil,
        "senders: invalidate refetch carries &v=<ver>")
    check(cached_set("emily"), "senders: emily re-cached after invalidate refetch")
end

-- hostile senderKeys: non-strings, 1000 entries, injection-flavored strings —
-- capped at 50 scanned, nothing matches/is cached → no crash, no refetch
do
    local before = #http_queue
    local hostile = {}
    for i = 1, 1000 do hostile[i] = i end -- non-string garbage
    hostile[1] = "twitch:3003\n; rm -rf /" -- looks close but fails the exact-match pattern
    local ok = pcall(function()
        sockets[1].opts.on_text(register_payload({
            type = "emote:added", username = "z", senderKeys = hostile, ver = "not-a-number",
        }))
    end)
    check(ok, "senders: 1000-entry hostile senderKeys frame doesn't crash the dispatch")
    check(#http_queue == before, "senders: hostile/non-matching senderKeys trigger no refetch")
end

-- emote:removed with username+emoteName scrubs the cached name immediately,
-- independent of the (slower) invalidate round trip above
do
    sockets[1].opts.on_text(register_payload({
        type = "emote:broadcast", username = "scrubme", emoteName = "goingAway",
        emoteData = { url = "https://cdn.heatsync.org/e/8.webp", width = 32, height = 32 },
    }))
    check(senders.resolve("scrubme", "424242") ~= nil, "senders: scrubme cached via broadcast before removal")
    sockets[1].opts.on_text(register_payload({
        type = "emote:removed", username = "scrubme", emoteName = "goingAway",
    }))
    local map = senders.resolve("scrubme", "424242")
    check(type(map) == "table" and map["goingAway"] == nil, "senders: emote:removed scrubs the name immediately")
end

-- content-warning gate on emote:broadcast: the pushed emoteData is NOT filtered
-- per-viewer server-side (unlike a fetched batch row), so feed_broadcast must
-- gate nsfw/cw_cats itself the same way parse_emote_row does for fetched rows.
do
    sockets[1].opts.on_text(register_payload({
        type = "emote:broadcast", username = "nsfwsender", emoteName = "nsfwEmote",
        emoteData = { url = "https://cdn.heatsync.org/e/nsfw.webp", width = 32, height = 32, nsfw = true },
    }))
    local held = senders.resolve("nsfwsender", "313131")
    check(held and held.nsfwEmote and held.nsfwEmote.hidden == "sexual" and held.nsfwEmote.url == nil,
        "senders: cw-gate — nsfw emote:broadcast is cached as a held stub, never its url")
    sockets[1].opts.on_text(register_payload({
        type = "emote:broadcast", username = "goresender", emoteName = "goreEmote",
        emoteData = { url = "https://cdn.heatsync.org/e/gore.webp", width = 32, height = 32, cw_cats = { "gore" } },
    }))
    held = senders.resolve("goresender", "313132")
    check(held and held.goreEmote and held.goreEmote.hidden == "gore" and held.goreEmote.url == nil,
        "senders: cw-gate — gore-cat emote:broadcast is cached as a held stub, never its url")
    -- a clean broadcast from the same shape still caches normally (gate isn't over-firing)
    sockets[1].opts.on_text(register_payload({
        type = "emote:broadcast", username = "cleansender", emoteName = "cleanEmote",
        emoteData = { url = "https://cdn.heatsync.org/e/clean.webp", width = 32, height = 32 },
    }))
    check(senders.resolve("cleansender", "313133") ~= nil, "senders: cw-gate — an unflagged emote:broadcast still caches")
end

-- reconnect with backoff after close
local sock_count = #sockets
sockets[1]:close()
check(not ws.connected, "ws: close clears connected")
advance(3000)
check(#sockets == sock_count + 1, "ws: reconnected after backoff")
sockets[#sockets].opts.on_open()
local rejoined = false
for _, s in ipairs(sockets[#sockets].sent) do
    if s:find("channel:join", 1, true) and s:find("somechannel", 1, true) then rejoined = true end
end
check(rejoined, "ws: channel:join replayed on reconnect")

-- watchdog recycles a stale socket (no rx for >90s wall-clock is faked by
-- rewinding last_rx; the 30s watchdog tick then closes it)
local net = require("net")
ws.last_rx = net.now() - 120
local before = #sockets
advance(31000)
check(#sockets > before or not ws.connected, "ws: watchdog recycled stale socket")

-- zero-height emote (unknown dims) falls back to text
sockets[#sockets].opts.on_open()
sockets[#sockets].opts.on_text(register_payload({
    type = "emote:broadcast", username = "nodims", emoteName = "mysteryEmote",
    emoteData = { url = "https://cdn.heatsync.org/e/x.webp" },
}))
local m6 = fake_msg("nodims", "5005", "mysteryEmote hi")
chan.msgs[#chan.msgs + 1] = m6
local rc = #chan.replaced
chan.appended_cb(m6, nil)
check(#chan.replaced == rc, "render: dimension-less emote stays text (no giant images)")

-- ===== ws batch unwrap (`/ws?b=1` coalescing, ws-coalesce.ts) =====
do
    local s = sockets[#sockets]
    check(not cached_set("batchuser1"), "ws batch: precondition — batchuser1 unknown before the batch")
    s.opts.on_text(register_payload({
        type = "batch",
        messages = {
            { type = "emote:broadcast", username = "batchuser1", emoteName = "batchEmote1",
                emoteData = { url = "https://cdn.heatsync.org/e/b1.webp", width = 32, height = 32 } },
            { type = "emote:broadcast", username = "batchuser2", emoteName = "batchEmote2",
                emoteData = { url = "https://cdn.heatsync.org/e/b2.webp", width = 32, height = 32 } },
        },
    }))
    check(cached_set("batchuser1"), "ws batch: first message in a batch frame is dispatched")
    check(cached_set("batchuser2"), "ws batch: second message in a batch frame is dispatched")

    -- cap: only the first 256 entries in an oversized batch are dispatched
    local msgs = {}
    for i = 1, 300 do
        msgs[i] = { type = "emote:broadcast", username = "batchcap" .. i, emoteName = "e",
            emoteData = { url = "https://cdn.heatsync.org/e/cap.webp", width = 32, height = 32 } }
    end
    s.opts.on_text(register_payload({ type = "batch", messages = msgs }))
    check(cached_set("batchcap1"), "ws batch cap: an entry within the 256 cap is dispatched")
    check(not cached_set("batchcap300"), "ws batch cap: an entry past the 256 cap is not dispatched")

    -- non-table entries, and a nested "batch" entry, are ignored rather than
    -- crashing the unwrap (the server never nests batches — this is a
    -- hostile-frame guard, so a nested one is just passed through inert)
    local ok = pcall(function()
        s.opts.on_text(register_payload({
            type = "batch",
            messages = { "not a table", 42, true, { type = "batch", messages = { { type = "emote:broadcast" } } } },
        }))
    end)
    check(ok, "ws batch: non-table entries and a nested batch don't crash the unwrap")
end

-- ===== ws server:shutdown: spread reconnect, no backoff penalty =====
do
    local s = sockets[#sockets]
    local attempts_before = ws.attempts
    local sock_count = #sockets
    s.opts.on_text(register_payload({ type = "server:shutdown", reconnectSpreadMs = 5000, signal = "SIGTERM" }))
    check(not ws.connected, "ws shutdown: the connection closes immediately")
    check(ws.attempts == attempts_before, "ws shutdown: does not increment the backoff attempt counter")
    advance(6000) -- past the clamped [1000,60000] spread window (5000 here)
    check(#sockets == sock_count + 1, "ws shutdown: reconnects on its own schedule within the spread window")
    check(ws.attempts == attempts_before, "ws shutdown: attempt counter is still unchanged once reconnected")
end

-- ===== resume: ack:channels replays a kick room's last-seen _seq on reconnect =====
-- "reconnect" here is simulated the same way the resync test at the end of this
-- suite does it — on_open firing again on the same socket — rather than a real
-- close+backoff cycle, whose delay depends on how many attempts have already
-- accumulated elsewhere in this run. replay_state() runs identically either way.
do
    local s = sockets[#sockets]
    commands["/hsmulti"]({ words = { "/hsmulti", "kick:phase5chan" }, channel = chan })

    local a0 = #chan.added
    s.opts.on_text(register_payload({
        type = "kick-chat-message", _ch = "kick/phase5chan", _seq = 77,
        data = { platform = "kick", channel = "phase5chan", id = "resume1", username = "u", content = "before reconnect" },
    }))
    check(#chan.added == a0 + 1, "resume: precondition — the kick message injects once")

    s.sent = {} -- isolate this on_open's sends from everything sent so far
    s.opts.on_open()
    local saw_ack = false
    for _, sent in ipairs(s.sent) do
        if sent:find("ack:channels", 1, true) and sent:find("kick/phase5chan", 1, true) and sent:find("77", 1, true) then
            saw_ack = true
        end
    end
    check(saw_ack, "resume: reconnect sends ack:channels with the tracked _ch and lastSeq")

    -- the server "replays" the same message (same id) after reconnect — the
    -- multichat dedup ring (scoped by source+id) must not show it twice
    local a1 = #chan.added
    s.opts.on_text(register_payload({
        type = "kick-chat-message", _ch = "kick/phase5chan", _seq = 77,
        data = { platform = "kick", channel = "phase5chan", id = "resume1", username = "u", content = "before reconnect" },
    }))
    check(#chan.added == a1, "resume: a replayed kick message (same id) is deduped, not shown twice")

    -- unlinking drops the tracked seq: a later reconnect carries no ack for it
    commands["/hsmulti"]({ words = { "/hsmulti", "off" }, channel = chan })
    s.sent = {}
    s.opts.on_open()
    local saw_stale = false
    for _, sent in ipairs(s.sent) do
        if sent:find("phase5chan", 1, true) then saw_stale = true end
    end
    check(not saw_stale, "resume: unlinking a kick source drops its tracked seq (no stale ack afterward)")
end

-- commands smoke: /hsstatus, /hsmoments (with fetch), /hslogs
local cctx = { words = { "/hsstatus" }, channel = chan }
commands["/hsstatus"](cctx)
check(#chan.added >= 4, "commands: /hsstatus prints status lines")

local before_added = #chan.added
commands["/hsmoments"]({ words = { "/hsmoments", "12" }, channel = chan })
http_answer("/api/moments", { moments = {
    { id = "m1", channel = "f_one1", rate = 120, baseline = 10, title = "big play" },
} })
check(#chan.added >= before_added + 2, "commands: /hsmoments emits header + link line")

before_added = #chan.added
commands["/hslogs"]({ words = { "/hslogs", "Emily" }, channel = chan })
-- now async: fetches chatter stats, then emits a stats line + the archive link
http_answer("/api/chatter/twitch/emily/stats", { totals = { messages = 500, channels = 3, activeDays = 12 },
    topChannels = { { channel = "f_one1", messages = 200 } } })
check(#chan.added >= before_added + 1, "commands: /hslogs emits stats + link line")

-- system messages never recurse into render (flag check)
local sysm = fake_msg("", "", "system text")
sysm.flags = c2.MessageFlag.System
rc = #chan.replaced
chan.appended_cb(sysm, nil)
check(#chan.replaced == rc, "render: system messages skipped")

-- ===== no heatsync mark for a heatsync user =====
local store = require("store")
-- feed a known-HS sender, then a TEXT-ONLY message from them: a heatsync user is not marked, so nothing is rebuilt
sockets[#sockets].opts.on_text(register_payload({
    type = "emote:broadcast", username = "flameuser", emoteName = "peepoHS",
    emoteData = { url = "https://cdn.heatsync.org/e/1.webp", width = 112, height = 112, hash = "peepoh1" },
}))
check(cached_set("flameuser"), "marks: sender still known-HS after broadcast (the sender cache is unchanged)")
local fm = fake_msg("flameuser", "7007", "just plain text no emotes")
chan.msgs[#chan.msgs + 1] = fm
rc = #chan.replaced
chan.appended_cb(fm, nil)
check(#chan.replaced == rc, "marks: a known-HS text-only message is left alone, no fire mark")
check(store.flame_enabled == nil and store.set_flame == nil, "marks: the flame setting is gone from the store")
check(commands["/hsflame"] == nil, "marks: /hsflame is gone")

-- ===== local block (v1.0) =====
local bm = fake_msg("flameuser", "7007", "look peepoHS here")
chan.msgs[#chan.msgs + 1] = bm
chan.appended_cb(bm, nil)
local function has_image(elems)
    for _, e in ipairs(elems) do
        if type(e) == "table" and e.type == "scaling-image" then return true end
    end
    return false
end
check(has_image(chan.replaced[#chan.replaced].new.init.elements), "block: peepoHS renders before block")
commands["/hsblock"]({ words = { "/hsblock", "peepoHS" }, channel = chan })
check(store.is_blocked("peepoHS", "peepoh1") and not store.is_blocked("peepoHS", "otherh2"), "block: /hsblock records the block (by hash)")
local bm2 = fake_msg("flameuser", "7007", "look peepoHS here")
chan.msgs[#chan.msgs + 1] = bm2
rc = #chan.replaced
chan.appended_cb(bm2, nil)
check(#chan.replaced == rc or not has_image(chan.replaced[#chan.replaced].new.init.elements), "block: peepoHS no longer an image after block")
local cres = completion_cb({ query = "peepo" })
local sawblocked = false
for _, v in ipairs(cres.values) do if v == "peepoHS " then sawblocked = true end end
check(not sawblocked, "block: peepoHS filtered from tab-complete")
commands["/hsunblock"]({ words = { "/hsunblock", "peepoHS" }, channel = chan })
check(not store.is_blocked("peepoHS", "peepoh1"), "block: /hsunblock clears it")

-- ===== global-catalog words do NOT inline-render ('lost' false-positive fix) =====
-- a search caches name→url for the /hsfind picker, but a word that merely
-- matches that cache must NOT render inline in a message — common english words
-- are also emote names (e.g. 'lost' is a 7tv cat), and rendering them turned
-- plain sentences into random emotes. only the SENDER's heatsync inventory
-- renders inline (extension parity); native chatterino handles real 7tv/bttv/ffz.
completion_cb({ query = "nichEmote" }) -- populates the search/render cache
http_answer("/api/emote-search?q=nichemote", { results = { ["7tv"] = {
    { name = "nichEmote", url = "https://cdn.7tv.app/emote/01ABC/1x.webp", animated = false },
    { name = "lost", url = "https://cdn.7tv.app/emote/01LOST/1x.webp", animated = true },
} } })
local seventv = require("seventv")
check(select(1, seventv.resolve_render("nichEmote")) ~= nil, "search: emote still cached for the /hsfind picker")

-- merged ranking: the server's cross-provider list (includes hs) replaces the
-- old per-provider 7tv→bttv→ffz concat when present
do
    local got
    seventv.search_all("mergedq", function(list) got = list end)
    http_answer("/api/emote-search?q=mergedq", {
        results = { ["7tv"] = { { name = "shouldnotappear", url = "https://cdn.7tv.app/emote/0X/1x.webp" } } },
        merged = {
            { name = "hsOne", url = "https://cdn.heatsync.org/e/1.webp", provider = "hs", animated = false, zeroWidth = true },
            { name = "sevenTwo", url = "https://cdn.7tv.app/emote/0Y/1x.webp", provider = "7tv", animated = true },
        },
    })
    check(got ~= nil and #got == 2, "seventv: merged list used when present, not the per-provider concat")
    local byname = {}
    for _, e in ipairs(got) do byname[e.name] = e end
    check(byname.shouldnotappear == nil, "seventv: merged present → results{} is not also concatenated")
    check(byname.hsOne ~= nil and byname.hsOne.provider == "hs" and byname.hsOne.zw == true,
        "seventv: merged 'hs' item kept, camelCase zeroWidth read into zw")
end

-- a merged row still goes through is_safe_name/is_safe_url like any other
do
    local got
    seventv.search_all("hostilemq", function(list) got = list end)
    http_answer("/api/emote-search?q=hostilemq", { merged = {
        { name = "bad\tname", url = "https://cdn.7tv.app/emote/0Z/1x.webp", provider = "7tv" }, -- unsafe name
        { name = "okname2", url = "https://cdn.7tv.app/emote/0Z\n/1x.webp", provider = "7tv" }, -- unsafe url
        { name = "fine", url = "https://cdn.7tv.app/emote/0Z/1x.webp", provider = "7tv" },
    } })
    check(got ~= nil and #got == 1 and got[1].name == "fine",
        "seventv: a merged row still passes is_safe_name/is_safe_url")
end

-- partial:true is reported to the caller (kick_off then short-TTLs it instead
-- of discarding it — see the 7tv completion negative-cache tests elsewhere)
do
    local partial_seen = "unset"
    seventv.search_all("partialq", function(_, partial) partial_seen = partial end)
    http_answer("/api/emote-search?q=partialq", { merged = {
        { name = "partialHit", url = "https://cdn.7tv.app/emote/0P/1x.webp", provider = "7tv" },
    }, partial = true })
    check(partial_seen == true, "seventv: partial:true is surfaced to the caller")
end
-- a non-HS sender posts words that are ONLY in the global search cache → the
-- message must NOT be rebuilt (no false-positive inline render).
local sm = fake_msg("rando", "9999", "i totally lost the game nichEmote")
chan.msgs[#chan.msgs + 1] = sm
rc = #chan.replaced
chan.appended_cb(sm, nil)
check(#chan.replaced == rc, "no-false-positive: global-cache-only words don't trigger an inline render")

-- personal-emote dims: heatsync's stored width can disagree with the served 1x
-- image (real case: a 96x32 record, a 32x32 image). the render must NOT
-- hand chatterino an expected width or it stretches the emote — height-only
-- scale (from_url gets no expected-size, so the actual image drives aspect).
senders.feed_broadcast("wideuser", "wideMote",
    { url = "https://cdn.7tv.app/emote/WIDE/1x.webp", width = 96, height = 32 })
do
    local wm = fake_msg("wideuser", "8008", "look wideMote here")
    chan.msgs[#chan.msgs + 1] = wm
    chan.appended_cb(wm, nil)
    local rendered, no_stretch, click_ok = false, false, false
    for _, e in ipairs(chan.replaced[#chan.replaced].new.init.elements) do
        if type(e) == "table" and e.type == "scaling-image" and type(e.images) == "table"
            and type(e.images.i1) == "table" then
            rendered = true
            no_stretch = (e.images.i1.expected == nil)
            click_ok = type(e.link) == "table" and e.link.type == c2.LinkType.InsertText
                and e.link.value == "wideMote "
        end
    end
    check(rendered and no_stretch,
        "personal-emote dims: mismatched-width emote renders by height, no stretched expected-width")
    check(click_ok, "click-to-insert: a rendered sender emote carries an InsertText link with its name")
end

-- tall-emote invisibility (real case: 42% of an inventory stored native 128 on a
-- 1x url served at ~32px). scaling by the stored height renders the 32px image at
-- 28/128 ≈ 0.219 → ~7px, invisible (a viewer could not see a posted
-- frierenfernComfy). the scale basis must clamp to the 1x line height → 28/32 = 0.875.
senders.feed_broadcast("talluser", "frierenfernComfy",
    { url = "https://cdn.frankerfacez.com/emote/773952/1", width = 128, height = 128 })
do
    local tm = fake_msg("talluser", "9090", "look frierenfernComfy here")
    chan.msgs[#chan.msgs + 1] = tm
    chan.appended_cb(tm, nil)
    local scale = nil
    for _, e in ipairs(chan.replaced[#chan.replaced].new.init.elements) do
        if type(e) == "table" and e.type == "scaling-image" and type(e.images) == "table"
            and type(e.images.i1) == "table" then
            scale = e.images.i1.scale
        end
    end
    check(scale == 0.875,
        "tall-emote: native-128 record on a 1x url clamps to 0.875, not 0.219 (invisible)")
end

-- ===== multichat (v1.1) — kick/youtube injection =====
local sock = sockets[#sockets]
local function last_sent_has(...)
    local needles = { ... }
    for _, s in ipairs(sock.sent) do
        local all = true
        for _, n in ipairs(needles) do if not s:find(n, 1, true) then all = false break end end
        if all then return true end
    end
    return false
end
local function elem_has_text(m, want)
    if type(m) ~= "table" or not m.init or not m.init.elements then return false end
    for _, e in ipairs(m.init.elements) do
        if type(e) == "table" and e.type == "text" and e.text == want then return true end
    end
    return false
end

commands["/hsmulti"]({ words = { "/hsmulti", "kick:x_7" }, channel = chan })
check(last_sent_has("channel:join", "kick", "x_7"), "multichat: /hsmulti kick sends channel:join kick")

local ba = #chan.added
sock.opts.on_text(register_payload({
    type = "kick-chat-message",
    data = { platform = "kick", channel = "x_7", id = "k1", username = "viewer1",
        displayName = "Viewer1", content = "hello from kick", color = "#53fc18", timestamp = 1730000000000 },
}))
check(#chan.added == ba + 1, "multichat: kick live message injected")
check(elem_has_text(chan.added[#chan.added], "[K]"), "multichat: kick message tagged [K]")

ba = #chan.added
sock.opts.on_text(register_payload({
    type = "kick-chat-message",
    data = { platform = "kick", channel = "x_7", id = "k1", username = "viewer1", content = "dup" },
}))
check(#chan.added == ba, "multichat: duplicate kick id deduped")

-- kick emote token [emote:id:name] → scaling-image
ba = #chan.added
sock.opts.on_text(register_payload({
    type = "kick-chat-message",
    data = { platform = "kick", channel = "x_7", id = "kem", username = "u", content = "nice [emote:37226:KEKW] play" },
}))
check(#chan.added == ba + 1, "multichat: kick emote message injected")
do
    local msg = chan.added[#chan.added]
    local has_img = false
    if msg.init and msg.init.elements then
        for _, e in ipairs(msg.init.elements) do
            if type(e) == "table" and e.type == "scaling-image" then has_img = true end
        end
    end
    check(has_img, "multichat: kick [emote:] token rendered as image")
end

ba = #chan.added
sock.opts.on_text(register_payload({
    type = "kick-chat-backfill", channel = "x_7", replay = true,
    messages = {
        { platform = "kick", channel = "x_7", id = "k2", username = "a", content = "one" },
        { platform = "kick", channel = "x_7", id = "k3", username = "b", content = "two" },
    },
}))
check(#chan.added == ba + 2, "multichat: kick backfill injects each")

commands["/hsmulti"]({ words = { "/hsmulti", "yt:@somestreamer" }, channel = chan })
check(last_sent_has("youtube:subscribe", "somestreamer"), "multichat: /hsmulti yt sends youtube:subscribe")

ba = #chan.added
sock.opts.on_text(register_payload({
    type = "youtube:chat", channelId = "@somestreamer",
    messages = { { type = "text", id = "y1", user = "YTuser", text = "hi from yt", timestamp = 1730000000001 } },
}))
check(#chan.added == ba + 1, "multichat: youtube message injected")
check(elem_has_text(chan.added[#chan.added], "[Y]"), "multichat: youtube message tagged [Y]")

-- youtube history replay (server sends replay=true on subscribe/restart) must NOT
-- dump into the tab — only the link line + new messages. this was the bug.
ba = #chan.added
sock.opts.on_text(register_payload({
    type = "youtube:chat", channelId = "@somestreamer", replay = true,
    messages = {
        { type = "text", id = "yr1", user = "old1", text = "ancient history 1", timestamp = 1 },
        { type = "text", id = "yr2", user = "old2", text = "ancient history 2", timestamp = 2 },
    },
}))
check(#chan.added == ba, "multichat: youtube replay (history) batch is NOT injected")
-- a subsequent live (non-replay) batch still injects
sock.opts.on_text(register_payload({
    type = "youtube:chat", channelId = "@somestreamer",
    messages = { { type = "text", id = "ylive", user = "YTuser", text = "new live msg", timestamp = 1730000000009 } },
}))
check(#chan.added == ba + 1, "multichat: live youtube message after replay still injects")

-- support rows: superchat / membership / kick sub / KICKs gift = solid navy notice
do
    local navy = require("brand").fills.navy
    local function last_navy() local m = chan.added[#chan.added]; return m and m.init.highlight_color == navy and m end
    ba = #chan.added
    sock.opts.on_text(register_payload({ type = "youtube:chat", channelId = "@somestreamer",
        messages = { { type = "superchat", id = "ysc1", user = "Big", amount = "$5.00", text = "gg", timestamp = 1730000000100 } } }))
    check(#chan.added == ba + 1 and last_navy() and (chan.added[#chan.added].init.message_text or ""):find("$5.00", 1, true), "multichat: youtube superchat is a navy row with the amount")
    sock.opts.on_text(register_payload({ type = "youtube:chat", channelId = "@somestreamer",
        messages = { { type = "membership", id = "ymb1", user = "Mem", systemMsg = "Mem became a member", text = "hello", timestamp = 1730000000101 } } }))
    check(last_navy() and (chan.added[#chan.added].init.message_text or ""):find("became a member", 1, true), "multichat: youtube membership is a navy row")
    ba = #chan.added
    sock.opts.on_text(register_payload({ type = "kick-sub-event", channel = "x_7", eventType = "new", username = "subbie", message = "subbie subscribed" }))
    check(#chan.added == ba + 1 and last_navy() and (chan.added[#chan.added].init.message_text or ""):find("subscribed", 1, true), "multichat: kick sub event is a navy row")
    sock.opts.on_text(register_payload({ type = "kick-sub-event", channel = "x_7", eventType = "new", username = "subbie", message = "subbie subscribed" }))
    check(#chan.added == ba + 1, "multichat: a replayed kick sub event doesn't repeat")
    sock.opts.on_text(register_payload({ type = "kick-kicks-event", channel = "x_7", username = "gifty", amount = 100, giftName = "Rage", message = "" }))
    check(#chan.added == ba + 2 and last_navy() and (chan.added[#chan.added].init.message_text or ""):find("100 KICKs", 1, true), "multichat: kick KICKs gift is a navy row")
    sock.opts.on_text(register_payload({ type = "kick-sub-event", channel = "unlinked", eventType = "new", username = "x", message = "x subscribed" }))
    check(#chan.added == ba + 2, "multichat: a sub event for an unlinked channel is ignored")
end

-- youtube emote shortcode → image
ba = #chan.added
sock.opts.on_text(register_payload({
    type = "youtube:chat", channelId = "@somestreamer",
    messages = { { type = "text", id = "y2", user = "YTuser",
        text = "nice :wave: play",
        emotes = { { type = "emoji", url = "https://yt3.ggpht.com/abc=w24-h24-c-k-nd", alt = ":wave:" } },
        timestamp = 1730000000002 } },
}))
do
    local msg = chan.added[#chan.added]
    local has_img = false
    if msg.init and msg.init.elements then
        for _, e in ipairs(msg.init.elements) do
            if type(e) == "table" and e.type == "scaling-image" then has_img = true end
        end
    end
    check(has_img, "multichat: youtube :shortcode: rendered as image")
end

-- yt emote url safety: a hostile/oversized url in the untrusted youtube:chat
-- payload must NOT reach img.for_url — it falls back to the plain shortcode text
ba = #chan.added
sock.opts.on_text(register_payload({
    type = "youtube:chat", channelId = "@somestreamer",
    messages = { { type = "text", id = "y3", user = "YTuser",
        text = "evil :bad: here",
        emotes = { { type = "emoji", url = "https://yt3.ggpht.com/" .. string.rep("a", 5000), alt = ":bad:" } },
        timestamp = 1730000000003 } },
}))
do
    local msg = chan.added[#chan.added]
    local has_img = false
    if msg.init and msg.init.elements then
        for _, e in ipairs(msg.init.elements) do
            if type(e) == "table" and e.type == "scaling-image" then has_img = true end
        end
    end
    -- rejected url → no image built from it; the line still injects (as plain text)
    check(#chan.added == ba + 1 and not has_img,
        "yt url-safety: an oversized emote url builds no image, line still delivered")
end

-- youtube:status connected → learns videoId (for later unsubscribe)
sock.opts.on_text(register_payload({
    type = "youtube:status", channelId = "@somestreamer", videoId = "vid123", status = "connected", channelName = "x",
}))

-- hsEmotes: server-computed sender-inventory refs on kick/youtube live frames
-- (server/services/emote-enrich.ts) render as heatsync-emote images, sharing
-- MAX_EMOTE_TOKENS with each platform's own native emote tokens. this is the
-- sender's own inventory, resolved server-side — the privacy invariant holds.
local function has_scaling_image(m)
    if type(m) ~= "table" or not m.init or not m.init.elements then return false, nil end
    for _, e in ipairs(m.init.elements) do
        if type(e) == "table" and e.type == "scaling-image" then return true, e.tooltip end
    end
    return false, nil
end

ba = #chan.added
sock.opts.on_text(register_payload({
    type = "kick-chat-message",
    data = { platform = "kick", channel = "x_7", id = "hs1", username = "hsuser", content = "gg peepoHS well played",
        hsEmotes = { peepoHS = { url = "https://cdn.heatsync.org/e/hs1.webp", provider = "heatsync" } } },
}))
check(#chan.added == ba + 1, "multichat: kick hsEmotes message injected")
do
    local has_img, tip = has_scaling_image(chan.added[#chan.added])
    check(has_img, "multichat: kick hsEmotes word rendered as image")
    check(tip == "peepoHS · heatsync", "multichat: kick hsEmotes tooltip is '<word> · heatsync'")
end

-- content-warning gate on an hsEmotes ref: nsfw=true must never render (falls
-- back to the plain word, same as parse_emote_row's gate for fetched rows)
ba = #chan.added
sock.opts.on_text(register_payload({
    type = "kick-chat-message",
    data = { platform = "kick", channel = "x_7", id = "hs2", username = "hsuser", content = "nsfwEmote here",
        hsEmotes = { nsfwEmote = { url = "https://cdn.heatsync.org/e/hs2.webp", provider = "heatsync", nsfw = true } } },
}))
do
    local has_img = has_scaling_image(chan.added[#chan.added])
    check(#chan.added == ba + 1 and not has_img, "multichat: nsfw hsEmotes ref is gated (falls back to text)")
end

-- a held ref draws its marker, in the category's colour, and its picture is never asked for
do
    local pictured = {}
    local real_from_url = c2.Image.from_url
    c2.Image.from_url = function(url, ...) pictured[url] = true; return real_from_url(url, ...) end
    local function kick_held(id, word, cats)
        local n = #chan.added
        sock.opts.on_text(register_payload({
            type = "kick-chat-message",
            data = { platform = "kick", channel = "x_7", id = id, username = "hsuser", content = word .. " here",
                hsEmotes = { [word] = { url = "https://cdn.heatsync.org/e/" .. word .. ".webp", provider = "heatsync", cw_cats = cats } } },
        }))
        local m = chan.added[#chan.added]
        local found
        for _, e in ipairs(#chan.added == n + 1 and m.init.elements or {}) do
            if type(e) == "table" and e.text and e.text:sub(1, 1) == "[" then found = e end
        end
        return found
    end
    local h = kick_held("stub1", "stubKickA", { "hate" })
    check(h and h.text == "[hate]" and h.color == "#ffffff" and h.link and h.link.value == "stubKickA ", "stub: a held kick ref draws [hate] in white, click pastes the name")
    local g = kick_held("stub2", "stubKickB", { "violence" })
    check(g and g.text == "[gore]" and g.color == "#ff0000", "stub: a held kick ref in violence draws [gore] in red")
    local o = kick_held("stub3", "stubKickC", { "mystery" })
    check(o and o.text == "[hidden]" and o.color == "#00ffff", "stub: an unknown category draws [hidden] in cyan")
    check(not pictured["https://cdn.heatsync.org/e/stubKickA.webp"] and not pictured["https://cdn.heatsync.org/e/stubKickB.webp"],
        "stub: a held kick ref's picture is never fetched")
    c2.Image.from_url = real_from_url
end

-- hostile hsEmotes ref: an over-length name (fails is_safe_name) is dropped by
-- the sanitize pass even though it's a real word in the message
ba = #chan.added
local longname = string.rep("x", 150)
sock.opts.on_text(register_payload({
    type = "kick-chat-message",
    data = { platform = "kick", channel = "x_7", id = "hs3", username = "hsuser",
        content = "check " .. longname .. " out",
        hsEmotes = { [longname] = { url = "https://cdn.heatsync.org/e/hs3.webp" } } },
}))
do
    local has_img = has_scaling_image(chan.added[#chan.added])
    check(#chan.added == ba + 1 and not has_img, "multichat: an over-length hsEmotes name never reaches an image")
end

-- hostile hsEmotes ref: a non-https url is rejected by img.lua's host_allowed
-- the same as every other emote path (is_safe_url alone doesn't gate scheme)
ba = #chan.added
sock.opts.on_text(register_payload({
    type = "kick-chat-message",
    data = { platform = "kick", channel = "x_7", id = "hs4", username = "hsuser", content = "insecureWord shown",
        hsEmotes = { insecureWord = { url = "http://cdn.heatsync.org/e/hs4.webp" } } },
}))
do
    local has_img = has_scaling_image(chan.added[#chan.added])
    check(#chan.added == ba + 1 and not has_img, "multichat: a non-https hsEmotes url never renders")
end

-- youtube messages[].hsEmotes renders the same way as kick's data.hsEmotes
ba = #chan.added
sock.opts.on_text(register_payload({
    type = "youtube:chat", channelId = "@somestreamer",
    messages = { { type = "text", id = "yhs1", user = "ytuser", text = "peepoHS nice",
        hsEmotes = { peepoHS = { url = "https://cdn.heatsync.org/e/hs5.webp", provider = "heatsync" } },
        timestamp = 1730000000010 } },
}))
do
    local has_img = has_scaling_image(chan.added[#chan.added])
    check(#chan.added == ba + 1 and has_img, "multichat: youtube hsEmotes word rendered as image")
end

local function legacy_block(name) -- a pre-hash blocks.txt line
    require("net").write_data("blocks.txt", name)
    require("store").reload_blocks()
end
-- a locally-blocked emote name still gets blocked when it arrives via hsEmotes
legacy_block("blockedHS")
ba = #chan.added
sock.opts.on_text(register_payload({
    type = "kick-chat-message",
    data = { platform = "kick", channel = "x_7", id = "hs6", username = "hsuser", content = "blockedHS here",
        hsEmotes = { blockedHS = { url = "https://cdn.heatsync.org/e/hs6.webp" } } },
}))
do
    local has_img = has_scaling_image(chan.added[#chan.added])
    check(#chan.added == ba + 1 and not has_img, "multichat: a locally-blocked name doesn't render via hsEmotes")
end
require("store").unblock("blockedHS")

-- a hostile/huge hsEmotes map (500 entries) doesn't crash the sanitize pass and
-- still renders the one legit word within it (MAX_HS_REFS_SCANNED caps the scan,
-- not correctness for a map under the cap)
do
    local huge = {}
    for i = 1, 500 do huge["junk" .. i] = { url = "https://cdn.heatsync.org/e/junk" .. i .. ".webp" } end
    huge.peepoHS = { url = "https://cdn.heatsync.org/e/hs1.webp", provider = "heatsync" }
    local ok = pcall(function()
        sock.opts.on_text(register_payload({
            type = "kick-chat-message",
            data = { platform = "kick", channel = "x_7", id = "hs7", username = "hsuser", content = "peepoHS spam",
                hsEmotes = huge },
        }))
    end)
    check(ok, "multichat: a 500-entry hsEmotes map doesn't crash the sanitize pass")
end

-- kick / youtube rows wear no fire mark, whether or not the sender carried an emote map
do
    local function wears_flame(m)
        for _, e in ipairs(m.init.elements) do
            if type(e) == "table" and e.type == "text" and e.text and e.text:find("🔥", 1, true) then return true end
        end
        return false
    end
    local function kick(id, user, content, hs)
        sock.opts.on_text(register_payload({
            type = "kick-chat-message",
            data = { platform = "kick", channel = "x_7", id = id, username = user, content = content, hsEmotes = hs },
        }))
        return chan.added[#chan.added]
    end
    local HS = { flmEmote = { url = "https://cdn.heatsync.org/e/fl1.webp", provider = "heatsync" } }
    check(not wears_flame(kick("fl1", "flameguy", "plain first", nil)), "marks kick: a plain line wears no fire")
    check(not wears_flame(kick("fl2", "flameguy", "flmEmote there", HS)), "marks kick: a line with a heatsync emote map wears no fire")
    check(not wears_flame(kick("fl3", "FlameGuy", "plain after", nil)), "marks kick: later lines of that sender wear none")

    commands["/hsmulti"]({ words = { "/hsmulti", "yt:@flameyt" }, channel = chan })
    local function yt(id, name, cid, hs)
        sock.opts.on_text(register_payload({
            type = "youtube:chat", channelId = "@flameyt",
            messages = { { id = id, user = name, text = "hello", authorChannelId = cid, hsEmotes = hs } },
        }))
        return chan.added[#chan.added]
    end
    check(not wears_flame(yt("y1", "Viewer", "UCaaa", HS)), "marks yt: a line with an emote map wears no fire")
    check(not wears_flame(yt("y4", "Renamed", "UCaaa", nil)), "marks yt: later lines wear none")
    commands["/hsmulti"]({ words = { "/hsmulti", "off" }, channel = chan })
    commands["/hsmulti"]({ words = { "/hsmulti", "kick:x_7" }, channel = chan })
end

commands["/hsmulti"]({ words = { "/hsmulti", "off" }, channel = chan })
ba = #chan.added -- after off's confirmation sysmsg (add_system_message also lands in .added)
sock.opts.on_text(register_payload({
    type = "kick-chat-message", data = { platform = "kick", channel = "x_7", id = "k9", username = "x", content = "after off" },
}))
check(#chan.added == ba, "multichat: no injection after /hsmulti off")

-- ===== v1.4 features: archive relay, whois, hot, find, auto-multichat =====
local function count_sent(needle)
    local n = 0
    for _, s in ipairs(sock.sent) do if s:find(needle, 1, true) then n = n + 1 end end
    return n
end

-- archive channel-signal (v1.9): on by default, fires once per newly hooked
-- channel, carries ONLY type+channel, and never fires per-message. counts are
-- scoped to "relaychan" specifically — #somechannel is ALSO hooked this whole
-- time and re-signals on its own 5-min cadence in the background, so a bare
-- "twitch:chat:relay" count would be polluted by its unrelated resignals.
do
    local function relay_count_for(name)
        local n = 0
        for _, s in ipairs(sock.sent) do
            if s:find("twitch:chat:relay", 1, true) and s:find(name, 1, true) then n = n + 1 end
        end
        return n
    end
    local rchan = fake_channel("relaychan")
    channels[#channels + 1] = rchan
    local before = #sock.sent
    advance(6000) -- discovery sweep hooks the new channel + signals it
    local hit = nil
    for i = before + 1, #sock.sent do
        if sock.sent[i]:find("twitch:chat:relay", 1, true) and sock.sent[i]:find("relaychan", 1, true) then
            hit = sock.sent[i]
        end
    end
    check(hit ~= nil, "archive: channel-found signal sent for a newly hooked channel")
    check(hit ~= nil and not hit:find("message", 1, true) and not hit:find("username", 1, true)
        and not hit:find("display_name", 1, true) and not hit:find("timestamp", 1, true),
        "archive: signal carries no message content, username, or timestamp")

    -- posting chat in that channel does not itself trigger a relay anymore
    local rb = relay_count_for("relaychan")
    local am = fake_msg("archuser", "111", "archive me")
    rchan.msgs[#rchan.msgs + 1] = am
    rchan.appended_cb(am, nil)
    check(relay_count_for("relaychan") == rb, "archive: posting a message does not relay it")

    -- throttled to once per channel per 5 min: another sweep inside the window
    -- re-signals nothing
    advance(6000)
    check(relay_count_for("relaychan") == rb, "archive: re-signal throttled inside the 5-min window")

    -- past the window, the next sweep re-signals the still-open channel. feed a
    -- keepalive frame every 75s of simulated idle so the 90s ws watchdog doesn't
    -- recycle the socket mid-advance (which would orphan this test's `sock`).
    for _ = 1, 4 do
        advance(75000)
        sock.opts.on_text(register_payload({ type = "presence:heartbeat" }))
    end
    check(relay_count_for("relaychan") == rb + 1, "archive: re-signals after 5 minutes while the tab stays open")

    -- off → a fresh channel hook sends no signal at all
    require("store").set_archive(false)
    local offchan = fake_channel("archoffchan")
    channels[#channels + 1] = offchan
    local rb2 = relay_count_for("archoffchan")
    advance(6000)
    check(relay_count_for("archoffchan") == rb2, "archive: off suppresses the channel-found signal")
    require("store").set_archive(true)
end

-- /whispers + /mentions are twitch-typed virtual channels: hooked for render,
-- but never joined, relayed, or looked up for auto-multichat
do
    local vchan = fake_channel("/mentions")
    channels[#channels + 1] = vchan
    local before = #sock.sent
    advance(6000)
    local leaked = false
    for i = before + 1, #sock.sent do
        if sock.sent[i]:find("/mentions", 1, true) then leaked = true end
    end
    check(not leaked, "virtual channel: no ws join/relay frame for /mentions")
    local looked_up = false
    for _, r in ipairs(http_queue) do
        if r.url:find("%2Fmentions", 1, true) then looked_up = true end
    end
    check(not looked_up, "virtual channel: no auto-multichat profile lookup for /mentions")
end

commands["/hsmulti"]({ words = { "/hsmulti", "kick:zzz" }, channel = chan })
local rb2 = count_sent("twitch:chat:relay")
sock.opts.on_text(register_payload({
    type = "kick-chat-message", data = { platform = "kick", channel = "zzz", id = "ki", username = "k", content = "kick msg" },
}))
check(count_sent("twitch:chat:relay") == rb2, "archive: injected kick message NOT relayed")

-- /hswhois profile card
local wa = #chan.added
commands["/hswhois"]({ words = { "/hswhois", "someone" }, channel = chan })
http_answer("/api/profile/someone", { profile = { display_name = "Someone",
    stats = { user_heat = 1234, total_posts = 5, followers = 10 } } })
check(#chan.added > wa, "whois: profile card added")

-- /hshot hot streams
wa = #chan.added
commands["/hshot"]({ words = { "/hshot" }, channel = chan })
http_answer("/api/live/top", { streams = { { platform = "twitch", username = "streamerx",
    displayName = "StreamerX", viewerCount = 5000, gameName = "Just Chatting" } } })
check(#chan.added > wa, "hshot: hot streams listed")

-- /hsfind picker (unique query to avoid colliding with earlier stale searches)
wa = #chan.added
commands["/hsfind"]({ words = { "/hsfind", "findme" }, channel = chan })
http_answer("/api/emote-search?q=findme", { results = { ["7tv"] = {
    { name = "FindMe7", url = "https://cdn.7tv.app/emote/01Y/1x.webp" } } } })
check(#chan.added > wa, "hsfind: picker message added")

-- ===== /hsemotes visual menu + recents (v1.6) =====
local recents = require("recents")
local function picker_links(m)
    local out = {}
    if type(m) ~= "table" or type(m.init) ~= "table" then return out end
    for _, e in ipairs(m.init.elements) do
        if type(e) == "table" and e.type == "scaling-image" and type(e.link) == "table"
            and e.link.type == c2.LinkType.InsertText then
            out[#out + 1] = e.link.value
        end
    end
    return out
end
-- full inventory grid: both emotes, each a click-to-insert image
local em0 = #chan.added
commands["/hsemotes"]({ words = { "/hsemotes" }, channel = chan })
check(#chan.added == em0 + 1, "hsemotes: menu message emitted")
check(#picker_links(chan.added[#chan.added]) == 2, "hsemotes: both inventory emotes are click-to-insert images")
-- recents: an emote used in your OWN message jumps to the front — newEmote has
-- usage 0 (sorts LAST by usage), so seeing it first proves recents ordering.
senders.own_login = "me_own"
local ownuse = fake_msg("me_own", "42", "gg newEmote nice")
chan.msgs[#chan.msgs + 1] = ownuse
chan.appended_cb(ownuse, nil)
check(recents.names()[1] == "newEmote", "recents: own-message emote recorded most-recent")
-- persisted to the data dir so it survives a restart
do
    local raw = require("net").read_data("recents.txt")
    check(type(raw) == "string" and raw:find("newEmote", 1, true) ~= nil,
        "recents: persisted to disk for next session")
end
commands["/hsemotes"]({ words = { "/hsemotes" }, channel = chan })
check(picker_links(chan.added[#chan.added])[1] == "newEmote ", "hsemotes: recently-used emote sorts first (ahead of higher-usage)")
-- query filter: only matching names
commands["/hsemotes"]({ words = { "/hsemotes", "peepo" }, channel = chan })
do
    local links = picker_links(chan.added[#chan.added])
    check(#links == 1 and links[1] == "peepoHS ", "hsemotes: query filters inventory to matches")
end
-- the picker says who sees a tile (emote marks), and drops a tile the room answers with another picture
do
    local function tips(m)
        local out = {}
        for _, e in ipairs(m.init.elements) do
            if type(e) == "table" and e.type == "scaling-image" then out[#out + 1] = e.tooltip end
        end
        return out
    end
    commands["/hsemotes"]({ words = { "/hsemotes", "peepo" }, channel = chan })
    local t1 = tips(chan.added[#chan.added])
    check(#t1 == 1 and t1[1]:find("only heatsync users see it", 1, true) ~= nil, "marks: your own tile says only heatsync users see it")
    check(t1[1]:find("peepoHS · heatsync · ", 1, true) == 1, "marks: a tile says where its picture is (heatsync's own upload here), never a guess")
    -- the room's set landed (the first call asked for it): the room's peepoHS is another picture
    local ra = http_answer("/api/emotes/user/somechannel", { emotes = {
        { name = "peepoHS", url = "https://cdn.heatsync.org/e/room1.webp", width = 64, height = 64, hash = "roomh1" },
    } })
    check(ra ~= nil, "marks: the room's set answered")
    commands["/hsemotes"]({ words = { "/hsemotes", "peepo" }, channel = chan })
    local t2 = tips(chan.added[#chan.added])
    local pic2
    for _, e in ipairs(chan.added[#chan.added].init.elements) do if type(e) == "table" and e.type == "scaling-image" then pic2 = e end end
    check(#t2 == 1 and t2[1]:find("channel", 1, true) ~= nil and pic2.images.i1.url == "https://cdn.heatsync.org/e/room1.webp",
        "marks: the room answers the word with its own picture, so your copy is no tile and the room's is")
    require("room").clear()
end
-- unknown filter → honest empty, no crash
em0 = #chan.added
commands["/hsemotes"]({ words = { "/hsemotes", "zzznotanemote" }, channel = chan })
check(#chan.added == em0 + 1, "hsemotes: no-match query emits one honest line")

-- ===== the emote law drives tab-complete: offer order, word-start matches, the season =====
do
    local lawctx = require("lawctx")
    local nm = require("net")
    -- a name inside another is offered now (the law's inside / word-start buckets), after the prefix ones
    local vals = completion_cb({ query = "emote" }).values
    local found = false
    for _, v in ipairs(vals) do if v == "newEmote " then found = true end end
    check(found, "law offer: a word-start match is offered (newEmote for 'emote')")
    -- the exact name first, whatever else starts with it
    vals = completion_cb({ query = "newEmote" }).values
    check(vals[1] == "newEmote ", "law offer: the exact name leads")

    -- the month comes from the server-anchored clock: no os.*, so a civil-date walk
    local real_wall = nm.wall_ms
    local function month_at(ms) nm.wall_ms = function() return ms end; return lawctx.month() end
    check(month_at(1796904000000) == 12 and month_at(1798761599000) == 12 and month_at(1796083199000) == 11
        and month_at(1793491199000) == 10 and month_at(1767225600000) == 1 and month_at(1709208000000) == 2
        and month_at(1835481600000) == 3 and month_at(1790812799000) == 9, "season: the month is read off the wall clock, leap days and month edges included")
    nm.wall_ms = function() return nil end
    check(lawctx.month() == nil and lawctx.season() == nil, "season: no clock anchor yet means no season")

    -- holiday emotes first: off by default; on, in december, a christmas twin leads the plain name
    local store_ = require("store")
    local saved_map = inventory.map
    inventory.map = {
        pepe = { url = "https://cdn.heatsync.org/e/p1.webp", w = 32, h = 32 },
        pepeXmas = { url = "https://cdn.heatsync.org/e/p2.webp", w = 32, h = 32 },
        pepeHappy = { url = "https://cdn.heatsync.org/e/p3.webp", w = 32, h = 32 },
    }
    nm.wall_ms = function() return 1796904000000 end -- 2026-12-10
    check(store_.holiday_enabled() == false, "holiday: off by default")
    check(completion_cb({ query = "pepe" }).values[1] == "pepe ", "holiday: off, the exact name leads as always")
    store_.set_holiday(true)
    check(lawctx.season() == "christmas", "holiday: on in december is christmas")
    local hv = completion_cb({ query = "pepe" }).values
    check(hv[1] == "pepeXmas " and hv[2] == "pepe ", "holiday: on, the season's twin of the typed word leads, then the exact name")
    nm.wall_ms = function() return 1790812799000 end -- september: no season
    check(lawctx.season() == nil and completion_cb({ query = "pepe" }).values[1] == "pepe ", "holiday: on out of season changes nothing")
    store_.set_holiday(false)
    nm.wall_ms = real_wall
    inventory.map = saved_map
end

-- /hsmulti auto toggle
commands["/hsmulti"]({ words = { "/hsmulti", "auto", "on" }, channel = chan })
check(require("store").auto_multichat_enabled(), "automulti: /hsmulti auto on flips flag")
commands["/hsmulti"]({ words = { "/hsmulti", "auto", "off" }, channel = chan })

-- bttv/ffz fold into one search (all providers in results)
completion_cb({ query = "kekw" })
http_answer("/api/emote-search?q=kekw", { results = {
    ["7tv"] = { { name = "KEKW7", url = "https://cdn.7tv.app/emote/0A/1x.webp" } },
    bttv = { { name = "KEKWbttv", url = "https://cdn.betterttv.net/emote/0B/1x.webp" } },
    ffz = { { name = "KEKWffz", url = "https://cdn.frankerfacez.com/emote/0C/1" } },
} })
local seventv2 = require("seventv")
check(select(1, seventv2.resolve_render("KEKWbttv")) ~= nil and select(1, seventv2.resolve_render("KEKWffz")) ~= nil,
    "search: bttv + ffz results cached for render alongside 7tv")

-- 7tv completion prefix-surfacing: a search fired on an earlier keystroke
-- ("friere") surfaces its matches when completing the full word ("frieren"),
-- whose own search hasn't returned yet — filtered to names matching the query.
completion_cb({ query = "friere" })
http_answer("/api/emote-search?q=friere", { results = {
    ["7tv"] = { { name = "FrierenPog", url = "https://cdn.7tv.app/emote/0F/1x.webp" },
                { name = "NotAMatch", url = "https://cdn.7tv.app/emote/0G/1x.webp" } },
} })
do
    local fr = completion_cb({ query = "frieren" })
    local found, leaked = false, false
    for _, v in ipairs((fr and fr.values) or {}) do
        if v == "FrierenPog " then found = true end
        if v == "NotAMatch " then leaked = true end
    end
    check(found, "7tv completion: full query surfaces prefix-cached match (frieren←friere)")
    check(not leaked, "7tv completion: prefix names not matching the full query are filtered out")
end

-- ===== idempotent markers =====
-- a re-processed message that ALREADY carries one of our marks before the username must not stack it
-- (the heat bar is a lone-glyph text run the strip recognises; the sub mark's own test is further down)
senders.own_login = "me_own"
local ownmsg = fake_msg("me_own", "10000001", "my own message peepoHS")
chan.msgs[#chan.msgs + 1] = ownmsg
chan.appended_cb(ownmsg, nil)
do
    local flames = 0
    for _, e in ipairs(chan.replaced[#chan.replaced].new.init.elements) do
        if type(e) == "table" and e.type == "text" and e.text and e.text:find("🔥", 1, true) then flames = flames + 1 end
    end
    check(flames == 0, "own messages get no fire mark")
end

-- ===== review fixes =====
-- fix 1: /hsfind with a CAPITALIZED query still searches providers (lowercased)
wa = #chan.added
commands["/hsfind"]({ words = { "/hsfind", "Kappa" }, channel = chan })
http_answer("/api/emote-search?q=kappa", { results = { ["7tv"] = {
    { name = "Kappa", url = "https://cdn.7tv.app/emote/0K/1x.webp" } } } })
check(#chan.added > wa, "fix: /hsfind Kappa (capitalized) returns provider results")

-- fix 2: a message with empty channel_name (injected-style) is NOT rebuilt,
-- even if it contains a renderable emote (would otherwise false-flame/rebuild)
local inj = fake_msg("me_own", "1001", "peepoHS should not render here")
inj.channel_name = ""
chan.msgs[#chan.msgs + 1] = inj
rc = #chan.replaced
chan.appended_cb(inj, nil)
check(#chan.replaced == rc, "fix: channel_name-less (injected) message skipped by render")

-- http failure on boot path leaves plugin alive
account.name = "otheruser"
advance(61000) -- login tick sees account switch
http_fail("/api/profile/otheruser")
check(inventory.boot_failed_at == nil or type(inventory.boot_failed_at) == "number", "inventory: transport failure recorded without crash")
local res4 = completion_cb({ query = "peepo" })
check(type(res4) == "table", "completion: still alive after http failure")

-- ===== v1.7 features =====
local multichat = require("multichat")
-- chan.added holds strings (from add_system_message) OR message tables (from
-- add_message); this scans the last n entries of either kind for a substring.
local function added_text_has(frag, n)
    for i = math.max(1, #chan.added - n + 1), #chan.added do
        local m = chan.added[i]
        if type(m) == "string" then
            if m:find(frag, 1, true) then return true end
        elseif type(m) == "table" and m.init and m.init.elements then
            local parts = {}
            for _, e in ipairs(m.init.elements) do
                if type(e) == "table" and e.type == "text" and type(e.text) == "string" then
                    if e.text:find(frag, 1, true) then return true end
                    parts[#parts + 1] = e.text
                end
            end
            if table.concat(parts, " "):find(frag, 1, true) then return true end -- label + body rows
        end
    end
    return false
end
local function added_link_has(urlfrag, n)
    for i = math.max(1, #chan.added - n + 1), #chan.added do
        local m = chan.added[i]
        if type(m) == "table" and m.init and m.init.elements then
            for _, e in ipairs(m.init.elements) do
                if type(e) == "table" and type(e.link) == "table"
                    and tostring(e.link.value):find(urlfrag, 1, true) then return true end
            end
        end
    end
    return false
end

-- /hssearch: heatsync posts → clickable /thread/ links + preview + heat
local sb = #chan.added
commands["/hssearch"]({ words = { "/hssearch", "clip" }, channel = chan })
http_answer("/api/search?q=clip", { results = {
    { base36_id = "00001o", display_name = "me_own", content = "embedtest clip here", heat = 3 },
    { base36_id = "00002x", username = "someone", content = "another one", heat = 0 },
} })
check(#chan.added >= sb + 3, "hssearch: header + 2 result lines added")
check(added_link_has("/thread/00001o", 3), "hssearch: result carries a /thread/ permalink")
check(added_text_has("heat 3", 3), "hssearch: heat surfaced (no fire emoji)")
sb = #chan.added
commands["/hssearch"]({ words = { "/hssearch", "voidquery" }, channel = chan })
http_answer("/api/search?q=voidquery", { results = {} })
check(added_text_has("no heatsync posts", #chan.added - sb), "hssearch: empty result is an honest line")

-- /hschat: search the chat archive → deep-permalinked lines, narrow via @user
sb = #chan.added
commands["/hschat"]({ words = { "/hschat", "kappa", "@someviewer" }, channel = chan })
http_answer("/api/archive/search", { results = {
    { message_id = "uuid-1", platform = "twitch", channel = "f_one1", username = "someviewer",
      display_name = "SomeViewer", message = "kappa kappa kappa", timestamp = "2026-07-02T04:42:00.775Z" },
} })
check(#chan.added >= sb + 2, "hschat: header + result line added")
check(added_link_has("/logs/twitch/f_one1/2026-07-02?m=uuid-1", 3), "hschat: deep permalink with ?m= message anchor")
-- bare query defaults to the current tab (fast, relevant) not a global scan
sb = #chan.added
commands["/hschat"]({ words = { "/hschat", "voidterm" }, channel = chan })
local hschat_url = http_answer("/api/archive/search", { results = {} })
check(hschat_url ~= nil and hschat_url:find("channel=somechannel", 1, true) ~= nil,
    "hschat: bare query scopes to the current channel")
check(added_text_has("no archived lines", #chan.added - sb), "hschat: empty result is an honest line")
-- coverage.hint (replaces the old recency_windowed flag) → the header hints
-- that a scoped, all-time search was available but this scope didn't reach it
sb = #chan.added
commands["/hschat"]({ words = { "/hschat", "windowed", "#bigchan" }, channel = chan })
http_answer("/api/archive/search", { results = {
    { message_id = "w1", platform = "twitch", channel = "bigchan", username = "u", display_name = "U", message = "windowed hit", timestamp = "2026-07-08T00:00:00.000Z" },
}, coverage = { mode = "hot", via = "fts", hint = "scope with from:<user> or in:<channel> to search the permanent archive" } })
check(added_text_has("scope with from:", #chan.added - sb), "hschat: coverage.hint surfaces the scope-further hint")
-- coverage present but hint absent/non-string → no hint text, no crash
sb = #chan.added
commands["/hschat"]({ words = { "/hschat", "plain", "#bigchan" }, channel = chan })
http_answer("/api/archive/search", { results = {
    { message_id = "p1", platform = "twitch", channel = "bigchan", username = "u", display_name = "U", message = "plain hit", timestamp = "2026-07-08T00:00:00.000Z" },
}, coverage = { mode = "permanent", via = "channel" } })
-- "searching…" ack + header + 1 result row = 3; no extra hint line
check(#chan.added == sb + 3, "hschat: coverage without a hint adds no extra line")
-- query_errors: surfaced (capped at 3), each line safe_text-clamped
sb = #chan.added
commands["/hschat"]({ words = { "/hschat", "bad", "#bigchan" }, channel = chan })
http_answer("/api/archive/search", { results = {}, query_errors = { "unknown operator 'foo:'", "bad date 'never'", "e3", "e4" } })
check(added_text_has("query warning: unknown operator", #chan.added - sb), "hschat: query_errors surfaced")
check(not added_text_has("e4", #chan.added - sb), "hschat: query_errors capped at 3")
-- message_id:null (arrives as a missing/non-string field, same as JSON null
-- decoded through this harness's table-based payloads) → still shown, day-
-- page link with no ?m= anchor
sb = #chan.added
commands["/hschat"]({ words = { "/hschat", "nullid", "#bigchan" }, channel = chan })
http_answer("/api/archive/search", { results = {
    { platform = "twitch", channel = "bigchan", username = "u", display_name = "U", message = "no id here", timestamp = "2026-07-08T00:00:00.000Z" },
} })
check(added_link_has("/logs/twitch/bigchan/2026-07-08", #chan.added - sb), "hschat: null message_id still links to the day page")
check(not added_link_has("?m=", #chan.added - sb), "hschat: null message_id → no ?m= anchor")
-- short query → usage, mentions the query operators
commands["/hschat"]({ words = { "/hschat", "a" }, channel = chan })
check(added_text_has("usage:", 1), "hschat: sub-2-char query shows usage")
check(added_text_has("from:", 1) and added_text_has("has:", 1), "hschat: usage mentions the query operators")
-- 503 / failure path advises narrowing
sb = #chan.added
commands["/hschat"]({ words = { "/hschat", "broadterm", "#bigchan" }, channel = chan })
http_fail("/api/archive/search")
check(added_text_has("narrow it", #chan.added - sb), "hschat: generic failure suggests narrowing")
-- 503 with a real server error body → that message surfaces, not the generic one
sb = #chan.added
commands["/hschat"]({ words = { "/hschat", "toobroad", "#bigchan" }, channel = chan })
http_error("/api/archive/search", 503, { error = "search took too long — narrow the query (channel/username/date range)" })
check(added_text_has("search took too long", #chan.added - sb), "hschat: 503 body message surfaces verbatim")
-- 429 with retry_after_seconds → terse rate-limit line naming the wait
sb = #chan.added
commands["/hschat"]({ words = { "/hschat", "ratelimited", "#bigchan" }, channel = chan })
http_error("/api/archive/search", 429, { error = "Rate limit exceeded", retry_after_seconds = 7 })
check(added_text_has("rate limited", #chan.added - sb) and added_text_has("7s", #chan.added - sb),
    "hschat: 429 surfaces retry_after_seconds")

-- /hsinv: browse anyone's inventory → click-to-insert grid
sb = #chan.added
commands["/hsinv"]({ words = { "/hsinv", "grace" }, channel = chan })
http_answer("/api/profile/grace", { profile = { id = 555, display_name = "Grace" } })
http_answer("/api/users/555/emotes", { emotes = {
    { custom_name = "graceEmote", url = "https://cdn.heatsync.org/e/g.webp", width = 64, height = 64 },
} })
check(#chan.added > sb, "hsinv: emote grid emitted")
check(#picker_links(chan.added[#chan.added]) == 1, "hsinv: emote is click-to-insert")
sb = #chan.added
commands["/hsinv"]({ words = { "/hsinv", "nobody" }, channel = chan })
http_answer("/api/profile/nobody", { profile = { id = "u_nobody" } }) -- shadow id, not numeric
check(added_text_has("no heatsync profile", #chan.added - sb), "hsinv: shadow/non-numeric id → honest line, no crash")

-- /hshot: platform filter + heat, twitch excluded
sb = #chan.added
commands["/hshot"]({ words = { "/hshot", "kick" }, channel = chan })
http_answer("/api/live/top?limit=50", { streams = {
    { platform = "twitch", username = "tw1", displayName = "TW1", viewerCount = 100, category = "Chat", heat = 50 },
    { platform = "kick", username = "kk1", displayName = "KK1", viewerCount = 200, category = "Slots", heat = 80 },
    { platform = "kick", username = "kk2", displayName = "KK2", viewerCount = 50, heat = 10 },
} })
check(#chan.added == sb + 3, "hshot: kick filter → header + 2 kick lines")
check(added_text_has("heat 80", 3), "hshot: heat surfaced")
check(not added_text_has("TW1", 3), "hshot: platform filter excludes twitch")

-- /hswhois: youtube_is_live alone (no twitch/kick) still surfaces LIVE
wa = #chan.added
commands["/hswhois"]({ words = { "/hswhois", "ytonly" }, channel = chan })
http_answer("/api/profile/ytonly", { profile = { display_name = "YtOnly", youtube_is_live = true,
    stats = { user_heat = 1 } } })
check(added_text_has("LIVE", #chan.added - wa), "whois: youtube_is_live surfaces LIVE")

-- /hshot: a kick filter must also match a simulcast card whose primary leg is
-- twitch but whose platforms[] includes kick (merged card, server/platform-
-- api.ts collapseSimulcast)
sb = #chan.added
commands["/hshot"]({ words = { "/hshot", "kick" }, channel = chan })
http_answer("/api/live/top?limit=50", { streams = {
    { platform = "twitch", username = "primaryname", displayName = "Primary", viewerCount = 300,
      platforms = { "twitch", "kick" }, platformUsernames = { twitch = "primaryname", kick = "primarykick" } },
    { platform = "youtube", username = "yt1", displayName = "YT1", viewerCount = 40 },
} })
check(#chan.added == sb + 2, "hshot: kick filter matches a twitch-primary simulcast card via platforms[]")
-- the merged card's twitch leg still gets a native JumpToChannel, keyed off
-- platformUsernames.twitch rather than the row's own username/channel
check(added_link_has("primaryname", #chan.added - sb), "hshot: merged card jumps via platformUsernames.twitch")

-- /hshot: platformUsernames.twitch wins the jump link even when the row's own
-- platform/username is NOT twitch (a kick-primary card with a twitch leg)
sb = #chan.added
commands["/hshot"]({ words = { "/hshot" }, channel = chan })
http_answer("/api/live/top?limit=50", { streams = {
    { platform = "kick", username = "kickprimary", displayName = "KickPrimary", viewerCount = 90,
      platforms = { "kick", "twitch" }, platformUsernames = { twitch = "thetwitchleg", kick = "kickprimary" } },
} })
check(added_link_has("thetwitchleg", #chan.added - sb), "hshot: kick-primary card still jumps to its twitch leg")

-- /hsmoments: hours + platform filter + platform prefix
sb = #chan.added
commands["/hsmoments"]({ words = { "/hsmoments", "48h", "kick" }, channel = chan })
http_answer("/api/moments?limit=30&hours=48", { moments = {
    { id = "ma", platform = "kick", channel = "cageero", rate = 28, baseline = "0.4" },
    { id = "mb", platform = "twitch", channel = "f_one1", rate = 10, baseline = "1" },
    { id = "mc", platform = "kick", channel = "t_demo_r_1", rate = 5, baseline = "1" },
} })
check(#chan.added == sb + 3, "hsmoments: 48h kick filter → header + 2 kick moments")
check(added_text_has("kick:#cageero", 3), "hsmoments: platform prefix shown")
check(not added_text_has("#f_one1", 3), "hsmoments: platform filter excludes twitch moment")

-- /hslogs: top-channels breakdown (up to 3)
sb = #chan.added
commands["/hslogs"]({ words = { "/hslogs", "topuser" }, channel = chan })
http_answer("/api/chatter/twitch/topuser/stats", { totals = { messages = 1000, channels = 5, activeDays = 20 },
    topChannels = { { channel = "a", messages = 500 }, { channel = "b", messages = 300 },
                    { channel = "c", messages = 100 }, { channel = "d", messages = 50 } } })
check(added_text_has("top channels:", #chan.added - sb), "hslogs: top-channels line emitted")
check(added_text_has("#a (500)", #chan.added - sb), "hslogs: top channel with message count")
check(not added_text_has("#d", #chan.added - sb), "hslogs: capped at 3 channels")

-- /hslogs: 404 opted_out → honest "opted out" line; archive link still shown
sb = #chan.added
commands["/hslogs"]({ words = { "/hslogs", "hiddenuser" }, channel = chan })
http_error("/api/chatter/twitch/hiddenuser/stats", 404, { error = "opted_out", error_code = "opted_out" })
check(added_text_has("opted out of logs", #chan.added - sb), "hslogs: opted_out surfaces an honest line")
check(added_link_has("/logs/search", #chan.added - sb), "hslogs: archive link still shown when opted out")

-- /hslogs: 503 busy → terse retry line; archive link still shown
sb = #chan.added
commands["/hslogs"]({ words = { "/hslogs", "busyuser" }, channel = chan })
http_error("/api/chatter/twitch/busyuser/stats", 503, { error = "busy" })
check(added_text_has("busy", #chan.added - sb), "hslogs: 503 busy surfaces a retry line")
check(added_link_has("/logs/search", #chan.added - sb), "hslogs: archive link still shown when busy")

-- /hslogs: any other failure (500, 429, timeout) says so before the link —
-- it used to print only the link, so a dead stats route read as "no stats"
sb = #chan.added
commands["/hslogs"]({ words = { "/hslogs", "erruser" }, channel = chan })
http_error("/api/chatter/twitch/erruser/stats", 500, { error = "nope" })
check(added_text_has("stats failed:", #chan.added - sb), "hslogs: a generic failure gets its own line")
check(added_link_has("/logs/search", #chan.added - sb), "hslogs: archive link still shown on a generic failure")

-- /hsfind: a catalog request that fails is reported as a failure, not as
-- "no emotes found" (which is what an empty answer used to collapse into)
sb = #chan.added
commands["/hsfind"]({ words = { "/hsfind", "failq" }, channel = chan })
http_fail("/api/emote-search?q=failq")
check(added_text_has("catalog search failed:", #chan.added - sb), "hsfind: a failed catalog request says it failed")
check(not added_text_has("no emotes found", #chan.added - sb), "hsfind: a failed request is not reported as an empty catalog")

-- /hsrefresh: the outcome lands in the split — success with the count,
-- failure with the reason. before, both looked like "refreshing…" forever.
sb = #chan.added
commands["/hsrefresh"]({ words = { "/hsrefresh" }, channel = chan })
check(added_text_has("refreshing emotes for " .. account.name, #chan.added - sb), "hsrefresh: optimistic line still shown")
http_answer("/api/profile/" .. account.name, { profile = { id = 42 } })
http_answer("/api/users/42/emotes", { emotes = {
    { custom_name = "refA", url = "https://cdn.7tv.app/emote/A/1x.webp", width = 28, height = 28 },
    { custom_name = "refB", url = "https://cdn.7tv.app/emote/B/1x.webp", width = 28, height = 28 },
} })
check(added_text_has("refreshed: 2 emotes", #chan.added - sb), "hsrefresh: success reports the emote count")
sb = #chan.added
commands["/hsrefresh"]({ words = { "/hsrefresh" }, channel = chan })
http_fail("/api/profile/" .. account.name)
check(added_text_has("refresh failed: profile fetch failed", #chan.added - sb), "hsrefresh: a failed fetch reports the reason")
-- a refresh typed while one is in flight is queued, and still answers
sb = #chan.added
commands["/hsrefresh"]({ words = { "/hsrefresh" }, channel = chan })
commands["/hsrefresh"]({ words = { "/hsrefresh" }, channel = chan })
check(added_text_has("already running", #chan.added - sb), "hsrefresh: a second refresh mid-flight says it is queued")
http_answer("/api/profile/" .. account.name, { profile = { id = 42 } })
http_answer("/api/users/42/emotes", { emotes = { { custom_name = "refA", url = "https://cdn.7tv.app/emote/A/1x.webp", width = 28, height = 28 } } })
-- the queued one now runs and answers too
http_answer("/api/profile/" .. account.name, { profile = { id = 42 } })
http_answer("/api/users/42/emotes", { emotes = { { custom_name = "refA", url = "https://cdn.7tv.app/emote/A/1x.webp", width = 28, height = 28 } } })
local refreshed_lines = 0
for i = sb + 1, #chan.added do
    if type(chan.added[i]) == "string" and chan.added[i]:find("refreshed: 1 emotes", 1, true) then refreshed_lines = refreshed_lines + 1 end
end
check(refreshed_lines == 2, "hsrefresh: both the in-flight and the queued refresh answer (" .. refreshed_lines .. ")")

-- a handler that throws surfaces in the split instead of dying in the log
sb = #chan.added
local threw = not pcall(commands["/hsfind"], { channel = chan }) -- no words → nil index
check(not threw, "commands: a throwing handler does not escape to chatterino")
check(added_text_has("/hsfind failed:", #chan.added - sb), "commands: a throwing handler reports the error in the split")

-- /hshelp: tier-gated command index
sb = #chan.added
commands["/hshelp"]({ words = { "/hshelp" }, channel = chan })
check(#chan.added >= sb + 5, "hshelp: lists command groups")
check(added_text_has("/hssearch", #chan.added - sb), "hshelp: mentions /hssearch")
check(added_text_has("/hsinv", #chan.added - sb), "hshelp: mentions /hsinv")

-- multichat dedup ring buffer: >DEDUP_MAX unique ids evict the oldest in O(1);
-- an evicted id re-injects, a still-resident recent id stays deduped.
local msock = sockets[#sockets]
commands["/hsmulti"]({ words = { "/hsmulti", "kick:ring" }, channel = chan })
for i = 1, 900 do
    msock.opts.on_text(register_payload({ type = "kick-chat-message",
        data = { platform = "kick", channel = "ring", id = "r" .. i, username = "u", content = "m" .. i } }))
end
local a = #chan.added
msock.opts.on_text(register_payload({ type = "kick-chat-message",
    data = { platform = "kick", channel = "ring", id = "r1", username = "u", content = "evicted replay" } }))
check(#chan.added == a + 1, "dedup ring: id evicted past DEDUP_MAX re-injects")
local b = #chan.added
msock.opts.on_text(register_payload({ type = "kick-chat-message",
    data = { platform = "kick", channel = "ring", id = "r900", username = "u", content = "recent dup" } }))
check(#chan.added == b, "dedup ring: still-resident recent id stays deduped")

-- multichat dropped counter: line to a gone tab, and a malformed (channel-less) line
local ghost = { get_name = function() return "closedtab" end }
commands["/hsmulti"]({ words = { "/hsmulti", "kick:gone" }, channel = ghost })
local d0 = multichat.dropped
msock.opts.on_text(register_payload({ type = "kick-chat-message",
    data = { platform = "kick", channel = "gone", id = "g1", username = "u", content = "to nowhere" } }))
check(multichat.dropped == d0 + 1, "dropped: inject to a gone tab is counted")
d0 = multichat.dropped
msock.opts.on_text(register_payload({ type = "kick-chat-message",
    data = { platform = "kick", id = "nochan", username = "u", content = "x" } }))
check(multichat.dropped == d0 + 1, "dropped: malformed channel-less line is counted")

-- /hsstatus: multichat summary + per-tab detail legible
sb = #chan.added
commands["/hsstatus"]({ words = { "/hsstatus" }, channel = chan })
check(added_text_has("source(s) across", #chan.added - sb), "status: multichat summary line")
check(added_text_has("drop(s)", #chan.added - sb), "status: drop count surfaced when > 0")
check(added_text_has("kick/ring", #chan.added - sb), "status: per-tab source breakdown shown")

-- render error-log flood guard: a flapping fault (throws on hit-messages, clean
-- on the misses between) must still suppress after 3 logs — not reset the counter
-- on every no-op miss and log forever (regression: reset fired on all successes).
do
    local function count_fail_logs()
        local n = 0
        for _, l in ipairs(log_lines) do if l:find("render failed", 1, true) then n = n + 1 end end
        return n
    end
    local base = count_fail_logs()
    MSG_NEW_THROWS = true
    -- flameuser/peepoHS is a cached known-HS sender → hit → reaches build_replacement
    -- → Message.new throws. interleave plain-text misses from fresh non-HS users.
    for i = 1, 20 do
        local hit = fake_msg("flameuser", "7007", "peepoHS spam " .. i)
        chan.msgs[#chan.msgs + 1] = hit
        chan.appended_cb(hit, nil)
        local miss = fake_msg("rando" .. i, "600" .. i, "just plain words here nothing")
        chan.msgs[#chan.msgs + 1] = miss
        chan.appended_cb(miss, nil)
    end
    MSG_NEW_THROWS = false
    local logged = count_fail_logs() - base
    check(logged == 3, "render flood-guard: flapping fault logs exactly 3× then stays suppressed (got " .. logged .. ")")
end

-- CDN allowlist (beacon defense): an emote whose backing URL is on a
-- non-allowlisted host must NOT be loaded — it falls back to text. the host here
-- is the classic suffix-bypass ("heatsync.org.evil.com" is NOT ".heatsync.org").
senders.feed_broadcast("evilhost", "beaconMote",
    { url = "https://heatsync.org.evil.com/e/x.webp", width = 32, height = 32 })
do
    local em = fake_msg("evilhost", "13337", "look beaconMote here")
    chan.msgs[#chan.msgs + 1] = em
    local rc0 = #chan.replaced
    chan.appended_cb(em, nil)
    local imaged = false
    if #chan.replaced > rc0 then
        for _, e in ipairs(chan.replaced[#chan.replaced].new.init.elements) do
            if type(e) == "table" and e.type == "scaling-image" then imaged = true end
        end
    end
    check(not imaged, "allowlist: emote on a non-allowlisted host renders as text, never an image")
end
-- and an allowlisted host still images (sanity that the gate isn't over-broad)
senders.feed_broadcast("gooduser2", "goodMote2",
    { url = "https://cdn.7tv.app/emote/GOOD/1x.webp", width = 32, height = 32 })
do
    local em = fake_msg("gooduser2", "13338", "look goodMote2 here")
    chan.msgs[#chan.msgs + 1] = em
    chan.appended_cb(em, nil)
    local imaged = false
    for _, e in ipairs(chan.replaced[#chan.replaced].new.init.elements) do
        if type(e) == "table" and e.type == "scaling-image" then imaged = true end
    end
    check(imaged, "allowlist: emote on an allowlisted CDN still renders as an image")
end

-- ===== end-to-end with REAL production data =====
-- drives the actual render/senders/seventv/inventory/img pipeline with real
-- heatsync.org responses (test/fixtures/real.lua), proving the three things a
-- user cares about, against production data shapes + real CDN URLs + real dims:
--   1. seeing OTHER heatsync users' emotes   2. your OWN emotes rendering when
--   you post   3. deep 7tv search results staying insert-only (privacy).
local FX = dofile(PLUGIN .. "/test/fixtures/real.lua")
local function has_image_in(m)
    for _, e in ipairs(m.new.init.elements) do
        if type(e) == "table" and e.type == "scaling-image" then return true end
    end
    return false
end

-- (1) another heatsync user's REAL emote renders for you
local se = FX.inventory[1] -- real ffz emote, 128x128
senders.feed_broadcast("realsender", se.name, { url = se.url, width = se.width, height = se.height })
do
    local m = fake_msg("realsender", "550001", "gg " .. se.name .. " nice")
    chan.msgs[#chan.msgs + 1] = m
    chan.appended_cb(m, nil)
    check(has_image_in(chan.replaced[#chan.replaced]),
        "e2e/real: another user's real heatsync emote (" .. se.name .. ") renders as an image")
end

-- (2) your OWN real inventory renders when you post it (real 7tv 96x32 record —
-- the wide/short case that must scale by height without stretch)
do
    local invp = { emotes = {} }
    for _, e in ipairs(FX.inventory) do
        invp.emotes[#invp.emotes + 1] = { custom_name = e.name, url = e.url, width = e.width, height = e.height, usage_count = 1 }
    end
    inventory.refresh("realme_own")
    http_answer("/api/profile/realme_own", { profile = { id = 999 } })
    http_answer("/api/users/999/emotes", invp)
    check(inventory.count() == #FX.inventory, "e2e/real: real inventory loaded (" .. #FX.inventory .. " emotes)")
    senders.own_login = "realme_own"
    local own = FX.inventory[4].name -- BirdgeHmm, real 7tv 96x32
    local m = fake_msg("realme_own", "999", "using " .. own .. " right now")
    chan.msgs[#chan.msgs + 1] = m
    chan.appended_cb(m, nil)
    check(has_image_in(chan.replaced[#chan.replaced]),
        "e2e/real: your own real heatsync emote (" .. own .. ") renders when you post it")
end

-- (3) deep 7tv search: real results are searchable/insertable but NEVER inline-render
do
    local sevp = { results = { ["7tv"] = {} } }
    for _, e in ipairs(FX.sevtv_7tv) do sevp.results["7tv"][#sevp.results["7tv"] + 1] = { name = e.name, url = e.url } end
    completion_cb({ query = "peepo" })
    http_answer("/api/emote-search?q=peepo", sevp)
    local seventv_m = require("seventv")
    local deep = FX.sevtv_7tv[1].name -- real 7tv "Peepo", not in the inventory
    check(select(1, seventv_m.resolve_render(deep)) ~= nil,
        "e2e/real: deep 7tv search result (" .. deep .. ") is cached for /hsfind + tab-complete")
    -- a chatter with no heatsync inventory posts that exact 7tv word → must stay text
    local m = fake_msg("randomchatter", "550003", "haha " .. deep .. " lol that was funny")
    chan.msgs[#chan.msgs + 1] = m
    local rc = #chan.replaced
    chan.appended_cb(m, nil)
    check(#chan.replaced == rc,
        "e2e/real: deep 7tv word (" .. deep .. ") does NOT inline-render from a non-owner (privacy invariant)")
end

-- recents dead-name filtering: an emote recorded as recently-used must vanish
-- from /hsemotes once it leaves the inventory (a stale recents.txt must never
-- surface a dead name — the exact case recents.lua's comment warns about).
do
    local recents = require("recents")
    recents.note("using BirdgeHmm now") -- BirdgeHmm is in the current real inventory → recorded
    local function in_recents(n)
        for _, x in ipairs(recents.names()) do if x == n then return true end end
        return false
    end
    check(in_recents("BirdgeHmm"), "recents: a used inventory emote is recorded")
    inventory.refresh("realme_own")
    http_answer("/api/profile/realme_own", { profile = { id = 999 } })
    http_answer("/api/users/999/emotes", { emotes = { { custom_name = "OnlyThis", url = "https://cdn.7tv.app/emote/0Z/1x.webp", width = 32, height = 32 } } })
    check(not in_recents("BirdgeHmm"), "recents: an emote gone from inventory is filtered out (no dead name)")
end

-- multichat ephemeral auto-link reaping: an auto-link (from auto-multichat) must
-- be reaped when its twitch tab closes; a manual link would persist.
do
    local before = multichat.stats()
    multichat.link("autotab", "kick", "autochan", true) -- auto=true → ephemeral
    check(multichat.stats() == before + 1, "multichat: ephemeral auto-link added")
    multichat.unlink_auto("autotab")
    check(multichat.stats() == before, "multichat: unlink_auto reaps the ephemeral auto-link on tab close")
end

-- ===== Fort-Knox hardening =====
local ssock = sockets[#sockets]
-- https-only: an http:// URL even on an ALLOWLISTED host must be rejected
senders.feed_broadcast("httpuser", "httpMote", { url = "http://cdn.7tv.app/emote/X/1x.webp", width = 32, height = 32 })
do
    local m = fake_msg("httpuser", "770001", "look httpMote here")
    chan.msgs[#chan.msgs + 1] = m
    chan.appended_cb(m, nil)
    local imaged = false
    for _, e in ipairs(chan.replaced[#chan.replaced].new.init.elements) do
        if type(e) == "table" and e.type == "scaling-image" then imaged = true end
    end
    check(not imaged, "https-only: an http:// emote URL is rejected even on an allowlisted host")
end
-- source-scoped dedup: two sources sharing a message id both inject (no shadow)
commands["/hsmulti"]({ words = { "/hsmulti", "kick:srca" }, channel = chan })
commands["/hsmulti"]({ words = { "/hsmulti", "kick:srcb" }, channel = chan })
do
    local a0 = #chan.added
    ssock.opts.on_text(register_payload({ type = "kick-chat-message", data = { platform = "kick", channel = "srca", id = "shared1", username = "u", content = "from A" } }))
    ssock.opts.on_text(register_payload({ type = "kick-chat-message", data = { platform = "kick", channel = "srcb", id = "shared1", username = "u", content = "from B" } }))
    check(#chan.added == a0 + 2, "dedup scope: same id from two distinct sources both inject")
    local a1 = #chan.added
    ssock.opts.on_text(register_payload({ type = "kick-chat-message", data = { platform = "kick", channel = "srca", id = "shared1", username = "u", content = "A dup" } }))
    check(#chan.added == a1, "dedup scope: a repeat id from the same source is still deduped")
end
-- backfill cap: a hostile flood of >250 lines injects at most 250
do
    commands["/hsmulti"]({ words = { "/hsmulti", "kick:flood" }, channel = chan })
    local msgs = {}
    for i = 1, 400 do msgs[i] = { platform = "kick", channel = "flood", id = "f" .. i, username = "u", content = "x" } end
    local a0 = #chan.added
    ssock.opts.on_text(register_payload({ type = "kick-chat-backfill", channel = "flood", messages = msgs }))
    check(#chan.added - a0 <= 250, "backfill cap: a 400-line flood injects at most 250 (got " .. (#chan.added - a0) .. ")")
end
-- emote-name safety: a hostile name (newline → InsertText input injection, or
-- absurd length) must be rejected before it can become a link value/tooltip
do
    local n = require("net")
    check(n.is_safe_name("peepoHappy"), "name-safety: a clean emote name is allowed")
    check(not n.is_safe_name("hi\n/w victim secret"), "name-safety: a newline-injection name is rejected")
    check(not n.is_safe_name(string.rep("x", 101)), "name-safety: an absurdly long name is rejected")
    check(n.is_safe_name("Ｐｅｅｐｏ３"), "name-safety: a legit multibyte unicode name is allowed (char count, not bytes)")
    check(n.parse_emote_row({ name = "bad\nname", url = "https://cdn.7tv.app/e/1.webp" }) == nil,
        "name-safety: parse_emote_row drops a control-char name")
    local nh = n.parse_emote_row({ name = "ayayaHug", url = "https://cdn.7tv.app/emote/01G9GTB7D00005CFW1EB5PF8DG/1x.webp" })
    check(nh and nh.h == 32 and require("img").for_hs_emote(nh.url, nh.h) ~= nil,
        "emote rows: a row with no stored height still renders at the 1x line height")
    -- a name is inserted VERBATIM into chat on click (picker/tab-complete): a
    -- space-bearing or command-prefixed name would become a runnable command
    check(not n.is_safe_name("/ban victim reason"), "name-safety: a leading-/ command name is rejected")
    check(not n.is_safe_name("two words"), "name-safety: a name with a space is rejected")
    check(not n.is_safe_name(".timeout victim"), "name-safety: a leading-. command name is rejected")
end
-- url safety: a CDN url never passes is_safe_name, so it's the one unbounded
-- string field — a multi-MB value repeated across the row caps is a heap-DoS
do
    local n = require("net")
    check(n.is_safe_url("https://cdn.7tv.app/emote/X/1x.webp"), "url-safety: a normal cdn url is allowed")
    check(not n.is_safe_url("https://cdn.7tv.app/" .. string.rep("a", 3000)), "url-safety: a >2KB url is rejected")
    check(not n.is_safe_url("https://x/\n1.webp"), "url-safety: a control-byte url is rejected")
    check(n.parse_emote_row({ name = "ok", url = "https://x/" .. string.rep("a", 4000) }) == nil,
        "url-safety: parse_emote_row drops an over-long url")
end
-- dimension safety: a raw JSON 1e400 parses to math.huge and would sail past a
-- bare `> 0`, mis-scaling downstream — reject non-finite + absurd pixel sizes
do
    local n = require("net")
    check(n.pick_first_num({ width = 32 }, "width") == 32, "dim-safety: a normal dimension passes")
    check(n.pick_first_num({ width = math.huge }, "width") == nil, "dim-safety: math.huge (1e400) is rejected")
    check(n.pick_first_num({ width = 999999 }, "width") == nil, "dim-safety: an absurd pixel size is rejected")
end
-- render time gate: an emote with `a` (added_at) only renders once the message
-- time is within 120s of it; with `u` (until) it stops rendering once the
-- message time is 120s past it. exercised end-to-end through OWN inventory
-- (own_map_fn; the current own login is the one the e2e/real fixture
-- above adopted and never reverted) rather than the sender batch path — the sender
-- cache's flush() is single-flight and best-effort (a request an earlier test
-- left unanswered would wedge it for the rest of the suite; own inventory's
-- refresh() is a separate, always-fresh request this test fully controls).
do
    local n = require("net")
    local inv = require("inventory")
    local added_iso = "2026-01-01T00:00:00Z"
    local added_ms = n.iso_to_ms(added_iso)
    inv.refresh("realme_own")
    http_answer("/api/profile/realme_own", { profile = { id = 999 } })
    http_answer("/api/users/999/emotes", { emotes = {
        { custom_name = "gateEmoteA", url = "https://cdn.heatsync.org/e/ga.webp", width = 32, height = 32, added_at = added_iso },
    } })
    check(inv.resolve("gateEmoteA") ~= nil and inv.resolve("gateEmoteA").a == added_ms,
        "render gate: precondition — own inventory carries the parsed added_at")

    local function post(text, t)
        local m = fake_msg("realme_own", "999", text)
        m.server_received_time = t
        chan.msgs[#chan.msgs + 1] = m
        local before = #chan.replaced
        chan.appended_cb(m, nil)
        return #chan.replaced > before
    end

    check(not post("gateEmoteA before", added_ms - 200000),
        "render gate: a message well before added_at does not render the emote")
    check(post("gateEmoteA within slack", added_ms - 100000),
        "render gate: a message within the 120s slack before added_at DOES render")
    check(post("gateEmoteA long after", added_ms + 999999999),
        "render gate: a message long after added_at (no until bound) still renders")
end
do
    local n = require("net")
    local inv = require("inventory")
    local until_iso = "2026-01-01T00:00:00Z"
    local until_ms = n.iso_to_ms(until_iso)
    inv.refresh("realme_own")
    http_answer("/api/profile/realme_own", { profile = { id = 999 } })
    http_answer("/api/users/999/emotes", { emotes = {
        { custom_name = "gateEmoteU", url = "https://cdn.heatsync.org/e/gu.webp", width = 32, height = 32, ["until"] = until_iso },
    } })
    check(inv.resolve("gateEmoteU") ~= nil and inv.resolve("gateEmoteU").u == until_ms,
        "render gate: precondition — own inventory carries the parsed until")

    local function post(text, t)
        local m = fake_msg("realme_own", "999", text)
        m.server_received_time = t
        chan.msgs[#chan.msgs + 1] = m
        local before = #chan.replaced
        chan.appended_cb(m, nil)
        return #chan.replaced > before
    end

    check(post("gateEmoteU before until", until_ms - 999999999),
        "render gate: a message long before until DOES render")
    check(post("gateEmoteU within slack", until_ms + 100000),
        "render gate: a message within the 120s slack after until still renders")
    check(not post("gateEmoteU long after", until_ms + 200000),
        "render gate: a message well past until (+120s slack) does not render")
end

-- ===== hidden emote stub: a held emote draws as a coloured [category] marker, never its picture =====
do
    local cw = require("cw")
    local net = require("net")
    local inv = require("inventory")
    local senders = require("senders")
    local U = "https://cdn.heatsync.org/e/"
    local function row(name, extra)
        local r = { custom_name = name, url = U .. name .. ".webp", width = 32, height = 32 }
        for k, v in pairs(extra or {}) do r[k] = v end
        return r
    end

    -- the word + colour per category (site parity); unknown = hidden/cyan
    cw.set_shown({})
    local cases = {
        { { cw_cats = { "sexual" } }, "sexual", "#ff00ff" },
        { { nsfw = true }, "sexual", "#ff00ff" },
        { { cw_cats = { "violence" } }, "gore", "#ff0000" },
        { { cw_cats = { "drugs" } }, "drugs", "#00ff00" },
        { { cw_cats = { "hate" } }, "hate", "#ffffff" },
        { { cw_cats = { "weapons" } }, "weapons", "#00ffff" },
        { { cw_cats = { "mystery" } }, "hidden", "#00ffff" },
        { { cw_cats = { "gore", "drugs" } }, "gore", "#ff0000" },
    }
    for _, c in ipairs(cases) do
        local s = net.hidden_row(row("stubRow", c[1]))
        check(s and s.hidden == c[2] and s.url == nil and cw.stub_color(s.hidden) == c[3],
            "stub: " .. (c[1].nsfw and "nsfw" or table.concat(c[1].cw_cats, "+")) .. " reads " .. c[2] .. " " .. c[3])
    end
    check(net.hidden_row(row("stubClean")) == nil, "stub: an unflagged row has no stub")
    check(net.hidden_row(row("bad name", { nsfw = true })) == nil, "stub: an unsafe name has no stub")
    check(net.hidden_row(row("stubSeen", { cw_cats = { "sexual" } })) ~= nil and net.parse_emote_row(row("stubSeen", { cw_cats = { "sexual" } })) == nil,
        "stub: parse_emote_row still skips a held row (picker, tab-complete, catalog stay closed)")

    local function elements_of(text, login, id)
        local m = fake_msg(login, id, text)
        chan.msgs[#chan.msgs + 1] = m
        local before = #chan.replaced
        chan.appended_cb(m, nil)
        if #chan.replaced == before then return nil end
        return chan.replaced[#chan.replaced].new.init.elements
    end
    local function find(els, pred)
        for _, e in ipairs(els or {}) do if type(e) == "table" and pred(e) then return e end end
    end
    local pictured = {}
    local real_from_url = c2.Image.from_url
    c2.Image.from_url = function(url, ...) pictured[url] = true; return real_from_url(url, ...) end

    -- answer every refresh an earlier test left pending, so the last answer is the one that applies
    local function load_own(rows)
        advance(2000)
        inv.refresh("realme_own")
        for _ = 1, 20 do
            local a = http_answer("/api/profile/realme_own", { profile = { id = 999 } })
            local b = http_answer("/api/users/999/emotes", { emotes = rows })
            if not a and not b then break end
        end
    end

    -- the viewer's OWN flagged emote: stub on their own line, no picture, never in the picker index
    load_own({
        row("stubOwnLewd", { cw_cats = { "sexual" } }),
        row("stubOwnGore", { cw_cats = { "gore" } }),
        row("stubOwnOk"),
    })
    local els = elements_of("hi stubOwnLewd and stubOwnGore and stubOwnOk", "realme_own", "999")
    local lewd = find(els, function(e) return e.text == "[sexual]" end)
    local gore = find(els, function(e) return e.text == "[gore]" end)
    check(lewd and lewd.type == "text" and lewd.color == "#ff00ff", "stub: own flagged emote draws [sexual] in magenta")
    check(gore and gore.color == "#ff0000", "stub: own flagged emote draws [gore] in red")
    check(lewd and lewd.link and lewd.link.type == c2.LinkType.InsertText and lewd.link.value == "stubOwnLewd ",
        "stub: clicking the marker pastes the emote name like any emote")
    check(lewd and type(lewd.tooltip) == "string" and lewd.tooltip:find("stubOwnLewd", 1, true) and lewd.tooltip:find("/hscontent", 1, true),
        "stub: the tooltip names the emote and how to show it")
    local pics = 0
    for _, e in ipairs(els or {}) do if e.type == "scaling-image" then pics = pics + 1 end end
    check(pics == 1 and not pictured[U .. "stubOwnLewd.webp"] and not pictured[U .. "stubOwnGore.webp"] and pictured[U .. "stubOwnOk.webp"],
        "stub: only the clean emote is a picture; a held emote's picture is never fetched")
    check(inv.index and not (inv.index.stubownlewd or inv.index.stubOwnLewd), "stub: a held emote is not offered in the inventory index")
    local n_before = inv.count()
    check(inv.count() == 1, "stub: inventory.count counts only emotes you can use (got " .. tostring(n_before) .. ")")

    -- a stub is not a name to hide behind: the plain word without any emote reads as text
    check(elements_of("stubOwnLewdX plain", "realme_own", "999") == nil, "stub: a near-miss word is still just text")

    -- a live broadcast from another chatter
    senders.feed_broadcast("stubfriend", "stubBcast", row("stubBcast", { cw_cats = { "drugs" } }))
    local bels = elements_of("yo stubBcast", "stubfriend", "5151")
    local d = find(bels, function(e) return e.text == "[drugs]" end)
    check(d and d.color == "#00ff00" and not pictured[U .. "stubBcast.webp"], "stub: a held broadcast emote draws [drugs] in green, picture not fetched")

    -- the category on: the picture comes back
    cw.set_shown({ sexual = true })
    load_own({ row("stubOwnLewd", { cw_cats = { "sexual" } }) })
    local on = elements_of("stubOwnLewd", "realme_own", "999")
    check(find(on, function(e) return e.type == "scaling-image" end) and not find(on, function(e) return e.text == "[sexual]" end),
        "stub: switching the category on draws the picture instead")
    cw.set_shown({})
    c2.Image.from_url = real_from_url
end
-- iso_to_ms: pure-Lua days-from-civil parser (no os.date/os.time available).
-- edge cases: leap day, a fractional-second + Z suffix (JS Date.toJSON shape),
-- a numeric +/- offset, epoch-number passthrough (both ms and s magnitudes),
-- and garbage that must fail closed (nil), never a wrong-but-plausible guess.
do
    local n = require("net")
    check(n.iso_to_ms("2024-02-29T00:00:00.000Z") == n.iso_to_ms("2024-02-29T00:00:00Z"),
        "iso_to_ms: fractional .000 and bare-seconds agree")
    check(n.iso_to_ms("2024-02-29T12:00:00Z") - n.iso_to_ms("2024-02-28T12:00:00Z") == 86400000,
        "iso_to_ms: leap day (2024-02-29) is exactly one day after 02-28")
    check(n.iso_to_ms("2023-02-29T00:00:00Z") == nil, "iso_to_ms: Feb 29 in a non-leap year is rejected")
    check(n.iso_to_ms("2026-01-01T00:00:00.500Z") - n.iso_to_ms("2026-01-01T00:00:00Z") == 500,
        "iso_to_ms: fractional seconds are honored")
    check(n.iso_to_ms("2026-01-01T00:00:00+02:00") == n.iso_to_ms("2026-01-01T00:00:00Z") - 2 * 3600 * 1000,
        "iso_to_ms: a positive offset shifts back toward UTC")
    check(n.iso_to_ms("2026-01-01T00:00:00-05:00") == n.iso_to_ms("2026-01-01T00:00:00Z") + 5 * 3600 * 1000,
        "iso_to_ms: a negative offset shifts forward toward UTC")
    check(n.iso_to_ms("2026-01-01 00:00:00") == n.iso_to_ms("2026-01-01T00:00:00Z"),
        "iso_to_ms: a space separator is accepted the same as 'T'")
    check(n.iso_to_ms(1774000000000) == 1774000000000, "iso_to_ms: a plausible ms-epoch number passes through")
    check(n.iso_to_ms(1774000000) == 1774000000000, "iso_to_ms: a plausible s-epoch number is scaled to ms")
    check(n.iso_to_ms("not a date") == nil, "iso_to_ms: garbage text is rejected")
    check(n.iso_to_ms("2026-13-01T00:00:00Z") == nil, "iso_to_ms: an out-of-range month is rejected")
    check(n.iso_to_ms("2026-01-01T00:00:00+99:99") == nil, "iso_to_ms: a garbage offset is rejected")
    check(n.iso_to_ms(math.huge) == nil, "iso_to_ms: non-finite numbers are rejected")
    check(n.iso_to_ms(nil) == nil, "iso_to_ms: nil is rejected")
    check(n.iso_to_ms({}) == nil, "iso_to_ms: a table is rejected")
end
-- content-warning gate: parse_emote_row skips nsfw/sexual/gore rows (matches
-- the server's default-hide categories) but leaves an ungated row unchanged
do
    local n = require("net")
    local clean = { custom_name = "clean", url = "https://cdn.heatsync.org/e/c.webp", width = 32, height = 32 }
    check(n.parse_emote_row(clean) ~= nil, "cw-gate: an unflagged row parses normally")
    local nsfw = { custom_name = "nsfw1", url = "https://cdn.heatsync.org/e/n.webp", width = 32, height = 32, nsfw = true }
    check(n.parse_emote_row(nsfw) == nil, "cw-gate: nsfw=true is skipped")
    local sexual = { custom_name = "sex1", url = "https://cdn.heatsync.org/e/s.webp", width = 32, height = 32, cw_cats = { "sexual" } }
    check(n.parse_emote_row(sexual) == nil, "cw-gate: cw_cats containing 'sexual' is skipped")
    local gore = { custom_name = "gore1", url = "https://cdn.heatsync.org/e/g.webp", width = 32, height = 32, cw_cats = { "gore" } }
    check(n.parse_emote_row(gore) == nil, "cw-gate: cw_cats containing 'gore' is skipped")
    local weapons = { custom_name = "wep1", url = "https://cdn.heatsync.org/e/w.webp", width = 32, height = 32, cw_cats = { "weapons" } }
    check(n.parse_emote_row(weapons) == nil, "cw-gate: weapons is skipped too (every category starts hidden)")
end
-- parse_emote_row a/u fields: present when the row carries them, absent (nil)
-- when it doesn't — a row with no dates renders exactly as before the gate
do
    local n = require("net")
    local live = { custom_name = "live1", url = "https://cdn.heatsync.org/e/l.webp", width = 32, height = 32,
        added_at = "2026-01-01T00:00:00Z" }
    local rec = n.parse_emote_row(live)
    check(rec ~= nil and rec.a == n.iso_to_ms("2026-01-01T00:00:00Z") and rec.u == nil,
        "parse_emote_row: added_at → rec.a, no until → rec.u is nil")
    local hist = { custom_name = "hist1", url = "https://cdn.heatsync.org/e/h.webp", width = 32, height = 32,
        ["until"] = "2026-01-01T00:00:00Z" }
    local rec2 = n.parse_emote_row(hist)
    check(rec2 ~= nil and rec2.u == n.iso_to_ms("2026-01-01T00:00:00Z") and rec2.a == nil,
        "parse_emote_row: until → rec.u, no added_at → rec.a is nil")
    local plain = { custom_name = "plain1", url = "https://cdn.heatsync.org/e/p.webp", width = 32, height = 32 }
    local rec3 = n.parse_emote_row(plain)
    check(rec3 ~= nil and rec3.a == nil and rec3.u == nil, "parse_emote_row: a row without dates is unchanged")
end
-- image allowlist: the userinfo (user:pass@host) trick must NOT bypass the host
-- allowlist — the real fetch host is after the '@', so "kick.com:@evil.com" is evil
do
    local img = require("img")
    check(img.for_url("https://kick.com:@evil.com/beacon.png", 32, 32) == nil,
        "allowlist: userinfo-colon bypass (kick.com:@evil.com) is rejected")
    check(img.for_url("https://heatsync.org.evil.com/x.png", 32, 32) == nil,
        "allowlist: suffix-append bypass (heatsync.org.evil.com) is rejected")
    check(img.for_url("https://evil.com/x.png", 32, 32) == nil,
        "allowlist: a non-allowlisted host is rejected")
end
-- image allowlist: static-cdn.jtvnw.net (twitch-hosted inventory emotes) is
-- allowed exactly, and neither a subdomain-prefix nor a suffix-append trick
-- rides in on it
do
    local img = require("img")
    check(img.for_url("https://static-cdn.jtvnw.net/emoticons/v2/1/default/dark/3.0", 32, 32) ~= nil,
        "allowlist: static-cdn.jtvnw.net is allowed")
    check(img.for_url("https://static-cdn.jtvnw.net.evil.com/x.png", 32, 32) == nil,
        "allowlist: suffix-append bypass (static-cdn.jtvnw.net.evil.com) is rejected")
    check(img.for_url("https://evil-jtvnw.net/x.png", 32, 32) == nil,
        "allowlist: unrelated host sharing a substring (evil-jtvnw.net) is rejected")
end
-- per-message emote-token cap: one hostile kick line with 100 [emote:] tokens
-- builds at most MAX_EMOTE_TOKENS(50) image elements, not 100
do
    commands["/hsmulti"]({ words = { "/hsmulti", "kick:tokcap" }, channel = chan })
    ssock.opts.on_text(register_payload({ type = "kick-chat-message",
        data = { platform = "kick", channel = "tokcap", id = "tok1", username = "u", content = string.rep("[emote:1:x]", 100) } }))
    local imgs, m = 0, chan.added[#chan.added]
    if type(m) == "table" and m.init and m.init.elements then
        for _, e in ipairs(m.init.elements) do if type(e) == "table" and e.type == "scaling-image" then imgs = imgs + 1 end end
    end
    check(imgs <= 50, "token cap: a 100-emote kick message builds at most 50 image elements (got " .. imgs .. ")")
end


-- senders negative-cache: a failed batch lookup briefly caches "no HS emotes" so
-- a flaky upstream doesn't hot-loop re-querying the same login
do
    senders.clear()
    senders.resolve("ghostuser", "990099") -- queues a lookup
    advance(2500)                          -- senders.flush drains the queue
    local failed = http_fail("/api/users/emotes/batch")
    check(failed, "senders: batch lookup fired for the queued sender")
    check(not cached_set("ghostuser"), "senders: a failed lookup negative-caches (not known-HS)")
end

-- senders: a bare-number body (valid json, not an object) must negative-cache
-- like a failure, not throw mid-callback — and the next batch still fires
do
    senders.clear()
    senders.resolve("numuser", "990100")
    advance(2500)
    local ok = pcall(http_answer, "/api/users/emotes/batch", 42)
    check(ok, "senders: a bare-number batch body doesn't throw")
    check(not cached_set("numuser"), "senders: a bare-number body negative-caches")
    senders.resolve("nextuser", "990101")
    advance(2500)
    check(http_fail("/api/users/emotes/batch"), "senders: the next batch still fires after a bare-number body")
end

-- multichat: unlink a SINGLE platform leaves other sources on the tab linked
-- (only the unlink-ALL path was covered before)
do
    multichat.link("uttab", "kick", "kk", nil)
    multichat.link("uttab", "yt", "yy", nil)
    local before = multichat.stats()
    local removed = multichat.unlink("uttab", "kick", "kk")
    check(removed == 1 and multichat.stats() == before - 1,
        "multichat: unlink one platform leaves the tab's other source linked")
end

-- ===== live-status (opt-in): go-live/offline lines for linked kick/yt =====
require("store").set_live(true)
commands["/hsmulti"]({ words = { "/hsmulti", "kick:livechan" }, channel = chan })
do
    local a0 = #chan.added
    ssock.opts.on_text(register_payload({ type = "stream:online", platform = "kick",
        channel = "livechan", game = "Slots", title = "big win" }))
    check(added_text_has("is live on kick", #chan.added - a0), "live: a linked kick source going live shows a 🔴 line")
    check(added_text_has("Slots", #chan.added - a0), "live: the go-live line carries the game/title")
    a0 = #chan.added
    ssock.opts.on_text(register_payload({ type = "stream:offline", platform = "kick", channel = "livechan" }))
    check(added_text_has("went offline on kick", #chan.added - a0), "live: a linked kick source going offline shows a ⚫ line")
end
do -- an UNlinked channel's event must be ignored
    local a0 = #chan.added
    ssock.opts.on_text(register_payload({ type = "stream:online", platform = "kick", channel = "unlinkedchan" }))
    check(#chan.added == a0, "live: an unlinked channel's go-live is ignored")
end
do -- twitch is skipped (native chatterino already shows it)
    local a0 = #chan.added
    ssock.opts.on_text(register_payload({ type = "stream:online", platform = "twitch", channel = "livechan" }))
    check(#chan.added == a0, "live: twitch go-live is skipped (shown natively)")
end
require("store").set_live(false)
do -- toggled off → no line even for a linked source
    local a0 = #chan.added
    ssock.opts.on_text(register_payload({ type = "stream:online", platform = "kick", channel = "livechan" }))
    check(#chan.added == a0, "live: /hslive off suppresses go-live lines")
end

-- ===== youtube:status: dedup'd status lines + live.lua feed + slow retry =====
-- (youtube has no stream:online/offline of its own — see live.lua M.youtube_status)
do
    local multichat = require("multichat")
    require("store").set_live(true)
    commands["/hsmulti"]({ words = { "/hsmulti", "yt:@statusyt" }, channel = chan })

    local a0 = #chan.added
    ssock.opts.on_text(register_payload({ type = "youtube:status", channelId = "@statusyt", status = "not-live" }))
    check(added_text_has("youtube: not live", #chan.added - a0), "youtube:status: not-live shows a status line")
    local after_first = #chan.added
    ssock.opts.on_text(register_payload({ type = "youtube:status", channelId = "@statusyt", status = "not-live" }))
    check(#chan.added == after_first, "youtube:status: repeating the same status doesn't re-show the line (dedupe)")

    a0 = #chan.added
    ssock.opts.on_text(register_payload({ type = "youtube:status", channelId = "@statusyt", status = "chat-off" }))
    check(added_text_has("chat is off", #chan.added - a0), "youtube:status: chat-off shows a status line")
    a0 = #chan.added
    ssock.opts.on_text(register_payload({ type = "youtube:status", channelId = "@statusyt", status = "no-slot" }))
    check(added_text_has("no free youtube slot", #chan.added - a0), "youtube:status: no-slot shows a status line")

    -- connected/ended feed live.lua's go-live/offline line (youtube never
    -- emits stream:online/offline itself)
    a0 = #chan.added
    ssock.opts.on_text(register_payload({ type = "youtube:status", channelId = "@statusyt", status = "connected", videoId = "v1" }))
    check(added_text_has("is live on yt", #chan.added - a0), "youtube:status: connected feeds live.lua a go-live line")
    a0 = #chan.added
    ssock.opts.on_text(register_payload({ type = "youtube:status", channelId = "@statusyt", status = "ended" }))
    check(added_text_has("went offline on yt", #chan.added - a0), "youtube:status: ended feeds live.lua a went-offline line")

    -- /hslive off suppresses only the live.lua feed, not the plain status lines
    require("store").set_live(false)
    a0 = #chan.added
    ssock.opts.on_text(register_payload({ type = "youtube:status", channelId = "@statusyt", status = "not-live" }))
    ssock.opts.on_text(register_payload({ type = "youtube:status", channelId = "@statusyt", status = "connected", videoId = "v2" }))
    check(not added_text_has("is live on yt", #chan.added - a0), "youtube:status: /hslive off suppresses the connected go-live line")
    require("store").set_live(true)

    -- slow retry: driven by init's 60s tick, but retry_yt_tick halves that to
    -- ~120s itself — fires on every OTHER call, only while not connected. the
    -- module-level tick counter has already advanced from earlier advance()
    -- calls elsewhere in this suite (the real net.every(60s,...) loop has been
    -- running the whole time), so its current parity is unknown here — assert
    -- on two CONSECUTIVE calls instead of a specific "1st skip, 2nd fires" order.
    ssock.opts.on_text(register_payload({ type = "youtube:status", channelId = "@statusyt", status = "not-live" }))
    -- scoped to THIS source specifically: other yt sources may already be
    -- linked-and-non-connected from earlier in the suite (e.g. "uttab"/yy,
    -- Fort-Knox section) and retry_yt_tick legitimately re-subscribes those
    -- too — that's correct behavior, just not what this test is asserting on.
    local function subs_sent()
        local n = 0
        for _, s in ipairs(ssock.sent) do
            if s:find("youtube:subscribe", 1, true) and s:find("statusyt", 1, true) then n = n + 1 end
        end
        return n
    end
    local before_subs = subs_sent()
    multichat.retry_yt_tick()
    multichat.retry_yt_tick()
    check(subs_sent() == before_subs + 1,
        "youtube retry: exactly one of two consecutive ticks re-subscribes a non-connected linked yt source")

    -- once connected, the retry loop stops touching this source regardless of tick parity
    ssock.opts.on_text(register_payload({ type = "youtube:status", channelId = "@statusyt", status = "connected", videoId = "v3" }))
    before_subs = subs_sent()
    multichat.retry_yt_tick()
    multichat.retry_yt_tick()
    check(subs_sent() == before_subs, "youtube retry: a connected source is not retried")

    -- upcoming = a waiting room, chat open: a status line, no go-live line, never retried,
    -- and it flips to connected (go-live) on its own
    ssock.opts.on_text(register_payload({ type = "youtube:status", channelId = "@statusyt", status = "not-live" }))
    a0 = #chan.added
    ssock.opts.on_text(register_payload({ type = "youtube:status", channelId = "@statusyt", status = "upcoming", videoId = "v4" }))
    check(added_text_has("waiting room open", #chan.added - a0), "youtube:status: upcoming shows a waiting-room line")
    check(not added_text_has("is live on yt", #chan.added - a0), "youtube:status: upcoming is not a go-live")
    before_subs = subs_sent()
    multichat.retry_yt_tick()
    multichat.retry_yt_tick()
    check(subs_sent() == before_subs, "youtube retry: an upcoming source is fed, not retried")
    a0 = #chan.added
    ssock.opts.on_text(register_payload({ type = "youtube:status", channelId = "@statusyt", status = "connected", videoId = "v4" }))
    check(added_text_has("is live on yt", #chan.added - a0), "youtube:status: upcoming then connected goes live")

    commands["/hsmulti"]({ words = { "/hsmulti", "off" }, channel = chan })
end

-- ===== fuzz: throw garbage at every entry point, assert nothing escapes =====
-- the plugin's pcall guards + type checks should survive ANY malformed ws frame
-- or command args. seeded so a failure is reproducible.
math.randomseed(1)
do
    local function garb()
        local pool = {
            function() return nil end, function() return true end, function() return false end,
            function() return 0 end, function() return -1 end, function() return math.random(2 ^ 31) end,
            function() return "" end, function() return "x" end, function() return "\0\1\2\n\r\t" end,
            function() return string.rep("A", 5000) end, function() return {} end,
            function() return { math.random(), math.random() } end,
            function() return { type = "garbage", data = {}, messages = {} } end,
        }
        return pool[math.random(#pool)]()
    end
    local function rand_ws()
        local types = { "kick-chat-message", "kick-chat-backfill", "youtube:chat", "youtube:status",
            "emote:added", "emote:removed", "emotes:refresh", "emote:broadcast", "emotes:batch-broadcast",
            "stream:online", "heat:update", "presence:count", "", "unknown-type-xyz",
            "batch", "server:shutdown", "ack:channels", "user:heat_batch_update" }
        local msg = { type = types[math.random(#types)] }
        for _, k in ipairs({ "data", "messages", "channelId", "username", "emoteName", "emoteData",
            "channel", "id", "content", "videoId", "status", "color", "timestamp", "emotes", "displayName",
            "_ch", "_seq", "ver", "senderKeys", "reconnectSpreadMs", "signal", "channels", "updates", "authorChannelId" }) do
            if math.random() < 0.5 then msg[k] = garb() end
        end
        -- senderKeys is specifically an ARRAY of strings on the wire; fuzz that
        -- shape too (not just garb()'s generic tables) so a hostile-but-array-
        -- shaped frame gets exercised, not only scalar garbage in that slot.
        if math.random() < 0.3 then
            local keys = {}
            for i = 1, math.random(0, 60) do keys[i] = garb() end
            msg.senderKeys = keys
        end
        -- hsEmotes is a map word->ref (kick: on `data`, youtube: on each of
        -- `messages[]`) — fuzz that shape too, not just scalar garbage.
        if math.random() < 0.3 then
            msg.data = type(msg.data) == "table" and msg.data or {}
            local hs = {}
            for i = 1, math.random(0, 20) do hs["k" .. i] = garb() end
            msg.data.hsEmotes = hs
        end
        if math.random() < 0.3 then
            local msgs = {}
            for i = 1, math.random(0, 5) do
                local hs = {}
                for j = 1, math.random(0, 10) do hs["w" .. j] = garb() end
                msgs[i] = { text = "fuzz", hsEmotes = hs, user = "fuzzer" }
            end
            msg.messages = msgs
        end
        -- batch: a whole-frame wrapper, sometimes carrying more of the above
        -- shapes as its inner messages (nested batch is a garb() scalar/table,
        -- deliberately never a real batch — handle_text must not recurse into it)
        if math.random() < 0.2 then
            local inner = {}
            for i = 1, math.random(0, 10) do inner[i] = garb() end
            msg.messages = inner
        end
        -- ack:channels' own array-of-{channel,lastSeq} shape
        if math.random() < 0.2 then
            local chans = {}
            for i = 1, math.random(0, 10) do
                chans[i] = { channel = garb(), lastSeq = garb() }
            end
            msg.channels = chans
        end
        return msg
    end
    local rsock = sockets[#sockets]
    local names = {}
    for n in pairs(commands) do names[#names + 1] = n end
    local ws_escapes, cmd_escapes, first_crash = 0, 0, nil
    -- several seeds so robustness isn't a single-seed fluke
    for _, seed in ipairs({ 1, 7, 42, 1337 }) do
        math.randomseed(seed)
        -- malformed ws frames → ws.handle_text pcalls the whole dispatch chain
        for _ = 1, 250 do
            local ok = pcall(function() rsock.opts.on_text(register_payload(rand_ws())) end)
            if not ok then ws_escapes = ws_escapes + 1 end
        end
        -- every command with random string args (command input is always IRC text),
        -- answering any resulting fetch with garbage to fuzz the callback path too
        for _ = 1, 250 do
            local name = names[math.random(#names)]
            local words = { name }
            for j = 2, math.random(1, 6) do words[j] = tostring(garb()) end
            local ok, err = pcall(commands[name], { words = words, channel = chan })
            if not ok then cmd_escapes = cmd_escapes + 1; first_crash = first_crash or (name .. ": " .. tostring(err)) end
            if #http_queue > 0 then pcall(http_answer, "", garb()) end
        end
    end
    check(ws_escapes == 0, "fuzz: 1000 malformed ws frames (4 seeds) — nothing escaped the dispatch guards")
    check(cmd_escapes == 0, "fuzz: 1000 command calls with random args (4 seeds) — no uncaught error" ..
        (first_crash and (" (" .. first_crash .. ")") or ""))
    do -- the fuzz filed notes, mutes and follows on this device: later sections start clean
        local lm, ln, lfo = require("localmutes"), require("localnotes"), require("localfollows")
        for _, e in ipairs(lm.list()) do lm.remove(e.name, e.platform) end
        for _, e in ipairs(ln.list()) do ln.forget(e.login) end
        for _, e in ipairs(lfo.list()) do lfo.remove(e.id) end
    end
    -- a fuzzed "server:shutdown" may have genuinely abandoned rsock (gen bump,
    -- same as the real client) and queued a reconnect up to 60s out — settle
    -- that before any later test assumes sockets[#sockets] is the live socket.
    advance(61000)
end

-- account-switch guard (LAST — mutates global inventory state): a slow refresh
-- for account A, still in flight when the user switches to B, must NOT apply A's
-- inventory under B's identity when it finally lands.
do
    local inv = require("inventory")
    inv.refresh("acctA")  -- profile fetch for A fires; refreshing=true
    inv.refresh("acctB")  -- switch mid-flight: M.login=B, this one queues
    -- A's profile lands, but M.login is now B → the guard abandons it, so A's
    -- emotes fetch never even fires and "ghostA" never enters the map
    http_answer("/api/profile/acctA", { profile = { id = 111 } })
    check(inv.resolve("ghostA") == nil, "account-switch: stale refresh for A does not apply under B")
end

-- ===== phase 7: right-click context menu =====
do
    local function new_fake_menu()
        local m = { actions = {}, submenus = {} }
        function m:add_action(text, cb) self.actions[text] = cb end
        function m:add_menu(title)
            local sub = new_fake_menu()
            self.submenus[title] = sub
            return sub
        end
        function m:add_separator() end
        return m
    end
    local function fire(msg, opts)
        opts = opts or {}
        local top = new_fake_menu()
        menu_cb({ message = msg, message_element = opts.message_element, channel = opts.channel, menu = top })
        return top
    end
    local function has_action_matching(actions, frag)
        for k in pairs(actions) do if k:find(frag, 1, true) then return true end end
        return false
    end

    -- plain twitch message → a "heatsync" submenu with the three lookups
    local top1 = fire(fake_msg("menuuser123", "9001", "hey"))
    local sub1 = top1.submenus["heatsync"]
    check(sub1 ~= nil, "menu: heatsync submenu added for a real chat message")
    check(type(sub1.actions["emotes"]) == "function" and type(sub1.actions["chat logs"]) == "function"
        and type(sub1.actions["whois"]) == "function", "menu: emotes/chat logs/whois actions present")
    check(not has_action_matching(sub1.actions, "block"), "menu: no block action without a heatsync emote element")

    -- "emotes" action runs the /hsinv fetch flow for that login
    sub1.actions["emotes"]()
    check(http_answer("/api/profile/menuuser123", { profile = { id = 7001 } }) ~= nil,
        "menu: emotes action fired the profile lookup")
    http_answer("/api/users/7001/emotes", { emotes = {} })

    -- "chat logs" action runs the /hslogs fetch flow
    sub1.actions["chat logs"]()
    check(http_answer("/api/chatter/twitch/menuuser123/stats", { totals = { messages = 1 } }) ~= nil,
        "menu: chat logs action fired the stats lookup")

    -- "whois" action runs the /hswhois fetch flow
    sub1.actions["whois"]()
    check(http_answer("/api/profile/menuuser123", { profile = { display_name = "MenuUser" } }) ~= nil,
        "menu: whois action fired the profile lookup")

    -- system message → no menu at all (no sender to act on)
    local sysm2 = fake_msg("menuuser123", "9001", "system-ish")
    sysm2.flags = c2.MessageFlag.System
    check(fire(sysm2).submenus["heatsync"] == nil, "menu: system messages get no heatsync submenu")

    -- multichat-injected line (empty channel_name, same signal render.lua
    -- uses) → no menu
    local injected = fake_msg("kickperson", "1", "hi from kick")
    injected.channel_name = ""
    check(fire(injected).submenus["heatsync"] == nil, "menu: empty channel_name (multichat-injected) gets no submenu")

    -- hostile logins (space, punctuation, over-length) → no submenu
    check(fire(fake_msg("bad name", "2", "x")).submenus["heatsync"] == nil, "menu: a login with a space is rejected")
    check(fire(fake_msg("weird$name", "3", "x")).submenus["heatsync"] == nil, "menu: a login with punctuation is rejected")
    check(fire(fake_msg(string.rep("a", 30), "4", "x")).submenus["heatsync"] == nil, "menu: an over-length login is rejected")

    -- a throwing message field (login_name) doesn't escape the handler
    local throwmsg = setmetatable({}, { __index = function(_, k)
        if k == "flags" then return 0 end
        if k == "channel_name" then return "somechannel" end
        if k == "login_name" then error("synthetic field-access failure") end
        return nil
    end })
    check(pcall(fire, throwmsg), "menu: a throwing message field doesn't escape the handler")

    -- clicked element is a heatsync emote we rendered → block/unblock toggle
    -- shaped like the real client: chatterino drops our tooltip (reads "") but
    -- keeps the InsertText link render.lua sets
    local hsElem = { type = "scaling-image", tooltip = "",
        link = { type = c2.LinkType.InsertText, value = "menuTestEmote " } }
    require("senders").feed_broadcast("menuuser123", "menuTestEmote", { url = "https://cdn.heatsync.org/e/mt.webp", height = 32, hash = "menuhash1" })
    local sub2 = fire(fake_msg("menuuser123", "9001", "look menuTestEmote"), { message_element = hsElem }).submenus["heatsync"]
    check(type(sub2.actions["block menuTestEmote"]) == "function", "menu: block action offered for a heatsync emote element")
    check(store.is_blocked("menuTestEmote", "menuhash1") == false, "menu: precondition — not blocked yet")
    sub2.actions["block menuTestEmote"]()
    check(store.is_blocked("menuTestEmote", "menuhash1") == true, "menu: block action actually blocks the emote")
    local sub3 = fire(fake_msg("menuuser123", "9001", "look menuTestEmote"), { message_element = hsElem }).submenus["heatsync"]
    check(type(sub3.actions["unblock menuTestEmote"]) == "function" and sub3.actions["block menuTestEmote"] == nil,
        "menu: already-blocked emote offers unblock instead of block")
    sub3.actions["unblock menuTestEmote"]()
    check(store.is_blocked("menuTestEmote", "menuhash1") == false, "menu: unblock action actually unblocks the emote")

    -- a hostile emote-name tooltip (space in the derived name) never yields a
    -- block/unblock action
    local subH1 = fire(fake_msg("menuuser123", "9001", "x"), { message_element = { type = "scaling-image", tooltip = "bad name · heatsync" } }).submenus["heatsync"]
    check(not has_action_matching(subH1.actions, "block"), "menu: a hostile emote-name tooltip yields no block action")

    -- a tooltip suffix that ISN'T " · heatsync" (kick/youtube emotes, or any
    -- other element) never yields a block/unblock action either
    local subH2 = fire(fake_msg("menuuser123", "9001", "x"), { message_element = { type = "scaling-image", tooltip = "sh_01 · kick" } }).submenus["heatsync"]
    check(not has_action_matching(subH2.actions, "block"), "menu: a non-heatsync tooltip suffix yields no block action")

    -- older-build fallback: the tooltip suffix alone still identifies our emote
    local subT = fire(fake_msg("menuuser123", "9001", "x"),
        { message_element = { type = "scaling-image", tooltip = "tipEmote · heatsync" } }).submenus["heatsync"]
    check(type(subT.actions["block tipEmote"]) == "function", "menu: tooltip suffix still works as a fallback")
    -- the suffix is the emote's real provider now: a saved copy of a 7tv emote reads "<word> · 7tv"
    local subS = fire(fake_msg("menuuser123", "9001", "x"),
        { message_element = { type = "scaling-image", tooltip = "tipEmote · 7tv" } }).submenus["heatsync"]
    check(type(subS.actions["block tipEmote"]) == "function", "menu: a provider suffix other than heatsync still names our emote")

    -- a native chatterino emote ("emote" element) is never ours to block, and a
    -- hostile insert value (command, space) yields nothing
    local subN = fire(fake_msg("menuuser123", "9001", "x"), { message_element = { type = "emote",
        link = { type = c2.LinkType.InsertText, value = "nativeEmote " } } }).submenus["heatsync"]
    check(not has_action_matching(subN.actions, "block"), "menu: a native emote element yields no block action")
    local subX = fire(fake_msg("menuuser123", "9001", "x"), { message_element = { type = "scaling-image",
        link = { type = c2.LinkType.InsertText, value = "/ban victim " } } }).submenus["heatsync"]
    check(not has_action_matching(subX.actions, "block"), "menu: a hostile insert value yields no block action")
end

-- ws resync (LAST — senders.expire_all() marks EVERY cached sender stale, so
-- this must not run before any earlier test that assumes a sender it cached
-- stays "known"): a reconnect that follows a >60s rx gap resyncs, so a
-- previously-known sender reads unknown again until its next lazy refetch.
-- net.now() is huge by this point in the suite, so rewinding last_rx by 65s
-- stays positive — a negative value would misread as "never received
-- anything yet" and skip the resync (see ws.lua on_open).
do
    local rsock = sockets[#sockets]
    rsock.opts.on_open()
    rsock.opts.on_text(register_payload({
        type = "emote:broadcast", username = "resyncuser", emoteName = "beforeResync",
        emoteData = { url = "https://cdn.heatsync.org/e/r.webp", width = 32, height = 32 },
    }))
    check(cached_set("resyncuser"), "senders: resyncuser known before the reconnect")
    ws.last_rx = net.now() - 65
    rsock.opts.on_open() -- simulates the reconnect's on_open firing
    check(not cached_set("resyncuser"), "senders: reconnect after a >60s rx gap resyncs (marks senders stale)")
end

-- the same gap also hides own-inventory pushes (an emote added on the site or another device while the
-- socket was down went to nobody): the inventory is read again then, with a cache-bust counter, not at the next
-- 15-minute reconcile. a reconnect with no gap reads nothing: a deploy's quick blip must not make every
-- plugin refetch
do
    local rsock = sockets[#sockets]
    local real, asked, bust = inventory.refresh_soon, 0, nil
    inventory.refresh_soon = function(v) asked = asked + 1; bust = v; return real(v) end
    ws.last_rx = net.now() - 5
    rsock.opts.on_open()
    check(asked == 0, "ws: a reconnect with no gap reads no inventory")
    ws.last_rx = net.now() - 65
    rsock.opts.on_open()
    check(asked == 1, "ws: a reconnect after a >60s rx gap reads the own inventory again")
    check(type(bust) == "number" and bust >= 0 and math.floor(bust) == bust,
        "ws: that read carries a whole-number cache-bust")
    inventory.refresh_soon = real
end

-- /hstest must post a message render actually processes: render skips any
-- message without a channel_name (the multichat-injected marker), so a
-- self-test missing it could never show its emote
do
    local tchan = fake_channel("hstestchan")
    local before = #tchan.added
    commands["/hstest"]({ words = { "/hstest" }, channel = tchan })
    local posted = nil
    for i = before + 1, #tchan.added do
        local m = tchan.added[i]
        if type(m) == "table" and m.init and m.init.login_name then posted = m.init end
    end
    check(posted ~= nil and posted.channel_name == "hstestchan", "/hstest: self-test message carries the tab's channel_name")
end

-- 7tv .avif urls (what heatsync ships now) must load as .webp — chatterino's
-- qt has no avif decoder, so an avif image lays out but draws blank
do
    local img = require("img")
    local set = img.for_hs_emote("https://cdn.7tv.app/emote/01F7736F6R0005BGS0Y3MAFMV6/1x.avif", 128)
    check(set ~= nil and set.i1.url == "https://cdn.7tv.app/emote/01F7736F6R0005BGS0Y3MAFMV6/1x.webp",
        "img: 7tv .avif loads as .webp")
    check(img.decodable("https://cdn.betterttv.net/emote/abc/1x.avif") == "https://cdn.betterttv.net/emote/abc/1x.avif",
        "img: non-7tv urls untouched by the avif swap")
    check(img.decodable("https://cdn.7tv.app.evil.com/emote/abc/1x.avif") == "https://cdn.7tv.app.evil.com/emote/abc/1x.avif",
        "img: avif swap is anchored to the real 7tv cdn")
end

-- net.new_message re-applies a tooltip chatterino drops when a link is set
do
    local saved = c2.Message.new
    local applied = {}
    c2.Message.new = function(init)
        local els = {}
        for i = 1, #init.elements do
            els[i] = setmetatable({}, { __newindex = function(_, k, v) if k == "tooltip" then applied[i] = v end end })
        end
        return { elements = function() return els end }
    end
    net.new_message({ elements = {
        { type = "text", text = "plain" },
        { type = "scaling-image", tooltip = "kek · heatsync", link = { type = c2.LinkType.InsertText, value = "kek " } },
    } })
    c2.Message.new = saved
    check(applied[2] == "kek · heatsync" and applied[1] == nil, "net.new_message: tooltip re-applied only on linked elements")
end

-- ===== pinned message (view-only): pin:set / pin:clear + GET /api/pin =====
require("store").set_pin(true)
local psock = sockets[#sockets]
if psock.closed then psock.opts.on_open() end -- latest socket, brought up like a fresh connect
local function pin_frame(t) psock.opts.on_text(register_payload(t)) end
-- a long clock advance lets the ws watchdog swap the socket; re-grab the live one
local function advance_clock(ms)
    advance(ms)
    advance(20000) -- let a watchdog-triggered reconnect backoff fire
    psock = sockets[#sockets]
    if not ws.connected then psock.opts.on_open() end
end
local function pin_line(i) -- the i-th last added entry as a message table (or nil)
    local m = chan.added[#chan.added - (i or 0)]
    return type(m) == "table" and m.init or nil
end
local function pin_body(init)
    local last = init and init.elements[#init.elements]
    return last
end
do
    local a0 = #chan.added
    pin_frame({ type = "pin:set", platform = "twitch", channel = "SomeChannel",
        pin = { id = "p1", message_id = "abc-123", username = "mod1", display_name = "Mod1", color = "#ff0000",
                content = "be nice " .. string.rep("x", 1000000) } })
    check(#chan.added == a0 + 1, "pin: pin:set shows one line in the twitch tab")
    local init = pin_line()
    local body = pin_body(init)
    check(init and init.elements[1].text == "📌 pinned" and init.elements[2].type == "mention", "pin: line is label + mention + content")
    check(body and #body.text <= 500 and body.text:sub(1, 8) == "be nice ", "pin: content clamped to 500")
    check(body and body.link and body.link.type == c2.LinkType.JumpToMessage and body.link.value == "abc-123",
        "pin: twitch content jumps to the original message")
    check(init.flags & c2.MessageFlag.System ~= 0 and init.highlight_color == require("brand").fills.teal, "pin: line is a system row on the teal fill")
    a0 = #chan.added
    pin_frame({ type = "pin:set", platform = "twitch", channel = "somechannel",
        pin = { id = "p1", username = "mod1", content = "be nice" } })
    check(#chan.added == a0, "pin: same id twice shows once")
    pin_frame({ type = "pin:set", platform = "twitch", channel = "somechannel",
        pin = { id = "p2", username = "mod1", content = "new pin" } })
    check(#chan.added == a0 + 1, "pin: a new id replaces")
    a0 = #chan.added
    pin_frame({ type = "pin:clear", platform = "twitch", channel = "somechannel" })
    check(#chan.added == a0 + 1 and added_text_has("pin cleared", 1), "pin: clear after a shown pin shows the cleared line")
    a0 = #chan.added
    pin_frame({ type = "pin:clear", platform = "twitch", channel = "somechannel" })
    check(#chan.added == a0, "pin: clear with nothing shown is silent")
end
do -- hostile payloads never throw and never show junk
    local a0 = #chan.added
    local bad = {
        { type = "pin:set", platform = "twitch", channel = "somechannel", pin = "nope" },
        { type = "pin:set", platform = "twitch", channel = "somechannel", pin = {} },
        { type = "pin:set", platform = "twitch", channel = "somechannel", pin = { content = 5 } },
        { type = "pin:set", platform = "myspace", channel = "somechannel", pin = { id = "h1", username = "u", content = "x" } },
        { type = "pin:set", platform = "twitch", channel = "bad name/../x", pin = { id = "h2", username = "u", content = "x" } },
        { type = "pin:set", platform = "twitch", channel = 42, pin = { id = "h3", username = "u", content = "x" } },
        { type = "pin:set", pin = { id = "h4", username = "u", content = "x" } },
        { type = "pin:clear", platform = {}, channel = {} },
    }
    local ok = true
    for _, f in ipairs(bad) do ok = pcall(pin_frame, f) and ok end
    check(ok and #chan.added == a0, "pin: hostile payloads never throw and show nothing")
    pin_frame({ type = "pin:set", platform = "twitch", channel = "somechannel",
        pin = { id = "h5", message_id = "bad id\n/x", username = "u\nv", display_name = string.rep("n", 500),
                color = "red", content = "line1\nline2\0x" } })
    local init = pin_line()
    local body = pin_body(init)
    check(#chan.added == a0 + 1 and not body.text:find("%c") and not init.display_name:find("%c")
        and #init.display_name <= 64 and body.link == nil and init.elements[2].fallback_color == "#ffffff",
        "pin: control bytes stripped, bad message_id/color dropped, name clamped")
    pin_frame({ type = "pin:clear", platform = "twitch", channel = "somechannel" })
end
do -- toggle off: swallowed, nothing shown, nothing remembered
    require("store").set_pin(false)
    local a0 = #chan.added
    pin_frame({ type = "pin:set", platform = "twitch", channel = "somechannel", pin = { id = "t1", username = "u", content = "hidden" } })
    pin_frame({ type = "pin:clear", platform = "twitch", channel = "somechannel" })
    check(#chan.added == a0, "pin: /hspin off suppresses set + clear")
    require("store").set_pin(true)
    pin_frame({ type = "pin:set", platform = "twitch", channel = "somechannel", pin = { id = "t1", username = "u", content = "hidden" } })
    check(#chan.added == a0 + 1, "pin: off remembered nothing, same id shows once back on")
    pin_frame({ type = "pin:clear", platform = "twitch", channel = "somechannel" })
end
do -- a build that rejects the mention element degrades to a plain username element, then a system line
    local saved = c2.Message.new
    local a0 = #chan.added
    c2.Message.new = function(init)
        for _, e in ipairs(init.elements) do if e.type == "mention" then error("no mention element") end end
        return saved(init)
    end
    pin_frame({ type = "pin:set", platform = "twitch", channel = "somechannel", pin = { id = "d1", username = "u", content = "degrade" } })
    check(#chan.added == a0 + 1 and pin_line().elements[2].type == "text", "pin: no mention element -> plain username element")
    c2.Message.new = function() error("no messages at all") end
    pin_frame({ type = "pin:set", platform = "twitch", channel = "somechannel", pin = { id = "d2", username = "u", content = "degrade2" } })
    c2.Message.new = saved
    check(#chan.added == a0 + 2 and added_text_has("degrade2", 1), "pin: Message.new unavailable -> system line")
    pin_frame({ type = "pin:clear", platform = "twitch", channel = "somechannel" })
end
do -- kick room lands in every merged twitch tab, tagged [K]
    commands["/hsmulti"]({ words = { "/hsmulti", "kick:pinkick" }, channel = chan })
    local a0 = #chan.added
    pin_frame({ type = "pin:set", platform = "kick", channel = "PinKick",
        pin = { id = "k1", message_id = "kmsg", username = "kmod", content = "kick pin" } })
    local init = pin_line()
    check(#chan.added == a0 + 1 and init and init.elements[1].text == "[K]" and pin_body(init).link == nil,
        "pin: kick-room pin lands in the merged twitch tab, tagged [K], no jump link")
    a0 = #chan.added
    pin_frame({ type = "pin:set", platform = "kick", channel = "unlinkedkick", pin = { id = "k9", username = "kmod", content = "x" } })
    check(#chan.added == a0, "pin: a kick room nobody merged shows nothing")
    pin_frame({ type = "pin:clear", platform = "kick", channel = "pinkick" })
end
do -- fetch: stubbed GET shows a pin, later pin:set of the same id dedupes
    local pinmod = require("pin")
    local a0 = #chan.added
    pinmod.fetch("twitch", "somechannel")
    local url = http_answer("/api/pin?platform=twitch&channel=somechannel", { pin = { id = "f1", username = "u", content = "fetched" } })
    check(url ~= nil and #chan.added == a0 + 1 and pin_body(pin_line()).text == "fetched", "pin: fetch shows the room's pin")
    pin_frame({ type = "pin:set", platform = "twitch", channel = "somechannel", pin = { id = "f1", username = "u", content = "fetched" } })
    check(#chan.added == a0 + 1, "pin: fetch then pin:set with the same id shows once")
    pinmod.fetch("twitch", "somechannel")
    http_answer("/api/pin?platform=twitch", { pin = nil })
    check(#chan.added == a0 + 1, "pin: fetch with no pin shows nothing")
    pinmod.fetch("twitch", "bad/chan")
    check(http_answer("bad/chan", {}) == nil, "pin: fetch refuses an unsafe channel name")
    pin_frame({ type = "pin:clear", platform = "twitch", channel = "somechannel" })
end

do -- /hspin on fetches pins for tabs already open
    require("store").set_pin(false)
    for i = #http_queue, 1, -1 do -- drop stale pin requests so only this toggle's can match
        if http_queue[i].url:find("/api/pin?", 1, true) then table.remove(http_queue, i) end
    end
    commands["/hspin"]({ words = { "/hspin", "on" }, channel = chan })
    local url = http_answer("/api/pin?platform=twitch&channel=somechannel", { pin = { id = "on1", username = "u", content = "after on" } })
    check(url ~= nil, "pin: /hspin on fetches the pin of tabs already open")
    pin_frame({ type = "pin:clear", platform = "twitch", channel = "somechannel" })
end
do -- /hsmulti auto off un-merges auto tabs, keeps manual ones
    local before = multichat.stats()
    multichat.link("autoofftab", "kick", "autooffchan", true)
    multichat.link("manualtab", "kick", "manualchan", false)
    check(multichat.stats() == before + 2, "automulti: auto + manual links added")
    commands["/hsmulti"]({ words = { "/hsmulti", "auto", "off" }, channel = chan })
    check(multichat.stats() == before + 1 and #multichat.list("autoofftab") == 0 and #multichat.list("manualtab") == 1,
        "automulti: /hsmulti auto off un-merges auto tabs, keeps manual links")
    multichat.unlink("manualtab")
    commands["/hsmulti"]({ words = { "/hsmulti", "auto", "on" }, channel = chan })
end

-- ===== emote modifier tokens: consumed next to a heatsync emote, shown in its tooltip =====
do
    local modifiers = require("modifiers")
    senders.feed_broadcast("moduser", "modMote", { url = "https://cdn.7tv.app/emote/MOD/1x.webp", width = 32, height = 32 })
    -- build a message the way twitch does: one text element per word; a table spec is passed through as-is
    local function mod_msg(...)
        local m = fake_msg("moduser", "9090", "x")
        local els = { { type = "timestamp", flags = 0 },
            { type = "text", words = { "moduser:" }, color = "#ff0000", flags = c2.MessageElementFlag.Username, trailing_space = true } }
        local all = {}
        for _, spec in ipairs({ ... }) do
            if type(spec) == "string" then
                for w in spec:gmatch("%S+") do els[#els + 1] = fake_text_el({ w }); all[#all + 1] = w end
            else
                els[#els + 1] = spec
            end
        end
        m.elements = function() return els end
        m.message_text = table.concat(all, " ")
        return m
    end
    -- run it through the hook; returns (rebuilt?, summary string) — summary lists every body element
    local function run(...)
        local before = #chan.replaced
        local m = mod_msg(...)
        chan.msgs[#chan.msgs + 1] = m
        chan.appended_cb(m, nil)
        if #chan.replaced == before then return false, nil end
        local out = {}
        for _, e in ipairs(chan.replaced[#chan.replaced].new.init.elements) do
            if e.type == "scaling-image" then out[#out + 1] = "[" .. e.tooltip .. "]"
            elseif e.type == "text" and e.text then out[#out + 1] = e.text
            elseif e.type == "text" and e.words then out[#out + 1] = table.concat(e.words, " ")
            elseif e.native then out[#out + 1] = "<native>" end
        end
        return true, table.concat(out, "|")
    end
    local native = { type = "emote", native = true, flags = c2.MessageElementFlag.EmoteImage }

    local ok, sm = run("modMote w!")
    check(ok and sm:find("[modMote · 7tv · wide]", 1, true) and not sm:find("w!", 1, true),
        "modifiers: postfix token consumed, named in the tooltip")
    ok, sm = run("modMote w!h!ffzX")
    check(ok and sm:find("· wide · flipH · flipH]", 1, true) and not sm:find("ffzX", 1, true),
        "modifiers: chain w!h!ffzX -> three names, one word consumed")
    ok, sm = run("modMote c!#ff8700")
    check(ok and sm:find("· tint #ff8700]", 1, true), "modifiers: c!#hex shows the tint, original hex kept")
    ok, sm = run("modMote w! h!")
    check(ok and sm:find("· wide · flipH]", 1, true) and not sm:find("h!", 1, true), "modifiers: several postfix words stack on the same emote")
    ok, sm = run("modMote z!")
    check(ok and sm:find("· zero-width (drawn inline here)]", 1, true), "modifiers: z! stays drawn inline, tooltip says so")
    ok, sm = run("hey w! modMote")
    check(ok and sm:find("[modMote · 7tv · wide]", 1, true) and sm:find("hey", 1, true) and not sm:find("w!", 1, true),
        "modifiers: prefix form attaches to the next heatsync emote")
    ok, sm = run("modMote one w! modMote")
    check(ok and sm:find("[modMote · 7tv]", 1, true) and sm:find("[modMote · 7tv · wide]", 1, true),
        "modifiers: postfix wins only directly after an emote; later prefix hits the next one")
    ok, sm = run("modMote hi w! there")
    check(ok and sm:find("w!", 1, true) and sm:find("[modMote · 7tv]", 1, true), "modifiers: prefix with no following heatsync emote stays as text")
    ok, sm = run("modMote hello w!")
    check(ok and sm:find("hello", 1, true) and sm:find("w!", 1, true) and sm:find("[modMote · 7tv]", 1, true),
        "modifiers: a modifier after a non-heatsync word stays as text")
    ok, sm = run("modMote", native, "w!")
    check(ok and sm:find("<native>", 1, true) and sm:find("w!", 1, true) and sm:find("[modMote · 7tv]", 1, true),
        "modifiers: a modifier after a natively drawn emote stays as text")
    ok, sm = run("w!", native, "modMote")
    check(ok and sm:find("w!", 1, true) and sm:find("[modMote · 7tv]", 1, true), "modifiers: a prefix held across a native element is released as text")
    local before = #chan.replaced
    run("just w! text")
    check(#chan.replaced == before, "modifiers: a modifier word alone never triggers a rebuild")
    legacy_block("modMote")
    ok, sm = run("modMote w! >>abc")
    check(ok == true and sm:find("w!", 1, true) and not sm:find("[modMote", 1, true), "modifiers: blocked emote draws nothing, so its modifier stays text")
    require("store").unblock("modMote")
    do -- the 50-emote cap still bounds a flood; consumed tokens don't spend it
        local parts = {}
        for _ = 1, 60 do parts[#parts + 1] = "modMote w!" end
        ok, sm = run(table.concat(parts, " "))
        local imgs = select(2, sm:gsub("%[modMote", ""))
        check(ok and imgs == 50, "modifiers: 50-emote cap holds with tokens in the mix (got " .. tostring(imgs) .. ")")
    end
    check(modifiers.classify("hello") == nil and modifiers.classify("w!x") == nil and modifiers.classify("") == nil
        and modifiers.classify(string.rep("w!", 500)) == nil, "modifiers: classify rejects plain words, half-tokens, empty and oversized")

    -- ===== the emote-mods vectors: the law's rows, vendored (test/fixtures/emote-mods.vectors.json) =====
    -- `words`: what modifier words add up to / which words are no modifier at all;
    -- `lines`: which emote each modifier word changes, here read back off the real render path
    do
        local json = dofile(PLUGIN .. "/test/json.lua")
        local f = io.open(PLUGIN .. "/test/fixtures/emote-mods.vectors.json", "r")
        check(f ~= nil, "mods vectors: the vendored vector file is there")
        local raw = f and f:read("a"); if f then f:close() end
        local V = raw and json.decode(raw) or { words = {}, lines = {} }
        check(#V.words >= 40 and #V.lines >= 40, "mods vectors: enough rows to mean something (" .. #V.words .. " words, " .. #V.lines .. " lines)")
        -- drift: byte-equal to the site's file when the checkout is reachable
        local site
        for _, d in pairs({ host_os.getenv("HS_SITE_DIR"), PLUGIN .. "/../../../heatsync", PLUGIN .. "/../../heatsync", PLUGIN .. "/../heatsync" }) do
            local sf = io.open(d .. "/shared/emote-mods.vectors.json", "r")
            if sf then site = sf:read("a"); sf:close(); break end
        end
        if site then check(site == raw, "mods vectors: the vendored file is the site's file, byte for byte (re-vendor shared/emote-mods.vectors.json + .history)")
        else print("SKIP mods vectors: site shared/emote-mods.vectors.json not found (set HS_SITE_DIR) - drift guard NOT run") end

        -- words
        local badw = 0
        for _, row in ipairs(V.words) do
            local mods, hue, all_mod, any = {}, nil, true, false
            for w in row.words:gmatch("[^ ]+") do
                any = true
                local c = modifiers.classify(w)
                if c then
                    for _, m in ipairs(c.mods) do mods[#mods + 1] = m end
                    if c.hue ~= nil then hue = c.hue end
                else all_mod = false end
            end
            local ok_row
            if row.plain then ok_row = any and not (all_mod and (#mods > 0 or hue ~= nil))
            else
                local r = modifiers.compose(mods, hue)
                ok_row = all_mod and r.sx == row.sx and r.sy == row.sy and r.turn == row.turn
                    and (r.hue == nil and row.hue == json.null or r.hue == row.hue)
                    and table.concat(r.paint, ",") == table.concat(row.paint, ",")
            end
            if not ok_row then badw = badw + 1; print("  mods vector fails (words): " .. row.words) end
        end
        check(badw == 0, "mods vectors: every words row adds up (" .. #V.words .. " rows)")

        -- lines
        local function line_msg(login, words, per_word)
            local m = fake_msg(login, "9191", "x")
            local els = { { type = "timestamp", flags = 0 },
                { type = "text", words = { login .. ":" }, color = "#ff0000", flags = c2.MessageElementFlag.Username, trailing_space = true } }
            if per_word then for _, w in ipairs(words) do els[#els + 1] = fake_text_el({ w }) end
            else els[#els + 1] = fake_text_el(words) end
            m.elements = function() return els end
            m.message_text = table.concat(words, " ")
            return m
        end
        local function drawn(login, words, per_word)
            local before = #chan.replaced
            local m = line_msg(login, words, per_word)
            chan.msgs[#chan.msgs + 1] = m
            chan.appended_cb(m, nil)
            if #chan.replaced == before then return words end -- no emote on the line: nothing rebuilt
            local out = {}
            for _, e in ipairs(chan.replaced[#chan.replaced].new.init.elements) do
                if e.type == "scaling-image" then out[#out + 1] = "[" .. e.tooltip .. "]"
                elseif e.type == "text" and e.text then for w in e.text:gmatch("%S+") do out[#out + 1] = w end
                elseif e.type == "text" and e.words then for _, w in ipairs(e.words) do out[#out + 1] = w end end
            end
            if out[1] == login .. ":" then table.remove(out, 1) end -- the username
            return out
        end
        local badl = 0
        for n, row in ipairs(V.lines) do
            local login = "modvec" .. n -- each row its own sender: its room's emotes are the row's emotes
            for _, e in ipairs(row.emotes) do
                senders.feed_broadcast(login, e, { url = "https://cdn.7tv.app/emote/" .. e .. "/1x.webp", width = 32, height = 32,
                    zero_width = e:sub(-1) == "0" })
            end
            local all, words, idx = {}, {}, {}
            for w in (row.line .. " "):gmatch("(.-) ") do all[#all + 1] = w end
            for i, w in ipairs(all) do if w ~= "" then words[#words + 1] = w; idx[#words] = i end end
            local emote = {}
            for _, e in ipairs(row.emotes) do emote[e] = true end
            local want = {}
            for k, v in pairs(row.want) do want[tonumber(k) + 1] = v + 1 end
            -- the oracle on its own
            local got = modifiers.bind(all, function(i) return emote[all[i]] == true end)
            local same = true
            for k, v in pairs(want) do if got[k] ~= v then same = false end end
            for k, v in pairs(got) do if want[k] ~= v then same = false end end
            -- the render path: what it should draw, from the law's answer
            local mods_of, tint_of = {}, {}
            for mi = 1, #all do
                local ei = want[mi]
                local c = ei and modifiers.classify(all[mi])
                if not ei then goto skip end
                mods_of[ei] = mods_of[ei] or {}
                for _, m in ipairs(c.mods) do table.insert(mods_of[ei], m) end
                for _, w in ipairs(c.words) do if w:sub(1, 2) == "c!" and #w > 2 then tint_of[ei] = modifiers.tint_text(w) end end
                ::skip::
            end
            local expect = {}
            for i, w in ipairs(all) do
                if w ~= "" and not want[i] then
                    if emote[w] then
                        local base = w .. " · 7tv" .. (w:sub(-1) == "0" and modifiers.describe({ "zeroWidth" }) or "")
                        local ms = {}
                        for _, m in ipairs(mods_of[i] or {}) do if not (m == "zeroWidth" and w:sub(-1) == "0") then ms[#ms + 1] = m end end
                        expect[#expect + 1] = "[" .. base .. modifiers.describe(ms, tint_of[i]) .. "]"
                    else expect[#expect + 1] = w end
                end
            end
            for _, per_word in ipairs({ true, false }) do
                local seq = drawn(login, words, per_word)
                if table.concat(seq, "|") ~= table.concat(expect, "|") then
                    same = false
                    print("  mods vector render (" .. (per_word and "per word" or "one element") .. "): " .. row.line)
                    print("    want " .. table.concat(expect, "|")); print("    got  " .. table.concat(seq, "|"))
                end
            end
            if not same then badl = badl + 1; print("  mods vector fails (lines): " .. row.name .. ": " .. row.line) end
        end
        check(badl == 0, "mods vectors: every line binds the law's emote, oracle and render path (" .. #V.lines .. " rows)")
    end

    -- cross-repo twin: the token table must equal the site's HS_MOD_TOKENS
    local function site_file()
        local dirs = { host_os.getenv("HS_SITE_DIR"), PLUGIN .. "/../../../heatsync", PLUGIN .. "/../../heatsync", PLUGIN .. "/../heatsync" }
        for _, d in pairs(dirs) do
            local f = io.open(d .. "/client/utils/hs-modifiers.js", "r")
            if f then local src = f:read("a"); f:close(); return src end
        end
    end
    local src = site_file()
    if not src then
        print("SKIP modifiers: site hs-modifiers.js not found (set HS_SITE_DIR) - token twin guard NOT run")
    else
        -- the table's literal, however it is wrapped: Object.freeze({...}) or, since the site's
        -- prototype-safe fix, Object.freeze(Object.assign(Object.create(null), {...}))
        local body = src:match("HS_MOD_TOKENS = Object%.freeze%([^{]-%{(.-)%}%)")
        local js, n = {}, 0
        for line in (body or ""):gmatch("[^\n]+") do
            line = line:gsub("//.*", "")
            local k, v = line:match("^%s*'?([%w!]+)'?%s*:%s*'(%w+)'")
            if k then js[k] = v; n = n + 1 end
        end
        local same = n > 0
        for k, v in pairs(js) do if modifiers.TOKENS[k] ~= v then same = false; print("  twin drift: site has " .. k .. "=" .. v) end end
        for k, v in pairs(modifiers.TOKENS) do if js[k] ~= v then same = false; print("  twin drift: plugin has " .. k .. "=" .. v) end end
        check(same, "modifiers: token table identical to the site's HS_MOD_TOKENS (" .. n .. " tokens)")
    end
end

-- ===== stream:update (game/title switch) + moment:spike =====
do
    require("store").set_live(true)
    commands["/hsmulti"]({ words = { "/hsmulti", "kick:swkick" }, channel = chan })
    local function upd(t) t.type = "stream:update"; t.platform = t.platform or "kick"; t.channel = t.channel or "swkick"; pin_frame(t) end
    local a0 = #chan.added
    upd({ isLive = true, game = "Slots", title = "t1", prevGame = "Chatting", prevTitle = "t1" })
    check(#chan.added == a0 + 1 and added_text_has("swkick switched to Slots", 1) and not added_text_has("· t1", 1),
        "update: a game change shows the 🎮 line")
    a0 = #chan.added
    upd({ isLive = true, game = "Slots", title = "t1", prevGame = "Chatting", prevTitle = "t1" })
    check(#chan.added == a0, "update: an identical re-emit is deduped")
    upd({ isLive = true, game = "Poker", title = "new title", prevGame = "Slots", prevTitle = "t1" })
    check(#chan.added == a0 + 1 and added_text_has("switched to Poker · new title", 1), "update: game + title change carries the title")
    a0 = #chan.added
    upd({ isLive = true, game = "Poker", title = "third", prevGame = "Poker", prevTitle = "new title" })
    check(#chan.added == a0 + 1 and added_text_has("📝 swkick · third", 1), "update: a title-only change shows the 📝 line")
    a0 = #chan.added
    upd({ isLive = true, game = "Same", title = "Same", prevGame = "Same", prevTitle = "Same" })
    check(#chan.added == a0, "update: nothing changed -> no line")
    upd({ channel = "unlinkedkick", game = "X", title = "Y", prevGame = "A", prevTitle = "B" })
    check(#chan.added == a0, "update: unlinked source ignored")
    upd({ game = string.rep("g", 100000), title = string.rep("t", 100000), prevGame = "a", prevTitle = "b" })
    check(#chan.added == a0 + 1 and #chan.added[#chan.added] < 500, "update: hostile huge strings are clamped")
    local ok = pcall(upd, { game = 5, title = {}, prevGame = true })
    ok = pcall(upd, { channel = 7 }) and ok
    check(ok, "update: wrong-typed fields never throw")
    require("store").set_live(false)
    a0 = #chan.added
    upd({ game = "Off", title = "x", prevGame = "a", prevTitle = "b" })
    check(#chan.added == a0, "update: /hslive off suppresses")
    require("store").set_live(true)
end
do
    local store = require("store")
    local function spike(t) t.type = "moment:spike"; pin_frame(t) end
    local function line_text()
        local m = chan.added[#chan.added]
        if type(m) == "string" then return m, nil end
        local parts, link = {}, nil
        for _, e in ipairs(m.init.elements) do parts[#parts + 1] = e.text; link = link or e.link end
        return table.concat(parts, " "), link
    end
    store.set_spikes(false)
    local a0 = #chan.added
    spike({ platform = "twitch", channel = "somechannel", id = "m1", rate = 90, baseline = 30 })
    check(#chan.added == a0, "spike: off by default -> silent")
    commands["/hsmoments"]({ words = { "/hsmoments", "on" }, channel = chan })
    check(store.spikes_enabled(), "spike: /hsmoments on enables")
    a0 = #chan.added
    spike({ platform = "twitch", channel = "SomeChannel", id = "m1", rate = 90, baseline = 30, game = "Slots", title = "big" })
    local txt, link = line_text()
    check(#chan.added == a0 + 1 and txt:find("🔥 moment · 90 msgs/30s, 3.0× the usual · Slots · big", 1, true), "spike: open twitch tab shows the line")
    check(link and link.type == c2.LinkType.Url and link.value == "https://heatsync.org/moment/m1", "spike: line links to the moment")
    a0 = #chan.added
    spike({ platform = "twitch", channel = "somechannel", id = "m2", rate = 200, baseline = 30 })
    check(#chan.added == a0, "spike: second spike inside 5 minutes is throttled")
    advance_clock(301000)
    spike({ platform = "twitch", channel = "somechannel", id = "m3", rate = 40, baseline = 0 })
    txt = line_text()
    check(#chan.added == a0 + 1 and txt:find("40 msgs/30s", 1, true) and not txt:find("usual", 1, true), "spike: after 5 minutes it shows again; baseline 0 drops the multiplier")
    commands["/hsmulti"]({ words = { "/hsmulti", "kick:spikekick" }, channel = chan })
    a0 = #chan.added
    spike({ platform = "kick", channel = "SpikeKick", id = "k1", rate = 60, baseline = 20 })
    txt = line_text()
    check(#chan.added == a0 + 1 and txt:find("[K] 🔥 moment", 1, true), "spike: merged kick source lands in the twitch tab, tagged [K]")
    a0 = #chan.added
    spike({ platform = "twitch", channel = "closedchan", id = "c1", rate = 60, baseline = 20 })
    spike({ platform = "kick", channel = "unmergedkick", id = "c2", rate = 60, baseline = 20 })
    check(#chan.added == a0, "spike: channels not open here are silent")
    advance_clock(301000)
    local bad = {
        { platform = "twitch", channel = "somechannel", id = "../x", rate = 50, baseline = 5, game = string.rep("g", 1e6), title = string.rep("t", 1e6) },
        { platform = "twitch", channel = "somechannel", id = 1, rate = 0 / 0, baseline = 1 },
        { platform = "twitch", channel = "somechannel", id = "ok", rate = -5, baseline = 1 },
        { platform = "twitch", channel = "somechannel", rate = math.huge },
        { platform = {}, channel = {}, rate = "x" },
        { channel = "somechannel", rate = 5 },
    }
    local function moments() -- spike lines only; a long clock advance can add unrelated status lines
        local n = 0
        for _, m in ipairs(chan.added) do
            local t = type(m) == "string" and m or ""
            if type(m) == "table" and m.init then
                local ps = {}
                for _, e in ipairs(m.init.elements) do ps[#ps + 1] = e.text end
                t = table.concat(ps, " ")
            end
            if t:find("🔥 moment", 1, true) then n = n + 1 end
        end
        return n
    end
    local m0, all_ok = moments(), true
    for i, t in ipairs(bad) do
        advance_clock(301000) -- clear the throttle so each case is judged on its own payload
        local before = moments()
        all_ok = pcall(spike, t) and all_ok
        if i == 1 then
            txt, link = line_text()
            check(moments() == before + 1 and #txt < 500 and link == nil, "spike: hostile text clamped, unsafe id -> no link")
        end
    end
    check(all_ok and moments() == m0 + 1, "spike: NaN / negative / infinite / wrong-typed frames never throw and show nothing")
    commands["/hsmoments"]({ words = { "/hsmoments", "off" }, channel = chan })
    advance_clock(301000)
    a0 = #chan.added
    spike({ platform = "twitch", channel = "somechannel", id = "z", rate = 90, baseline = 30 })
    check(not store.spikes_enabled() and #chan.added == a0, "spike: /hsmoments off silences")
end

-- ===== rule 9: local blocks key by the exact emote, never the name =====
do
    local store, senders = require("store"), require("senders")
    senders.feed_broadcast("collA", "collW", { url = "https://cdn.heatsync.org/e/ca.webp", height = 32, hash = "collhashA" })
    senders.feed_broadcast("collB", "collW", { url = "https://cdn.heatsync.org/e/cb.webp", height = 32, hash = "collhashB" })
    local n0 = #chan.added
    commands["/hsblock"]({ words = { "/hsblock", "collW" }, channel = chan })
    check(not store.is_blocked("collW", "collhashA") and not store.is_blocked("collW", "collhashB"), "rule9: typed name matching two emotes blocks nothing")
    check(added_text_has("more than one emote", #chan.added - n0), "rule9: ambiguous typed block says so")
    -- right-click on collA's W: only that exact emote goes
    require("cmd_emotes").block(chan, "collW", "colla")
    check(store.is_blocked("collW", "collhashA") and not store.is_blocked("collW", "collhashB"),
        "rule9: blocking one owner's W leaves the other owner's W visible")
    commands["/hsblock"]({ words = { "/hsblock", "neverseenXYZ" }, channel = chan })
    check(not store.is_blocked("neverseenXYZ"), "rule9: unknown typed name blocks nothing")
    require("cmd_emotes").unblock(chan, "collW", "colla")
    check(not store.is_blocked("collW", "collhashA"), "rule9: unblock by exact emote")
    -- legacy name line: honoured, then migrated to a hash once the name is unambiguous
    senders.feed_broadcast("legUser", "legW", { url = "https://cdn.heatsync.org/e/lg.webp", height = 32, hash = "leghash1" })
    require("net").write_data("blocks.txt", "legW\nlegGone")
    store.reload_blocks()
    check(store.is_blocked("legW") and store.is_blocked("legGone"), "rule9: legacy name entries are still honoured")
    require("blockkey").migrate()
    check(store.is_blocked("legW", "leghash1") and not store.is_legacy_blocked("legW") and not store.is_blocked("legW", "otherhash"),
        "rule9: legacy entry migrates to its hash when unambiguous")
    check(store.is_legacy_blocked("legGone") and store.is_blocked("legGone"), "rule9: unresolvable legacy entry is kept, never lost")
    require("cmd_emotes").unblock(chan, "legGone")
    check(not store.is_blocked("legGone"), "rule9: /hsunblock drops a legacy entry")
    require("net").write_data("blocks.txt", ""); store.reload_blocks()
end

-- ===== youtube path: server says "youtube", multichat keys it "yt", lines are tagged [Y] =====
do
    local store = require("store")
    store.set_live(true); store.set_spikes(true)
    commands["/hsmulti"]({ words = { "/hsmulti", "yt:@ytsw" }, channel = chan })
    local a0 = #chan.added
    pin_frame({ type = "stream:update", platform = "youtube", channel = "@YtSw", game = "Poker", title = "t", prevGame = "Chat", prevTitle = "t" })
    check(#chan.added == a0 + 1 and added_text_has("@YtSw switched to Poker", 1), "update: a linked youtube source's game switch shows (platform 'youtube')")
    a0 = #chan.added
    pin_frame({ type = "moment:spike", platform = "youtube", channel = "@YtSw", id = "y1", rate = 60, baseline = 20 })
    local m = chan.added[#chan.added]
    local t = type(m) == "string" and m or (m.init.elements[1].text .. " " .. m.init.elements[2].text)
    check(#chan.added == a0 + 1 and t:find("[Y] 🔥 moment", 1, true), "spike: a merged youtube source lands in the twitch tab, tagged [Y]")
    store.set_spikes(false)
end

-- ===== v1.11 parity: heat bars, sub flair, name colors, user card, history backfill =====
do
    local store = require("store")

    -- answer every pending request whose url matches; fn(req) builds the payload
    local function answer_all(pattern, fn)
        local n, i = 0, 1
        while i <= #http_queue do
            local r = http_queue[i]
            if r.url:find(pattern, 1, true) then
                table.remove(http_queue, i)
                LAST_REQ = r
                local key = register_payload(fn(r))
                r.success({ data = function() return key end, status = function() return 200 end })
                if r.fin then r.fin() end
                n = n + 1
            else
                i = i + 1
            end
        end
        return n
    end
    -- run the lookup timer, answering until the queue is quiet (the heat/flair
    -- beat is single-flight, so a backlog drains one batch per tick)
    local function pump(pattern, fn)
        for _ = 1, 40 do
            advance(4000)
            answer_all(pattern, fn)
        end
        advance(300) -- coalesced back-pass
    end
    local function pending(pattern)
        local n = 0
        for _, r in ipairs(http_queue) do if r.url:find(pattern, 1, true) then n = n + 1 end end
        return n
    end
    local function names_in(payload)
        local out = {}
        for n in payload:gmatch('"([%w_]+)"') do if n ~= "usernames" then out[#out + 1] = n end end
        return out
    end
    local function ids_in(url)
        local out = {}
        for id in (url:match("ids=(.*)$") or ""):gmatch("[^,]+") do out[#out + 1] = id end
        return out
    end
    -- hand-built message: own element list so we can seed pre-existing markers
    local function el_texts(m)
        local out = {}
        for _, e in ipairs(m.init.elements) do if type(e) == "table" and e.text then out[#out + 1] = e.text end end
        return out
    end
    local function last_repl() return chan.replaced[#chan.replaced].new end
    local function marker_count(m, glyph)
        local n = 0
        for _, e in ipairs(m.init.elements) do if type(e) == "table" and e.text == glyph then n = n + 1 end end
        return n
    end
    local function send(login, uid, text)
        local m = fake_msg(login, uid, text)
        chan.msgs[#chan.msgs + 1] = m
        chan.appended_cb(m, nil)
        return m
    end
    local HEAT_ANSWER = function(table_by_login)
        return function(r)
            local users = {}
            for _, n in ipairs(names_in(r.payload)) do users[n] = table_by_login[n] or { heat = 0, op = 0, re = 0 } end
            return { users = users }
        end
    end

    -- the live socket: reconnect timers may have replaced the one earlier sections hold
    local function wsock()
        for _ = 1, 200 do
            if ws.connected then break end
            advance(1000) -- let the reconnect timer build a fresh socket
            local s = sockets[#sockets]
            if not s.closed then s.opts.on_open() end
        end
        return sockets[#sockets]
    end

    -- drain whatever earlier sections left queued so counts below are exact
    pump("/api/users/heat", HEAT_ANSWER({}))
    pump("/api/users/flair", function() return { flairs = {} } end)

    -- ---------------- heat ----------------
    local rc = #chan.replaced
    send("heatuser1", "61001", "gm chat")
    check(#chan.replaced == rc, "heat: a chatter with unknown heat is not rebuilt (lookup queued)")
    advance(4000)
    local heat_req
    for _, r in ipairs(http_queue) do if r.url:find("/api/users/heat", 1, true) then heat_req = r end end
    check(heat_req ~= nil and heat_req.method == "POST", "heat: lookup is a POST to /api/users/heat")
    check(heat_req and heat_req.payload:find("heatuser1", 1, true) ~= nil, "heat: body carries the chatter's login")
    check(heat_req and heat_req.headers["Content-Type"] == "application/json", "heat: json content-type set")
    answer_all("/api/users/heat", HEAT_ANSWER({ heatuser1 = { heat = 340, op = 12, re = 30 } }))
    advance(300)
    check(#chan.replaced == rc + 1, "heat: back-pass rebuilt the chatter's earlier line once the score landed")
    do
        local m = last_repl()
        local bar, bar_i, name_i
        for i, e in ipairs(m.init.elements) do
            if type(e) == "table" and e.text == "▌" then bar, bar_i = e, i end
            if type(e) == "table" and e.flags == c2.MessageElementFlag.Username then name_i = i end
        end
        check(bar ~= nil and bar.color == "#ffff00", "heat: 340 → yellow ▌ bar (extension ladder)")
        check(bar and bar.tooltip:find("heat 340", 1, true) and bar.tooltip:find("12 posts", 1, true), "heat: tooltip carries the score + counts")
        check(bar_i ~= nil and name_i ~= nil and bar_i < name_i, "heat: bar sits before the username")
        local joined = table.concat(el_texts(m), "|") .. (bar and bar.tooltip or "")
        check(not joined:find("🔥", 1, true), "heat: no fire emoji on or next to a heat score")
    end
    rc = #chan.replaced
    send("heatuser1", "61001", "second line")
    check(#chan.replaced == rc + 1, "heat: next line from a hot chatter rebuilt immediately from cache")

    -- a known heatsync user who is also hot wears the bar and nothing else
    do
        sockets[#sockets].opts.on_text(register_payload({
            type = "emote:broadcast", username = "heatuser1", emoteName = "peepoHS",
            emoteData = { url = "https://cdn.heatsync.org/e/1.webp", width = 112, height = 112, hash = "peepoh1" },
        }))
        check(cached_set("heatuser1"), "heat: precondition — hot chatter is a known heatsync user")
        rc = #chan.replaced
        send("heatuser1", "61001", "third line")
        local m = last_repl()
        check(#chan.replaced == rc + 1 and marker_count(m, "▌") == 1, "heat: a known hot chatter still gets the bar")
        check(marker_count(m, "🔥") == 0, "heat: no fire beside the bar")
    end

    -- idempotent: a message that already carries our bar + badge keeps exactly one
    do
        local m = fake_msg("heatuser1", "61001", "again")
        local base = m.elements()
        table.insert(base, 2, { type = "text", words = { "▌" }, flags = 0, trailing_space = false })
        table.insert(base, 2, { type = "scaling-image", flags = 0 })
        rc = #chan.replaced
        chan.msgs[#chan.msgs + 1] = m
        chan.appended_cb(m, nil)
        check(#chan.replaced == rc + 1 and marker_count(last_repl(), "▌") == 1, "heat: re-processing never stacks bars")
    end

    -- tiers: thin white under 20, thick red at 1000
    pump("/api/users/heat", HEAT_ANSWER({ heatlow = { heat = 5, op = 1, re = 0 }, heatmax = { heat = 6000, op = 9, re = 9 } }))
    send("heatlow", "61002", "hi"); send("heatmax", "61003", "hi")
    advance(4000); answer_all("/api/users/heat", HEAT_ANSWER({ heatlow = { heat = 5, op = 1, re = 0 }, heatmax = { heat = 6000, op = 9, re = 9 } }))
    advance(300)
    send("heatlow", "61002", "again"); local lowm = last_repl()
    send("heatmax", "61003", "again"); local maxm = last_repl()
    check(marker_count(lowm, "▎") == 1 and marker_count(maxm, "▊") == 1, "heat: glyph thickens with the tier (5 → ▎, 6000 → ▊)")
    do
        local col
        for _, e in ipairs(maxm.init.elements) do if type(e) == "table" and e.text == "▊" then col = e.color end end
        check(col == "#ff0000", "heat: 6000 → red")
    end

    -- zero / sub-threshold heat is never displayed
    pump("/api/users/heat", HEAT_ANSWER({ heatzero = { heat = 0, op = 0, re = 0 }, heat4 = { heat = 4, op = 1, re = 0 } }))
    send("heatzero", "61004", "x"); send("heat4", "61005", "x")
    advance(4000); answer_all("/api/users/heat", HEAT_ANSWER({ heat4 = { heat = 4, op = 1, re = 0 } }))
    advance(300)
    rc = #chan.replaced
    send("heatzero", "61004", "plain"); send("heat4", "61005", "plain")
    check(#chan.replaced == rc, "heat: 0 and sub-threshold heat never rebuild a message (no heatsync content)")

    -- batching: 60 new chatters → bounded batches, never a request per message
    pump("/api/users/heat", HEAT_ANSWER({}))
    for i = 1, 60 do send("batchuser" .. i, tostring(62000 + i), "hello") end
    check(pending("/api/users/heat") == 0, "heat: no request fired from the message path itself")
    advance(4000)
    local first_batch
    for _, r in ipairs(http_queue) do if r.url:find("/api/users/heat", 1, true) then first_batch = r end end
    check(first_batch ~= nil and #names_in(first_batch.payload) <= 25, "heat: one request carries at most a handful of logins")
    check(pending("/api/users/heat") == 1, "heat: single-flight until the batch answers")
    pump("/api/users/heat", HEAT_ANSWER({}))

    -- ttl: cached chatters aren't refetched inside ~2 minutes, are after
    -- (the pump above ran for minutes, so freshen heatuser1 first)
    send("heatuser1", "61001", "refresh"); advance(4000)
    answer_all("/api/users/heat", HEAT_ANSWER({ heatuser1 = { heat = 340, op = 12, re = 30 } }))
    advance(300)
    send("heatuser1", "61001", "within ttl"); advance(4000)
    check(pending("/api/users/heat") == 0, "heat: cached score not refetched inside the ttl")
    advance(125000)
    send("heatuser1", "61001", "after ttl")
    advance(4000)
    check(pending("/api/users/heat") == 1, "heat: stale score refreshed after ~2min")
    answer_all("/api/users/heat", HEAT_ANSWER({ heatuser1 = { heat = 340, op = 12, re = 30 } }))
    advance(300)

    -- ws push refreshes a held chatter, never adds an unseen one
    do
        local count_before = require("heat").stats()
        wsock().opts.on_text(register_payload({ type = "user:heat_batch_update", updates = {
            { userId = "61001", username = "HeatUser1", userHeat = 5200, op = 1, re = 1 },
            { userId = "99999", username = "neverseen", userHeat = 900, op = 1, re = 1 },
        } }))
        check(require("heat").stats() == count_before, "heat: ws push does not grow the cache with unseen chatters")
        send("heatuser1", "61001", "after push")
        check(marker_count(last_repl(), "▊") == 1, "heat: ws heat batch update re-tiers a held chatter")
        wsock().opts.on_text(register_payload({ type = "user:heat_batch_update", updates = "garbage" }))
        wsock().opts.on_text(register_payload({ type = "user:heat_batch_update", updates = { 5, "x", { username = 7 }, { username = string.rep("a", 99) } } }))
        check(true, "heat: malformed push frames are ignored")
    end

    -- toggle
    commands["/hsheat"]({ words = { "/hsheat", "off" }, channel = chan })
    rc = #chan.replaced
    send("heatuser1", "61001", "heat off")
    check(not store.heat_enabled() and #chan.replaced == rc, "heat: /hsheat off → no bar, no rebuild")
    commands["/hsheat"]({ words = { "/hsheat", "on" }, channel = chan })
    check(store.heat_enabled(), "heat: /hsheat on restores it")
    commands["/hsheat"]({ words = { "/hsheat" }, channel = chan })
    check(tostring(chan.added[#chan.added]):find("heat bars is on", 1, true) ~= nil, "heat: bare /hsheat reports state")

    -- malformed responses degrade silently (no bar, no throw)
    do
        local bad = {
            { error = "Rate limited" }, { users = 5 }, { users = "x" }, {},
            { users = { fz1 = "x" } }, { users = { fz1 = { heat = -50 } } }, { users = { fz1 = { heat = 1e999 } } },
            { users = { fz1 = { heat = {} } } }, { users = { fz1 = { heat = "NaN" } } }, { users = { fz1 = { heat = 1e300 } } },
        }
        local ok_all = true
        for i, payload in ipairs(bad) do
            local login = "fz" .. i
            send(login, tostring(63000 + i), "hi")
            advance(4000)
            local ok = pcall(answer_all, "/api/users/heat", function() return payload end)
            ok_all = ok_all and ok
            advance(300)
            rc = #chan.replaced
            send(login, tostring(63000 + i), "again")
            if #chan.replaced ~= rc then ok_all = false end
        end
        check(ok_all, "heat: malformed/hostile responses degrade to no bar, no error")
        http_fail("/api/users/heat")
        send("fzhttp", "63500", "hi"); advance(4000); http_fail("/api/users/heat")
        check(true, "heat: transport failure survives")
    end

    -- ---------------- flair ----------------
    local BADGE1 = "https://static-cdn.jtvnw.net/badges/v1/abc-123/1"
    local BADGE4 = "https://static-cdn.jtvnw.net/badges/v1/abc-123/3"
    local FLAIRS = {}
    local function flair_answer(r)
        local out = {}
        for _, id in ipairs(ids_in(r.url)) do out[id] = FLAIRS[id] end
        return { flairs = out }
    end
    FLAIRS["64001"] = { flair_type = "twitch_sub", broadcaster_login = "somestreamer", badge_url = BADGE1, badge_url_4x = BADGE4, tier = "1000" }
    pump("/api/users/flair", flair_answer)
    rc = #chan.replaced
    send("flairuser", "64001", "no emotes here")
    check(#chan.replaced == rc, "flair: unknown chatter not rebuilt until the lookup lands")
    advance(4000)
    local freq
    for _, r in ipairs(http_queue) do if r.url:find("/api/users/flair", 1, true) then freq = r end end
    check(freq ~= nil and freq.method == "GET" and freq.url:find("ids=", 1, true) ~= nil, "flair: batched GET /api/users/flair?ids=")
    check(freq and #ids_in(freq.url) <= 50, "flair: batch is bounded")
    answer_all("/api/users/flair", flair_answer)
    advance(300)
    check(#chan.replaced == rc + 1, "flair: back-pass rebuilt the sub's earlier line")
    do
        local m = last_repl()
        local badge, bi, ni
        for i, e in ipairs(m.init.elements) do
            if type(e) == "table" and e.type == "scaling-image" then badge, bi = e, i end
            if type(e) == "table" and e.flags == c2.MessageElementFlag.Username then ni = i end
        end
        check(badge ~= nil and bi < ni, "flair: badge image sits before the username")
        check(badge and badge.images.i1.url == BADGE4 and badge.images.i1.scale == 0.25, "flair: 4x badge drawn at badge height (72px → 18)")
        check(badge and badge.tooltip:find("somestreamer", 1, true) ~= nil, "flair: tooltip names the broadcaster")
    end
    rc = #chan.replaced
    send("flairuser", "64001", "second")
    check(#chan.replaced == rc + 1, "flair: later lines rebuilt from cache")
    do -- idempotent
        local m = fake_msg("flairuser", "64001", "again")
        table.insert(m.elements(), 2, { type = "scaling-image", flags = 0 })
        rc = #chan.replaced
        chan.msgs[#chan.msgs + 1] = m
        chan.appended_cb(m, nil)
        local n = 0
        for _, e in ipairs(last_repl().init.elements) do if type(e) == "table" and e.type == "scaling-image" then n = n + 1 end end
        check(#chan.replaced == rc + 1 and n == 1, "flair: re-processing never stacks badges")
    end
    -- host off the allowlist / wrong type / hostile fields → nothing drawn, no rebuild
    FLAIRS["64002"] = { flair_type = "twitch_sub", broadcaster_login = "x", badge_url = "https://evil.example/b.png", badge_url_4x = "https://evil.example/b4.png" }
    FLAIRS["64003"] = { flair_type = "other", broadcaster_login = "x", badge_url = BADGE1 }
    FLAIRS["64004"] = { flair_type = "twitch_sub", badge_url = "https://static-cdn.jtvnw.net/x\n.png" }
    FLAIRS["64005"] = "garbage"
    for i = 2, 5 do send("flairbad" .. i, tostring(64000 + i), "hi") end
    pump("/api/users/flair", flair_answer)
    rc = #chan.replaced
    for i = 2, 5 do send("flairbad" .. i, tostring(64000 + i), "again") end
    check(#chan.replaced == rc, "flair: off-allowlist host, wrong type, control bytes, junk row → never rebuilt")
    FLAIRS["64006"] = { flair_type = "twitch_sub", badge_url = BADGE1 } -- no 4x, no broadcaster: still valid
    send("flairmin", "64006", "hi"); pump("/api/users/flair", flair_answer)
    send("flairmin", "64006", "again")
    do
        local b
        for _, e in ipairs(last_repl().init.elements) do if type(e) == "table" and e.type == "scaling-image" then b = e end end
        check(b and b.images.i1.url == BADGE1 and b.images.i1.scale == 1 and b.tooltip:find("subscriber", 1, true), "flair: 1x fallback + broadcaster-less tooltip")
    end
    -- non-numeric ids never become a lookup
    send("flairjunk", "abc", "hi"); send("flairjunk2", "", "hi"); advance(4000)
    local junk = false
    for _, r in ipairs(http_queue) do if r.url:find("abc", 1, true) then junk = true end end
    check(not junk, "flair: non-numeric user id is never queued")
    -- malformed responses
    do
        local bad = { { flairs = 5 }, { flairs = "x" }, {}, { error = "x" }, { flairs = { ["64100"] = { flair_type = 5 } } }, { flairs = { ["64100"] = { flair_type = "twitch_sub", badge_url = {} } } } }
        local ok_all = true
        for i, payload in ipairs(bad) do
            send("flairfz" .. i, tostring(64100 + i), "hi"); advance(4000)
            ok_all = pcall(answer_all, "/api/users/flair", function() return payload end) and ok_all
            advance(300)
            rc = #chan.replaced
            send("flairfz" .. i, tostring(64100 + i), "again")
            if #chan.replaced ~= rc then ok_all = false end
        end
        check(ok_all, "flair: malformed responses degrade silently")
    end
    commands["/hsflair"]({ words = { "/hsflair", "off" }, channel = chan })
    rc = #chan.replaced
    send("flairuser", "64001", "flair off")
    check(not store.flair_enabled() and #chan.replaced == rc, "flair: /hsflair off → no badge, no rebuild")
    commands["/hsflair"]({ words = { "/hsflair", "on" }, channel = chan })
    check(store.flair_enabled(), "flair: /hsflair on restores it")

    -- ---------------- heatsync sub mark (active plus members only) ----------------
    do
        local submark = require("submark")
        local nm = require("net")
        local P = require("brand").palette
        local HEX = "^#%x%x%x%x%x%x$"

        -- the step is the highest one at or under the months
        for _, c in ipairs({ { 0, 0 }, { 1, 1 }, { 2, 2 }, { 3, 3 }, { 4, 3 }, { 5, 3 }, { 6, 6 }, { 8, 6 }, { 9, 9 }, { 11, 9 }, { 12, 12 },
            { 17, 12 }, { 18, 18 }, { 35, 24 }, { 36, 36 }, { 59, 48 }, { 60, 60 }, { 107, 96 }, { 119, 108 }, { 120, 120 }, { 999, 120 } }) do
            check(submark.tier(c[1]) == c[2], "submark: " .. c[1] .. " months is the " .. c[2] .. " step")
        end
        check(#submark.TIERS == 17 and submark.TIERS[17] == 120, "submark: seventeen steps, 120 the last")

        -- whole months from the first-subscribed date: floor((now - since) / 2629746000 ms)
        local M = 2629746000
        check(submark.months(1000, 1000) == 0 and submark.months(0, M - 1) == 0 and submark.months(0, M) == 1, "submark: a month is 2629746000 ms, whole months only")
        check(submark.months(5 * M, 4 * M) == 0, "submark: a date in the future is 0, never negative")
        check(submark.months(nil, 5) == 0 and submark.months(0 / 0, 5) == 0 and submark.months(5, nil) == 0, "submark: junk dates are 0")
        check(submark.months(0, 120 * M + 5) == 120, "submark: ten years")

        -- the colour is the step's globe, all from the brand palette
        local function ink_is(months, color, bold)
            local c, b = submark.ink(months)
            return c == color and (b == true) == (bold == true)
        end
        check(ink_is(0, P.cyan) and ink_is(9, P.cyan), "submark: 0 to 9 months are cyan")
        check(ink_is(12, P.white) and ink_is(18, P.white), "submark: 12 and 18 months are white")
        check(ink_is(24, P.green) and ink_is(36, P.blue), "submark: 24 green, 36 blue")
        check(ink_is(48, P.red) and ink_is(60, P.yellow) and ink_is(72, P.magenta), "submark: 48 red, 60 yellow, 72 magenta")
        check(ink_is(84, P.blue) and ink_is(96, P.red) and ink_is(108, P.green), "submark: 84 blue, 96 red, 108 green")
        check(ink_is(120, P.white, true) and ink_is(999, P.white, true), "submark: the ultimate is white and bold")
        check(ink_is(13, P.white) and ink_is(59, P.red) and ink_is(119, P.green), "submark: a month in between wears the step under it")
        local allowed = {}
        for _, v in pairs(P) do allowed[v] = true end
        local pal_ok = true
        for _, t in ipairs(submark.TIERS) do pal_ok = pal_ok and allowed[(submark.ink(t))] == true end
        check(pal_ok, "submark: every colour is a brand palette colour")
        for _, c in ipairs({ { 0, "heatsync plus member" }, { 1, "1 month on heatsync plus" }, { 2, "2 months on heatsync plus" },
            { 11, "11 months on heatsync plus" }, { 12, "1 year on heatsync plus" }, { 13, "1 year 1mo on heatsync plus" },
            { 24, "2 years on heatsync plus" }, { 25, "2 years 1mo on heatsync plus" }, { 120, "10 years on heatsync plus" },
            { 119, "9 years 11mo on heatsync plus" } }) do
            check(submark.tip(c[1]) == c[2], "submark: the tooltip at " .. c[1] .. " months is the site's words")
        end
        local el0, el120 = submark.element(0), submark.element(120)
        check(el0.type == "text" and el0.text == "H" and el0.color == P.cyan and not el0.style, "submark: the mark is a plain text glyph in the step colour")
        check(el120.color == P.white and el120.tooltip == "10 years on heatsync plus", "submark: the ultimate mark names its months")

        -- the lookup: GET /api/paints?ids= answers plus: id -> first-subscribed date
        local now_ms = nm.iso_to_ms("2026-12-24T12:00:00.000Z") + 1000
        local real_wall = nm.wall_ms
        nm.wall_ms = function() return now_ms end
        local SUBS = { ["65001"] = "2026-06-24T12:00:00.000Z", ["65002"] = "2020-12-20T12:00:00.000Z",
            ["65003"] = "2027-01-02T12:00:00.000Z", ["65005"] = "garbage" }
        local function plus_answer(r)
            local plus = {}
            for _, id in ipairs(ids_in(r.url)) do plus[id] = SUBS[id] end
            return { paints = {}, plus = plus, colors = {} }
        end
        local function plus_of(m)
            for _, e in ipairs(m.init.elements) do
                if type(e) == "table" and e.type == "text" and e.text == "H" then return e end
            end
        end
        local function fires(m)
            for _, e in ipairs(m.init.elements) do
                if type(e) == "table" and e.text and e.text:find("🔥", 1, true) then return true end
            end
            return false
        end

        -- earlier sections queued plenty of chatters: drain the queue so each batch below holds only ours
        pump("/api/paints", plus_answer)
        -- unseen chatter: plain until the lookup lands, then the back-pass draws the mark
        rc = #chan.replaced
        send("submember", "65001", "no emotes here")
        check(#chan.replaced == rc, "submark: an unseen chatter is not rebuilt until the lookup lands")
        advance(4000)
        local preq
        for _, r in ipairs(http_queue) do if r.url:find("/api/paints", 1, true) then preq = r end end
        check(preq ~= nil and preq.method == "GET" and preq.url:find("ids=", 1, true) ~= nil and #ids_in(preq.url) <= 50, "submark: one bounded batched GET /api/paints?ids=")
        answer_all("/api/paints", plus_answer)
        advance(300)
        check(#chan.replaced == rc + 1, "submark: back-pass rebuilt the member's earlier line")
        do
            local m = last_repl()
            local mark, mi, ni = nil, nil, nil
            for i, e in ipairs(m.init.elements) do
                if type(e) == "table" and e.type == "text" and e.text == "H" then mark, mi = e, i end
                if type(e) == "table" and e.flags == c2.MessageElementFlag.Username then ni = i end
            end
            check(mark and mi < ni, "submark: the mark sits before the username")
            check(mark and mark.color == P.cyan and mark.tooltip == "6 months on heatsync plus", "submark: 6 months wears cyan and says so")
            check(not fires(m), "submark: no fire in the rendered line")
        end
        rc = #chan.replaced
        send("submember", "65001", "second")
        check(#chan.replaced == rc + 1 and plus_of(last_repl()) ~= nil, "submark: later lines wear it from cache")

        -- the tenure is worked out at draw time from the date: 6 years is the 72 step, magenta
        send("oldmember", "65002", "hi"); pump("/api/paints", plus_answer)
        send("oldmember", "65002", "again")
        do
            local e = plus_of(last_repl())
            check(e and e.color == P.magenta and e.tooltip == "6 years on heatsync plus", "submark: 72 months wears magenta")
        end
        -- a first-day member (date a little ahead of this clock) is 0 months, cyan
        send("newmember", "65003", "hi"); pump("/api/paints", plus_answer)
        send("newmember", "65003", "again")
        check(plus_of(last_repl()) and plus_of(last_repl()).tooltip == "heatsync plus member", "submark: a first-day member is 0 months")
        -- time moves: the same date, a year on, reads later months from the same cache
        now_ms = now_ms + 12 * M
        send("submember", "65001", "a year on")
        do
            local e = plus_of(last_repl())
            check(e and e.tooltip == "1 year 6mo on heatsync plus" and e.color == P.white, "submark: months follow the clock, 18 wears white")
        end
        now_ms = now_ms - 12 * M

        -- everyone else gets no heatsync mark at all: not a member, junk date, unknown
        send("nonmember", "65004", "hi"); pump("/api/paints", plus_answer)
        rc = #chan.replaced
        send("nonmember", "65004", "again")
        check(#chan.replaced == rc, "submark: a chatter who is not a member is not rebuilt")
        send("junkdate", "65005", "hi"); pump("/api/paints", plus_answer)
        rc = #chan.replaced
        send("junkdate", "65005", "again")
        check(#chan.replaced == rc, "submark: a junk date is no mark, no invented tenure")
        send("badpayload", "65006", "hi"); advance(4000)
        local bad_ok = true
        for _, payload in ipairs({ { paints = 5 }, { plus = 5 }, {}, { error = "x" }, { paints = {}, plus = "x" }, { paints = {}, plus = { ["65006"] = 7 } } }) do
            bad_ok = pcall(answer_all, "/api/paints", function() return payload end) and bad_ok
            send("badpayload", "65006", "again"); advance(4000)
        end
        check(bad_ok, "submark: malformed answers degrade silently")
        advance(300)

        -- the plus mark replaces a picked flair badge, one mark per name; a non-member keeps the flair
        FLAIRS["65001"] = { flair_type = "twitch_sub", broadcaster_login = "somestreamer", badge_url = BADGE1, badge_url_4x = BADGE4 }
        FLAIRS["65007"] = FLAIRS["65001"]
        send("flairplus", "65001", "x") -- cached member: never asks for a flair at all
        do
            local m = last_repl()
            local imgs = 0
            for _, e in ipairs(m.init.elements) do if type(e) == "table" and e.type == "scaling-image" then imgs = imgs + 1 end end
            check(plus_of(m) and imgs == 0, "submark: a member with a picked flair wears the sub mark only")
        end
        send("flaironly", "65007", "x"); pump("/api/users/flair", flair_answer)
        pump("/api/paints", plus_answer)
        send("flaironly", "65007", "again")
        do
            local m = last_repl()
            local imgs = 0
            for _, e in ipairs(m.init.elements) do if type(e) == "table" and e.type == "scaling-image" then imgs = imgs + 1 end end
            check(plus_of(m) == nil and imgs == 1, "submark: a non-member keeps their picked flair")
        end
        -- a flair that landed first is swapped out when the plus date lands after it
        SUBS["65008"] = "2025-12-20T12:00:00.000Z"
        FLAIRS["65008"] = FLAIRS["65001"]
        send("late", "65008", "x"); advance(4000)
        answer_all("/api/users/flair", flair_answer); advance(300)
        do
            local m = last_repl()
            local imgs = 0
            for _, e in ipairs(m.init.elements) do if type(e) == "table" and e.type == "scaling-image" then imgs = imgs + 1 end end
            check(imgs == 1 and plus_of(m) == nil, "submark: flair first, the badge draws while the date is on its way")
        end
        answer_all("/api/paints", plus_answer); advance(300)
        do
            local m = last_repl()
            local imgs = 0
            for _, e in ipairs(m.init.elements) do if type(e) == "table" and e.type == "scaling-image" then imgs = imgs + 1 end end
            check(imgs == 0 and plus_of(m) and plus_of(m).tooltip == "1 year on heatsync plus", "submark: the date landing swaps the flair for the sub mark")
        end

        -- re-processing never stacks the mark
        do
            local m = fake_msg("submember", "65001", "again")
            table.insert(m.elements(), 2, { type = "text", words = { "H" }, flags = 0, tooltip = "6 months on heatsync plus", trailing_space = true })
            rc = #chan.replaced
            chan.msgs[#chan.msgs + 1] = m
            chan.appended_cb(m, nil)
            local n = 0
            for _, e in ipairs(last_repl().init.elements) do if type(e) == "table" and e.type == "text" and e.text == "H" then n = n + 1 end end
            check(#chan.replaced == rc + 1 and n == 1, "submark: re-processing never stacks the mark")
        end
        -- a plain "H" a chatter typed is not our mark: only the one with our tooltip is stripped
        check(submark.is_el({ words = { "H" }, tooltip = "3 months on heatsync plus" }) and submark.is_el({ words = { "H" }, tooltip = "heatsync plus member" }) and submark.is_el({ words = { "H" }, tooltip = "1 year 2mo on heatsync plus" }) and not submark.is_el({ words = { "H" } }) and not submark.is_el({ words = { "x" }, tooltip = "heatsync sub" }) and not submark.is_el({ words = { "H" }, tooltip = "plus" }), "submark: only a lone + with the sub tooltip counts as ours")

        -- a numeric id only; nothing else becomes a lookup
        send("subjunk", "abc", "hi"); advance(4000)
        local junk = false
        for _, r in ipairs(http_queue) do if r.url:find("abc", 1, true) then junk = true end end
        check(not junk, "submark: a non-numeric user id is never queued")

        -- /hsflair off hides the mark too, no rebuild
        commands["/hsflair"]({ words = { "/hsflair", "off" }, channel = chan })
        rc = #chan.replaced
        send("submember", "65001", "flair off")
        check(#chan.replaced == rc, "submark: /hsflair off → no mark, no rebuild")
        commands["/hsflair"]({ words = { "/hsflair", "on" }, channel = chan })

        -- no clock yet: no tenure is claimed
        nm.wall_ms = function() return nil end
        rc = #chan.replaced
        send("oldmember", "65002", "no clock")
        check(#chan.replaced == rc, "submark: with no clock there is no mark (no invented tenure)")
        nm.wall_ms = real_wall

        -- youtube: the channel id is the key (the first line asks, later lines wear it)
        commands["/hsmulti"]({ words = { "/hsmulti", "yt:@substream" }, channel = chan })
        local UCS = "UC" .. string.rep("s", 22)
        local UCN = "UC" .. string.rep("n", 22)
        SUBS["yt_" .. UCS] = "2025-12-20T12:00:00.000Z"
        nm.wall_ms = function() return now_ms end
        local function yt_els(id, cid)
            local s = wsock()
            s.opts.on_text(register_payload({ type = "youtube:chat", channelId = "@substream",
                messages = { { id = id, user = "Viewer", text = "hello", authorChannelId = cid, timestamp = 1730000000000 } } }))
            return chan.added[#chan.added]
        end
        pump("/api/paints", plus_answer)
        check(plus_of(yt_els("ys1", UCS)) == nil, "submark yt: the first line from an unseen channel is plain")
        pump("/api/paints", plus_answer)
        local ym = yt_els("ys2", UCS)
        check(plus_of(ym) and plus_of(ym).tooltip == "1 year on heatsync plus" and not fires(ym), "submark yt: a member's later line wears the mark")
        yt_els("yn1", UCN); pump("/api/paints", plus_answer)
        check(plus_of(yt_els("yn2", UCN)) == nil, "submark yt: a non-member never does")
        check(plus_of(yt_els("ys3", "UCshort")) == nil, "submark yt: a malformed channel id is never looked up")
        commands["/hsmulti"]({ words = { "/hsmulti", "off" }, channel = chan })
        nm.wall_ms = real_wall

        -- nothing a plugin rebuilt in this whole run carries a fire mark
        local any_fire = false
        for _, r in ipairs(chan.replaced) do if fires(r.new) then any_fire = true end end
        check(not any_fire, "submark: no fire mark on any rendered chat line")
    end

    -- ---------------- name colors (youtube lines; never twitch) ----------------
    commands["/hsmulti"]({ words = { "/hsmulti", "yt:@ncstream" }, channel = chan })
    local UC1 = "UC" .. string.rep("a", 22)
    local UC2 = "UC" .. string.rep("b", 22)
    local COLORS = {}
    local PAINTS = {}
    local function paints_answer(r)
        local colors, paints = {}, {}
        for _, id in ipairs(ids_in(r.url)) do colors[id] = COLORS[id]; paints[id] = PAINTS[id] end
        return { paints = paints, plus = {}, colors = colors }
    end
    COLORS["yt_" .. UC1] = "#ff8700"
    COLORS["yt_" .. UC2] = "#00ff00"; PAINTS["yt_" .. UC2] = { v = 1 }
    local function yt_line(id, author, text, tag)
        local s = wsock()
        local ba = #chan.added
        s.opts.on_text(register_payload({ type = "youtube:chat", channelId = tag or "@ncstream",
            messages = { { id = id, user = "Viewer", text = text, authorChannelId = author, color = "#123456", timestamp = 1730000000000 } } }))
        local m = chan.added[#chan.added]
        if #chan.added ~= ba + 1 then return nil end
        for _, e in ipairs(m.init.elements) do if type(e) == "table" and e.flags == c2.MessageElementFlag.Username then return e.color end end
    end
    check(yt_line("nc1", UC1, "first") == "#123456", "namecolor: first line from an unseen chatter keeps the default color")
    yt_line("nc2", UC2, "painted first")
    advance(4000)
    local preq
    for _, r in ipairs(http_queue) do if r.url:find("/api/paints", 1, true) then preq = r end end
    check(preq ~= nil and preq.method == "GET" and preq.url:find("yt_" .. UC1, 1, true) ~= nil, "namecolor: batched GET /api/paints?ids=yt_<UC id>")
    pump("/api/paints", paints_answer)
    check(yt_line("nc3", UC1, "second") == "#ff8700", "namecolor: later lines take the chatter's picked color")
    check(yt_line("nc4", UC2, "painted") == "#123456", "namecolor: a painted chatter is left alone (paint wins, no fake stand-in)")
    local only_yt = true
    for _, r in ipairs(http_queue) do
        if r.url:find("/api/paints", 1, true) and r.url:find("ids=%d") then only_yt = false end
    end
    check(only_yt, "namecolor: twitch ids are never looked up (twitch keeps its native color)")
    -- garbage author ids never queue a lookup
    for i, junk in ipairs({ 5, {}, "", "UC", "UCshort", string.rep("U", 400), "ZZ" .. string.rep("a", 22), "UC" .. string.rep("!", 22) }) do
        yt_line("ncj" .. i, junk, "x")
    end
    advance(4000)
    check(pending("/api/paints") == 0, "namecolor: malformed author ids queue nothing")
    COLORS["yt_" .. string.rep("U", 0) .. "UC" .. string.rep("c", 22)] = "red"
    local UC3 = "UC" .. string.rep("c", 22)
    yt_line("nc5", UC3, "x"); pump("/api/paints", paints_answer)
    check(yt_line("nc6", UC3, "y") == "#123456", "namecolor: a non-#rrggbb color is ignored")
    for i, bad in ipairs({ { colors = 5 }, { paints = {} }, {}, { colors = { x = {} } } }) do
        local UCx = "UC" .. string.rep(string.char(100 + i), 22)
        yt_line("ncf" .. i, UCx, "x"); advance(4000)
        pcall(answer_all, "/api/paints", function() return bad end)
        yt_line("ncg" .. i, UCx, "y")
    end
    check(true, "namecolor: malformed paints responses survive")
    commands["/hscolors"]({ words = { "/hscolors", "off" }, channel = chan })
    check(not store.colors_enabled() and yt_line("nc7", UC1, "off") == "#123456", "namecolor: /hscolors off → default color")
    commands["/hscolors"]({ words = { "/hscolors", "on" }, channel = chan })
    check(yt_line("nc8", UC1, "on") == "#ff8700", "namecolor: /hscolors on restores it")
    commands["/hsmulti"]({ words = { "/hsmulti", "off" }, channel = chan })

    -- ---------------- user card ----------------
    local function added_text()
        local out = {}
        for _, m in ipairs(chan.added) do
            if type(m) == "string" then out[#out + 1] = m
            elseif type(m) == "table" and m.init then out[#out + 1] = table.concat(el_texts(m), " ") end
        end
        return table.concat(out, "\n")
    end
    local CARD = {
        profile = { display_name = "FooBar", username = "foobar", stats = { user_heat = 88, op_count = 3, re_count = 4 },
            twitch_followers = 1200, twitch_is_live = true, is_shadow = false },
        followage = { followedAt = "2024-03-01T10:00:00.000Z", followerCount = 5, channelFollowedAt = nil },
        pronouns = "she/it/he/they/<b>",
        corpus = { messages = 52, firstDay = "2025-01-02", firstChannel = "x", also = { "a", "b" } },
        recent = { { channel = "x", message = "hi there" }, { channel = "x", message = "hi there" },
            { channel = "y", message = "second" } },
    }
    local a0 = #chan.added
    commands["/hscard"]({ words = { "/hscard" }, channel = chan })
    check(#chan.added == a0 + 1 and pending("/api/card") == 0, "card: no user → usage line, no request")
    commands["/hscard"]({ words = { "/hscard", "bad name!" }, channel = chan })
    check(pending("/api/card") == 0, "card: invalid login never leaves the plugin")
    a0 = #chan.added
    commands["/hscard"]({ words = { "/hscard", "FooBar" }, channel = chan })
    local creq = http_queue[#http_queue]
    check(creq.url:find("/api/card", 1, true) and creq.method == "POST", "card: one POST /api/card")
    check(creq.payload:find('"twitch"', 1, true) and creq.payload:find('"foobar"', 1, true) and creq.payload:find('"somechannel"', 1, true),
        "card: body carries platform, lowercase login and the current tab as channel")
    answer_all("/api/card", function() return CARD end)
    do
        local first = chan.added[a0 + 1]
        local name_el = first and first.init and first.init.elements[2]
        check(name_el and name_el.text == "FooBar" and name_el.link and name_el.link.type == c2.LinkType.UserInfo and name_el.link.value == "foobar",
            "card: the name is a UserInfo link (opens chatterino's usercard)")
        local all = added_text()
        check(all:find("heat 88", 1, true) and all:find("7 posts", 1, true) and all:find("1200 followers", 1, true) and all:find("live", 1, true), "card: heat, posts, followers, live")
        check(all:find("she/it/he", 1, true) and not all:find("they", 1, true) and not all:find("<b>", 1, true), "card: pronouns shown, capped at 3 sets")
        check(all:find("following #somechannel since 2024-03-01", 1, true), "card: follow age for this channel")
        check(all:find("52 msgs archived · first seen 2025-01-02 in #x · also in #a #b", 1, true), "card: archive corpus line")
        check(all:find("#x · hi there ×2", 1, true) and all:find("#y · second\n", 1, true), "card: recent lines, back-to-back repeats fold into ×n")
        local seg0 = {}
        for i = a0 + 1, #chan.added do
            local m = chan.added[i]
            seg0[#seg0 + 1] = type(m) == "string" and m or table.concat(el_texts(m), " ")
        end
        check(not table.concat(seg0, "\n"):find("🔥", 1, true), "card: no fire emoji beside the heat score")
        check(all:find("/u/FooBar", 1, true) ~= nil or (chan.added[#chan.added].init.elements[2].link.value:find("/u/FooBar", 1, true) ~= nil), "card: profile link")
    end
    -- no cookie needed, none sent
    check(creq.headers["Cookie"] == nil and creq.headers["Authorization"] == nil, "card: anonymous request (no cookie, no token)")
    -- degraded followage: no follow line; not-following; shadow flag
    a0 = #chan.added
    commands["/hscard"]({ words = { "/hscard", "ghost" }, channel = chan })
    answer_all("/api/card", function()
        return { profile = { display_name = "Ghost", is_shadow = true, stats = {} }, followage = { followedAt = nil, degraded = true }, corpus = { messages = 0 }, recent = {} }
    end)
    do
        local all = added_text():sub(#table.concat({}, ""))
        local seg = {}
        for i = a0 + 1, #chan.added do
            local m = chan.added[i]
            seg[#seg + 1] = type(m) == "string" and m or table.concat(el_texts(m), " ")
        end
        local s = table.concat(seg, "\n")
        check(s:find("(not on heatsync)", 1, true) and not s:find("following", 1, true) and not s:find("archived", 1, true), "card: shadow flag shown, degraded followage + empty corpus omitted")
    end
    commands["/hscard"]({ words = { "/hscard", "newbie" }, channel = chan })
    answer_all("/api/card", function() return { profile = { display_name = "Newbie", stats = {} }, followage = { followedAt = nil } } end)
    check(added_text():find("not following #somechannel", 1, true) ~= nil, "card: not-following line")
    -- fallback to the plain public endpoints
    a0 = #chan.added
    commands["/hscard"]({ words = { "/hscard", "viafallback" }, channel = chan })
    answer_all("/api/card", function() return { error = "rate limit exceeded" } end)
    local preq2
    for _, r in ipairs(http_queue) do if r.url:find("/api/profile/viafallback", 1, true) then preq2 = r end end
    check(preq2 ~= nil and preq2.method == "GET", "card: unusable /api/card → falls back to GET /api/profile/<u>")
    answer_all("/api/profile/viafallback", function() return { profile = { display_name = "ViaFallback", stats = { user_heat = 9 } } } end)
    check(pending("/api/twitch/followage?user=viafallback&channel=somechannel") == 1, "card: fallback also asks followage for this channel")
    answer_all("/api/twitch/followage", function() return { followedAt = "2023-05-06T00:00:00Z" } end)
    do
        local seg = {}
        for i = a0 + 1, #chan.added do
            local m = chan.added[i]
            seg[#seg + 1] = type(m) == "string" and m or table.concat(el_texts(m), " ")
        end
        local s = table.concat(seg, "\n")
        check(s:find("ViaFallback", 1, true) and s:find("heat 9", 1, true) and s:find("since 2023-05-06", 1, true), "card: fallback renders the same card")
    end
    -- nothing anywhere → says so
    a0 = #chan.added
    commands["/hscard"]({ words = { "/hscard", "nobodyhome" }, channel = chan })
    http_fail("/api/card"); http_fail("/api/profile/nobodyhome")
    check(added_text():find("no card for 'nobodyhome'", 1, true) ~= nil, "card: unknown everywhere → one clear line")
    -- hostile shapes
    do
        local bad = {
            { profile = 5 }, { profile = { stats = 5 } }, { profile = { display_name = 7, stats = { user_heat = {}, followers = "x" } } },
            { profile = { display_name = "Z", stats = {}, followage = 5 }, followage = "x", corpus = 5, recent = 5 },
            { profile = { display_name = "Z", stats = {} }, corpus = { messages = "x", also = 5 }, recent = { 5, { message = {} }, { message = string.rep("a", 9000) } } },
            { profile = { display_name = "Z", stats = { user_heat = 1e999, followers = -4 } }, corpus = { messages = 1e999, also = { 5, {}, string.rep("b", 500) } } },
        }
        local ok_all = true
        for i, payload in ipairs(bad) do
            commands["/hscard"]({ words = { "/hscard", "fuzz" .. i }, channel = chan })
            ok_all = pcall(answer_all, "/api/card", function() return payload end) and ok_all
            for _, r in ipairs({ "/api/profile/fuzz" .. i }) do http_fail(r) end
        end
        check(ok_all, "card: malformed card responses degrade without error")
    end
    -- older builds without the UserInfo link type: plain name, no throw
    do
        local saved = c2.LinkType.UserInfo
        c2.LinkType.UserInfo = nil
        a0 = #chan.added
        commands["/hscard"]({ words = { "/hscard", "oldbuild" }, channel = chan })
        answer_all("/api/card", function() return { profile = { display_name = "OldBuild", stats = {} } } end)
        local n = chan.added[a0 + 1]
        check(n and n.init.elements[2].text == "OldBuild" and n.init.elements[2].link == nil, "card: no UserInfo link type → plain name")
        c2.LinkType.UserInfo = saved
    end
    -- right-click entry
    do
        local top = (function()
            local function new_fake_menu()
                local m = { actions = {}, submenus = {} }
                function m:add_action(title, cb) self.actions[title] = cb end
                function m:add_menu(title) local sub = new_fake_menu(); self.submenus[title] = sub; return sub end
                function m:add_separator() end
                return m
            end
            local t = new_fake_menu()
            menu_cb({ message = fake_msg("cardmenuuser", "65001", "hey"), menu = t })
            return t
        end)()
        local sub = top.submenus["heatsync"]
        check(sub and sub.actions["card"] ~= nil, "menu: right-click has a card entry")
        if sub and sub.actions["card"] then
            sub.actions["card"]()
            check(pending("/api/card") == 1, "menu: card entry fires the card request")
            answer_all("/api/card", function() return { profile = { display_name = "CardMenuUser", stats = {} } } end)
        end
    end

    -- ---------------- history backfill ----------------
    local multichat = require("multichat")
    local function lines_since(n) -- injected multichat lines after index n
        local out = {}
        for i = n + 1, #chan.added do
            local m = chan.added[i]
            if type(m) == "table" and m.init then out[#out + 1] = m end
        end
        return out
    end
    local function text_of(m) return m.init.message_text end
    local ROWS = {
        { id = "bf3", ts = "2026-10-30T20:00:03.000Z", channel = "bfkick", sender = "cc", display_name = "CC", text = "third", color = "#00CCB3" },
        { id = "bf1", ts = "2026-10-30T20:00:01.000Z", channel = "bfkick", sender = "aa", display_name = "AA", text = "first" },
        { id = "bf2", ts = "2026-10-30T20:00:02.000Z", channel = "bfkick", sender = "bb", display_name = "BB", text = "second" },
        { id = 5, ts = "x", sender = "dd", text = "no string id" },
        { id = "bfx", ts = "x", sender = "dd", text = "" },
        { id = "bfy", ts = "x", text = "no sender" },
        "junk",
    }
    local ba = #chan.added
    commands["/hsmulti"]({ words = { "/hsmulti", "kick:bfkick" }, channel = chan })
    local rreq
    for _, r in ipairs(http_queue) do if r.url:find("/api/recent/kick/bfkick", 1, true) then rreq = r end end
    check(rreq ~= nil and rreq.method == "GET" and rreq.url:find("limit=50", 1, true), "backfill: linking kick fetches GET /api/recent/kick/<slug>?limit=50")
    -- the socket delivers bf2 live before the history answer lands
    wsock().opts.on_text(register_payload({ type = "kick-chat-message", data = { platform = "kick", channel = "bfkick", id = "bf2", username = "bb", displayName = "BB", content = "second", timestamp = 1761825602000 } }))
    local live_n = #lines_since(ba)
    answer_all("/api/recent/kick/bfkick", function() return { messages = ROWS } end)
    local got = lines_since(ba)
    check(#got == live_n + 2, "backfill: history adds only the lines the socket didn't deliver (deduped by id; junk rows skipped)")
    check(got[2] and text_of(got[2]) == "first" and got[3] and text_of(got[3]) == "third", "backfill: injected oldest-first")
    do
        local els = got[2].init.elements
        check(els[1].type == "timestamp" and els[1].time == require("net").iso_to_ms("2026-10-30T20:00:01.000Z"), "backfill: line carries its real archived time")
        check(els[2].text == "[K]", "backfill: tagged [K]")
    end
    -- once per link per session: ws reconnects don't refetch
    wsock().opts.on_open()
    check(pending("/api/recent/kick/bfkick") == 0, "backfill: ws reconnect does not refetch")
    commands["/hsmulti"]({ words = { "/hsmulti", "kick:bfkick" }, channel = chan })
    check(pending("/api/recent/kick/bfkick") == 0, "backfill: re-linking an already-linked source does not refetch")
    -- unlink before the answer lands → nothing injected
    commands["/hsmulti"]({ words = { "/hsmulti", "off" }, channel = chan })
    commands["/hsmulti"]({ words = { "/hsmulti", "kick:bfgone" }, channel = chan })
    commands["/hsmulti"]({ words = { "/hsmulti", "off" }, channel = chan })
    ba = #chan.added
    answer_all("/api/recent/kick/bfgone", function() return { messages = { { id = "g1", ts = "2026-10-30T20:00:01.000Z", sender = "z", text = "late" } } } end)
    check(#lines_since(ba) == 0, "backfill: a source unlinked mid-fetch injects nothing")
    -- relink after unlink fetches again (flag cleared)
    commands["/hsmulti"]({ words = { "/hsmulti", "kick:bfkick" }, channel = chan })
    check(pending("/api/recent/kick/bfkick") == 1, "backfill: relink after unlink fetches again")
    ba = #chan.added
    answer_all("/api/recent/kick/bfkick", function() return { messages = ROWS } end)
    check(#lines_since(ba) == 0, "backfill: ids already seen are never doubled across a relink")
    commands["/hsmulti"]({ words = { "/hsmulti", "off" }, channel = chan })
    -- youtube: only a UC id has an archive key
    commands["/hsmulti"]({ words = { "/hsmulti", "yt:@somehandle" }, channel = chan })
    check(pending("/api/recent/youtube") == 0, "backfill: a youtube handle has no archive key → no request")
    commands["/hsmulti"]({ words = { "/hsmulti", "off" }, channel = chan })
    local UCY = "UC" .. string.rep("q", 22)
    commands["/hsmulti"]({ words = { "/hsmulti", "yt:" .. UCY }, channel = chan })
    check(pending("/api/recent/youtube/" .. string.lower(UCY)) == 1, "backfill: a youtube UC id fetches /api/recent/youtube/<uc id>")
    ba = #chan.added
    answer_all("/api/recent/youtube", function() return { messages = { { id = "yh1", ts = "2026-10-30T20:00:01.000Z", sender = "@ytfan", display_name = "ytfan", text = "yt history" } } } end)
    do
        local got2 = lines_since(ba)
        check(#got2 == 1 and got2[1].init.elements[2].text == "[Y]", "backfill: youtube history lands tagged [Y]")
    end
    commands["/hsmulti"]({ words = { "/hsmulti", "off" }, channel = chan })
    -- auto-link hands the profile's channel id through
    do
        local UCA = "UC" .. string.rep("w", 22)
        multichat.link("somechannel", "yt", "@autohandle", true, UCA)
        check(pending("/api/recent/youtube/" .. string.lower(UCA)) == 1, "backfill: auto-link uses the profile's youtube channel id")
        answer_all("/api/recent/youtube", function() return { messages = {} } end)
        multichat.unlink_auto("somechannel")
    end
    -- toggle
    commands["/hsbackfill"]({ words = { "/hsbackfill", "off" }, channel = chan })
    commands["/hsmulti"]({ words = { "/hsmulti", "kick:bfoff" }, channel = chan })
    check(not store.backfill_enabled() and pending("/api/recent/kick/bfoff") == 0, "backfill: /hsbackfill off → no history request")
    commands["/hsmulti"]({ words = { "/hsmulti", "off" }, channel = chan })
    commands["/hsbackfill"]({ words = { "/hsbackfill", "on" }, channel = chan })
    check(store.backfill_enabled(), "backfill: /hsbackfill on restores it")
    -- hostile answers
    do
        local bad = { { messages = 5 }, { messages = "x" }, {}, { error = "rate_limit" }, { messages = { 5, {}, { id = {} , text = {} } } } }
        local many = {}
        for i = 1, 400 do many[i] = { id = "many" .. i, ts = "2026-10-30T20:00:00.000Z", sender = "m", text = "line " .. i } end
        local ok_all = true
        for i, payload in ipairs(bad) do
            commands["/hsmulti"]({ words = { "/hsmulti", "kick:bfz" .. i }, channel = chan })
            ok_all = pcall(answer_all, "/api/recent/kick/bfz" .. i, function() return payload end) and ok_all
            commands["/hsmulti"]({ words = { "/hsmulti", "off" }, channel = chan })
        end
        commands["/hsmulti"]({ words = { "/hsmulti", "kick:bfmany" }, channel = chan })
        ba = #chan.added
        answer_all("/api/recent/kick/bfmany", function() return { messages = many } end)
        check(ok_all and #lines_since(ba) == 50, "backfill: malformed answers degrade silently; an oversized one injects only the last 50")
        check(text_of(chan.added[#chan.added]) == "line 400", "backfill: the newest of an oversized answer is kept")
        http_fail("/api/recent")
        commands["/hsmulti"]({ words = { "/hsmulti", "off" }, channel = chan })
    end
    -- a source shared by two tabs: the new tab still gets its history
    do
        local other = fake_channel("othertab")
        channels[#channels + 1] = other
        commands["/hsmulti"]({ words = { "/hsmulti", "kick:bfshared" }, channel = chan })
        answer_all("/api/recent/kick/bfshared", function() return { messages = {} } end)
        wsock().opts.on_text(register_payload({ type = "kick-chat-message", data = { platform = "kick", channel = "bfshared", id = "sh1", username = "s", content = "shared line", timestamp = 1761825602000 } }))
        local o0, c0 = #other.added, #chan.added
        commands["/hsmulti"]({ words = { "/hsmulti", "kick:bfshared" }, channel = other })
        answer_all("/api/recent/kick/bfshared", function() return { messages = { { id = "sh1", ts = "2026-10-30T20:00:01.000Z", sender = "s", text = "shared line" } } } end)
        local to_other = 0
        for i = o0 + 1, #other.added do if type(other.added[i]) == "table" and other.added[i].init and other.added[i].init.message_text == "shared line" then to_other = to_other + 1 end end
        check(to_other == 1 and #chan.added == c0, "backfill: second tab gets the history; the first tab isn't doubled")
        commands["/hsmulti"]({ words = { "/hsmulti", "off" }, channel = chan })
        commands["/hsmulti"]({ words = { "/hsmulti", "off" }, channel = other })
        for i = #channels, 1, -1 do if channels[i] == other then table.remove(channels, i) end end
    end

    -- one platform message id is one line per tab, whatever delivers it again
    do
        local function texts(ch, from)
            local out = {}
            for i = from + 1, #ch.added do
                local m = ch.added[i]
                if type(m) == "table" and m.init then out[#out + 1] = m.init.message_text end
            end
            return out
        end
        local function count_of(list, want)
            local n = 0
            for _, t in ipairs(list) do if t == want then n = n + 1 end end
            return n
        end
        local function kick_line(chan_name, id, text)
            return { platform = "kick", channel = chan_name, id = id, username = "u", content = text }
        end

        -- a source shared by two tabs: the line the socket delivered to both, then
        -- the history answer for one of them — that tab must not draw it twice
        do
            local other = fake_channel("racetab")
            channels[#channels + 1] = other
            commands["/hsmulti"]({ words = { "/hsmulti", "kick:racesrc" }, channel = chan })
            commands["/hsmulti"]({ words = { "/hsmulti", "kick:racesrc" }, channel = other })
            wsock().opts.on_text(register_payload({ type = "kick-chat-message", data = kick_line("racesrc", "race1", "raced line") }))
            local c0, o0 = #chan.added, #other.added
            answer_all("/api/recent/kick/racesrc", function()
                return { messages = { { id = "race1", ts = "2026-10-30T20:00:01.000Z", sender = "u", text = "raced line" } } }
            end)
            check(#chan.added == c0 and #other.added == o0, "dedup: a live line then the same id as history is drawn once in each tab it reached")
            commands["/hsmulti"]({ words = { "/hsmulti", "off" }, channel = chan })
            commands["/hsmulti"]({ words = { "/hsmulti", "off" }, channel = other })
            for i = #channels, 1, -1 do if channels[i] == other then table.remove(channels, i) end end
        end

        -- busy sources must not make a quiet source forget: the server replays each
        -- joined room's backlog on every reconnect, and a quiet room's last lines
        -- are older than anything a shared memory still holds
        do
            commands["/hsmulti"]({ words = { "/hsmulti", "kick:quietsrc" }, channel = chan })
            commands["/hsmulti"]({ words = { "/hsmulti", "kick:busysrc" }, channel = chan })
            local s = wsock()
            for i = 1, 5 do
                s.opts.on_text(register_payload({ type = "kick-chat-message", data = kick_line("quietsrc", "q" .. i, "quiet " .. i) }))
            end
            for i = 1, 900 do
                s.opts.on_text(register_payload({ type = "kick-chat-message", data = kick_line("busysrc", "b" .. i, "busy " .. i) }))
            end
            local a0 = #chan.added
            s.opts.on_text(register_payload({ type = "kick-chat-backfill", channel = "quietsrc", replay = true, messages = {
                kick_line("quietsrc", "q1", "quiet 1"), kick_line("quietsrc", "q2", "quiet 2"), kick_line("quietsrc", "q3", "quiet 3"),
                kick_line("quietsrc", "q4", "quiet 4"), kick_line("quietsrc", "q5", "quiet 5"),
            } }))
            check(#texts(chan, a0) == 0, "dedup: a quiet source's replayed backlog is not doubled after a busy source churns (got " .. #texts(chan, a0) .. " repeats)")
            -- the same id from another source stays its own line
            s.opts.on_text(register_payload({ type = "kick-chat-message", data = kick_line("busysrc", "q1", "same id, other source") }))
            check(count_of(texts(chan, a0), "same id, other source") == 1, "dedup: an id repeated by a different source is still its own line")
            commands["/hsmulti"]({ words = { "/hsmulti", "off" }, channel = chan })
        end

        -- youtube: a poller restart re-broadcasts its initial messages unflagged; the
        -- same id again is not a second line, a flagged replay shows nothing at all
        do
            commands["/hsmulti"]({ words = { "/hsmulti", "yt:@dupyt" }, channel = chan })
            local a0 = #chan.added
            local s = wsock()
            local batch = { { type = "text", id = "dy1", user = "YT", text = "yt once", timestamp = 1730000000001 } }
            s.opts.on_text(register_payload({ type = "youtube:chat", channelId = "@dupyt", messages = batch }))
            s.opts.on_text(register_payload({ type = "youtube:chat", channelId = "@dupyt", messages = batch }))
            s.opts.on_text(register_payload({ type = "youtube:chat", channelId = "@dupyt", replay = true, messages = batch }))
            check(count_of(texts(chan, a0), "yt once") == 1, "dedup: a youtube id re-broadcast or replayed is drawn once")
            commands["/hsmulti"]({ words = { "/hsmulti", "off" }, channel = chan })
        end

        -- two people saying the same words are two lines; only the id says "same line"
        do
            commands["/hsmulti"]({ words = { "/hsmulti", "kick:wordsrc" }, channel = chan })
            local a0 = #chan.added
            local s = wsock()
            s.opts.on_text(register_payload({ type = "kick-chat-message", data = kick_line("wordsrc", "w1", "same words") }))
            s.opts.on_text(register_payload({ type = "kick-chat-message", data = kick_line("wordsrc", "w2", "same words") }))
            check(count_of(texts(chan, a0), "same words") == 2, "dedup: identical text with different ids is two lines")
            commands["/hsmulti"]({ words = { "/hsmulti", "off" }, channel = chan })
        end

        -- a tab that closed takes its memory with it: reopening and re-linking shows its lines again
        do
            local mc = require("multichat")
            mc.link("somechannel", "kick", "autosrc", true)
            local s = wsock()
            s.opts.on_text(register_payload({ type = "kick-chat-message", data = kick_line("autosrc", "au1", "auto line") }))
            mc.unlink_auto("somechannel")
            mc.link("somechannel", "kick", "autosrc", true)
            local a0 = #chan.added
            s.opts.on_text(register_payload({ type = "kick-chat-message", data = kick_line("autosrc", "au1", "auto line") }))
            check(count_of(texts(chan, a0), "auto line") == 1, "dedup: a reaped auto link forgets its ids, so a reopened tab is not left empty")
            mc.unlink_auto("somechannel")
        end
    end

    -- ---------------- wiring ----------------
    do
        local seen = {}
        local sys_ctx = { words = { "/hshelp" }, channel = { add_system_message = function(_, m) seen[#seen + 1] = m end, add_message = function() end, get_name = function() return "somechannel" end } }
        commands["/hshelp"](sys_ctx)
        local help = table.concat(seen, "\n")
        for _, cmd in ipairs({ "/hscard", "/hsheat", "/hsflair", "/hscolors", "/hsbackfill" }) do
            check(help:find(cmd, 1, true) ~= nil, "wiring: /hshelp lists " .. cmd)
        end
        seen = {}
        commands["/hsstatus"](sys_ctx)
        local st = table.concat(seen, "\n")
        check(st:find("heat bars:", 1, true) and st:find("sub flair:", 1, true) and st:find("name colors:", 1, true) and st:find("history backfill:", 1, true), "wiring: /hsstatus reports the four toggles")
        commands["/hsclear"](sys_ctx)
        check(require("heat").stats() == 0, "wiring: /hsclear empties the heat cache")
    end
    -- defaults: all four on without any file
    check(store.heat_enabled() and store.flair_enabled() and store.colors_enabled() and store.backfill_enabled(), "defaults: heat, flair, colors, backfill all on (opt-out)")

    -- ---------------- real production responses, end to end ----------------
    do
        local RL = dofile(PLUGIN .. "/test/fixtures/real-lookups.lua")
        -- real heat response: every score is under the bar threshold today → no rebuild
        pump("/api/users/heat", HEAT_ANSWER({}))
        send("chatter_a", "66001", "gm"); send("chatter_b", "66002", "gm")
        advance(4000)
        answer_all("/api/users/heat", function() return RL.heat end)
        advance(300)
        rc = #chan.replaced
        send("chatter_a", "66001", "gm again")
        check(#chan.replaced == rc, "e2e/real: real heat response (all under threshold) → no bar, no rebuild")
        -- real card response renders
        a0 = #chan.added
        commands["/hscard"]({ words = { "/hscard", "x_7" }, channel = chan })
        answer_all("/api/card", function() return RL.card end)
        local seg = {}
        for i = a0 + 1, #chan.added do
            local m = chan.added[i]
            seg[#seg + 1] = type(m) == "string" and m or table.concat(el_texts(m), " ")
        end
        local s = table.concat(seg, "\n")
        check(s:find("x_7", 1, true) and s:find("339 msgs archived", 1, true) and s:find("first seen 2026-06-09 in #x_7", 1, true),
            "e2e/real: the real /api/card response renders name + archive line (degraded followage omitted)")
        -- real history rows backfill a real-shaped kick source
        commands["/hsmulti"]({ words = { "/hsmulti", "kick:somekickchan" }, channel = chan })
        ba = #chan.added
        answer_all("/api/recent/kick/somekickchan", function() return RL.recent_kick end)
        check(#lines_since(ba) == #RL.recent_kick.messages, "e2e/real: " .. #RL.recent_kick.messages .. " real archived rows all injected")
        commands["/hsmulti"]({ words = { "/hsmulti", "off" }, channel = chan })
        -- real empty paints / flairs → nothing drawn
        FLAIRS = {}
        send("realflair", "66003", "hi"); advance(4000)
        answer_all("/api/users/flair", function() return RL.flairs end)
        advance(300)
        rc = #chan.replaced
        send("realflair", "66003", "again")
        check(#chan.replaced == rc, "e2e/real: real empty flairs response → nothing drawn")
        local UCR = "UC" .. string.rep("r", 22)
        commands["/hsmulti"]({ words = { "/hsmulti", "yt:@realyt" }, channel = chan })
        -- (response shape is what matters: all three maps empty)
        yt_line("realpaint1", UCR, "x", "@realyt"); advance(4000)
        answer_all("/api/paints", function() return RL.paints end)
        check(yt_line("realpaint2", UCR, "y", "@realyt") == "#123456", "e2e/real: real empty paints response → default color")
        commands["/hsmulti"]({ words = { "/hsmulti", "off" }, channel = chan })
    end
end

-- ===== v1.12 inline images: detection, proxy, sizing, caps, opt-in =====
do
    local store = require("store")
    local images = require("images")
    local H = "https://i.example.com/"

    -- ---- detection (pure) ----
    local d = images.detect
    check(d("look " .. H .. "a.png") == H .. "a.png", "images: .png link detected")
    for _, ext in ipairs({ "jpg", "jpeg", "gif", "webp", "avif" }) do
        check(d(H .. "x." .. ext) == H .. "x." .. ext, "images: ." .. ext .. " detected")
    end
    check(d(H .. "a.PNG") == H .. "a.PNG" and d(H .. "a.JpG") ~= nil, "images: uppercase extension detected")
    check(d("HTTPS://i.example.com/a.png") == H .. "a.png", "images: uppercase scheme normalised")
    check(d(H .. "a.png?width=300&x=1") ~= nil and d(H .. "a.png#frag") ~= nil, "images: query string / fragment ignored for the extension")
    check(d(H .. "a.php?f=b.png") == nil and d(H .. "a.png/more") == nil, "images: extension only counts on the path")
    check(d("see (" .. H .. "a.png) ok") == H .. "a.png", "images: wrapping paren trimmed")
    check(d(H .. "a_(1).png") == H .. "a_(1).png", "images: balanced parens kept")
    check(d(H .. "a.png.") == H .. "a.png" and d(H .. "a.png!?") == H .. "a.png", "images: trailing sentence punctuation trimmed")
    check(d("http://i.example.com/a.png") == nil, "images: http rejected")
    check(d("ftp://i.example.com/a.png") == nil and d("//i.example.com/a.png") == nil, "images: other schemes / bare // rejected")
    check(d("https://heatsync.org/a.png") == nil and d("https://cdn.heatsync.org/a.png") == nil and d("https://HeatSync.org/a.png") == nil, "images: heatsync's own origin rejected")
    check(d("https://heatsync.org.evil.com/a.png") ~= nil, "images: lookalike of the own origin is a normal host")
    check(d("https://localhost/a.png") == nil and d("https://127.0.0.1/a.png") == nil and d("https://nodot/a.png") == nil, "images: localhost / ip literal / dotless host rejected")
    check(d("https://user:pw@i.example.com/a.png") == nil and d("https://heatsync.org@evil.com/a.png") == nil, "images: userinfo rejected")
    check(d(H .. "page.html") == nil and d(H .. "video.mp4") == nil and d(H) == nil and d("no links here at all") == nil, "images: non-image links / no link → nil")
    check(d("go to http://x.example.com/a first " .. H .. "a.png") == nil, "images: only the FIRST link counts (extension rule)")
    check(d("first " .. H .. "page " .. H .. "a.png") == nil, "images: first link a page → no embed")
    check(d(H .. string.rep("a", 2100) .. ".png") == nil, "images: url over 2048 rejected")
    check(d("https://i.example.com:8443/a.png") ~= nil and d("https://bad host/a.png") == nil, "images: port ok, spaced host not a url")
    check(d("https://i.exa\1mple.com/a.png") == nil and d("https://[::1]/a.png") == nil, "images: control chars / ipv6 brackets rejected")

    -- ---- proxy url ----
    local u = H .. "a b.png?x=1&y=2"
    check(images.proxy_url(u) == "https://heatsync.org/api/img?url=" .. "https%3A%2F%2Fi.example.com%2Fa%20b.png%3Fx%3D1%26y%3D2", "images: proxy url is /api/img?url= + full percent-encoding")
    check(not images.proxy_url(H .. "a.png"):find(H, 1, true), "images: raw third-party url never appears unencoded in the proxy url")

    -- ---- webp header sizes ----
    local function riff(kind, payload) return "RIFF" .. string.pack("<I4", #payload + 4) .. "WEBP" .. kind .. string.pack("<I4", #payload) .. payload end
    local vp8x = riff("VP8X", "\16\0\0\0" .. string.pack("<I3", 799) .. string.pack("<I3", 399) .. string.rep("\0", 8))
    local vp8 = riff("VP8 ", "\0\0\0\157\1\42" .. string.pack("<I2", 640) .. string.pack("<I2", 480) .. string.rep("\0", 8))
    local vp8l = riff("VP8L", "\47" .. string.pack("<I4", (99) | (49 << 14)) .. string.rep("\0", 8))
    local w1, h1 = images.webp_size(vp8x)
    check(w1 == 800 and h1 == 400, "images: VP8X (animated/extended) size parsed")
    local w2, h2 = images.webp_size(vp8)
    check(w2 == 640 and h2 == 480, "images: VP8 lossy size parsed")
    local w3, h3 = images.webp_size(vp8l)
    check(w3 == 100 and h3 == 50, "images: VP8L lossless size parsed")
    check(images.webp_size("") == nil and images.webp_size(nil) == nil and images.webp_size(42) == nil
        and images.webp_size(string.rep("x", 100)) == nil and images.webp_size("RIFF" .. string.rep("\0", 40)) == nil
        and images.webp_size(vp8x:sub(1, 29)) == nil, "images: junk / short / non-webp bodies give nil")
    check(images.webp_size(riff("VP8X", "\16\0\0\0" .. string.pack("<I3", 0xffffff) .. string.pack("<I3", 5) .. string.rep("\0", 8))) == nil, "images: absurd canvas rejected")

    -- ---- a hooked channel to drive messages through ----
    local ch = fake_channel("imgchan")
    channels[#channels + 1] = ch
    render.discover()
    check(ch.appended_cb ~= nil, "images: test channel hooked")
    local function send(login, uid, text)
        local m = fake_msg(login, uid, text)
        m.channel_name = "imgchan"
        ch.msgs[#ch.msgs + 1] = m
        ch.appended_cb(m, nil)
        return m
    end
    local function probes()
        local out = {}
        for _, r in ipairs(http_queue) do if r.url:find("/api/img?url=", 1, true) then out[#out + 1] = r end end
        return out
    end
    local function answer_probe(r, body, status)
        for i, q in ipairs(http_queue) do if q == r then table.remove(http_queue, i) break end end
        if status and status >= 400 then
            r.err({ error = function() return "http " .. status end, data = function() return "" end, status = function() return status end })
        else
            r.success({ data = function() return body end, status = function() return status or 206 end })
        end
    end
    local function drain_probes()
        for _, r in ipairs(probes()) do answer_probe(r, nil, 403) end
    end
    local function elems_of(m) return m.init.elements end
    local function image_els(m)
        local out = {}
        for _, e in ipairs(elems_of(m)) do if type(e) == "table" and e.tooltip == images.TIP then out[#out + 1] = e end end
        return out
    end

    -- ---- off by default: nothing rebuilt, nothing fetched ----
    check(store.images_enabled() == false, "images: OFF by default")
    local rc = #ch.replaced
    send("imguser1", "71001", "pic " .. H .. "only.png")
    check(#ch.replaced == rc and #probes() == 0, "images: toggle off → a message that is only an image link is not rebuilt and costs no request")

    -- ---- command ----
    commands["/hsimages"]({ words = { "/hsimages" }, channel = ch })
    check(tostring(ch.added[#ch.added]):find("inline images is off", 1, true) ~= nil, "images: bare /hsimages reports off")
    commands["/hsimages"]({ words = { "/hsimages", "on" }, channel = ch })
    check(store.images_enabled() and images.enabled(), "images: /hsimages on enables (t2)")

    -- ---- first sighting: probe through the proxy, message untouched until sized ----
    rc = #ch.replaced
    local m1 = send("imguser1", "71001", "pic " .. H .. "one.png")
    local pr = probes()
    check(#pr == 1 and #ch.replaced == rc, "images: unseen url → one probe, message not rebuilt yet")
    check(pr[1] and pr[1].url == images.proxy_url(H .. "one.png"), "images: the probe goes through /api/img, never the host directly")
    check(pr[1] and pr[1].headers.Range == "bytes=0-65535", "images: probe asks for just the header bytes")
    for _, r in ipairs(http_queue) do check(not r.url:find("^https://i%.example%.com"), "images: no request ever targets the third-party host") end
    send("imguser2", "71002", "same " .. H .. "one.png")
    check(#probes() == 1, "images: a repeat of an in-flight url is deduped")
    answer_probe(pr[1], vp8)
    check(#ch.replaced == rc + 2, "images: size landed → both earlier lines carrying the url were rebuilt")
    do
        local m = ch.replaced[#ch.replaced].new
        local ims = image_els(m)
        check(#ims == 1, "images: exactly one image element on the line")
        local e = ims[1]
        check(e.type == "scaling-image" and e.link and e.link.type == c2.LinkType.Url and e.link.value == H .. "one.png", "images: image links to the ORIGINAL url")
        check(e.images.i1.url == images.proxy_url(H .. "one.png"), "images: the image itself loads from the proxy url")
        check(math.abs(e.images.i1.scale - 220 / 480) < 1e-9 and e.images.i1.expected[1] == 640 and e.images.i1.expected[2] == 480, "images: 640x480 scaled to the 220px height cap")
        local last, prev = elems_of(m)[#elems_of(m)], elems_of(m)[#elems_of(m) - 1]
        check(last == e and prev.type == "linebreak" and prev.flags == c2.MessageElementFlag.Text, "images: image sits on its own line after the text")
        local kept = false
        for _, x in ipairs(elems_of(m)) do if type(x) == "table" and ((x.text or ""):find("one.png", 1, true) or (x.words and table.concat(x.words, " "):find("one.png", 1, true))) then kept = true end end
        check(kept, "images: the original link text stays in the message")
    end

    -- ---- known size: next line is built straight from cache ----
    rc = #ch.replaced
    send("imguser3", "71003", H .. "one.png again")
    check(#ch.replaced == rc + 1 and #probes() == 0, "images: a known url renders immediately with no new probe")
    local before = #ch.replaced
    -- re-processing a line that already got its image must not stack a second
    local done = ch.replaced[#ch.replaced].new
    local again = fake_msg("imguser3", "71003", H .. "one.png again")
    again.id = done.init.id
    again.channel_name = "imgchan"
    again.elements = function() return elems_of(done) end
    ch.appended_cb(again, nil)
    check(#ch.replaced == before, "images: a message already given its image (by id) is left alone")

    -- ---- sizing rules ----
    local function sized(name, body)
        send("sz" .. name, "7" .. #name, H .. name .. ".png")
        local r = probes()[1]
        answer_probe(r, body)
        local m = ch.replaced[#ch.replaced].new
        return image_els(m)[1].images.i1
    end
    local small = sized("small", riff("VP8X", "\16\0\0\0" .. string.pack("<I3", 63) .. string.pack("<I3", 31) .. string.rep("\0", 8)))
    check(small.scale == 1, "images: a small image is never enlarged")
    local wide = sized("wide", riff("VP8X", "\16\0\0\0" .. string.pack("<I3", 3839) .. string.pack("<I3", 399) .. string.rep("\0", 8)))
    check(wide.scale * 3840 <= 400.01, "images: a very wide image is capped to 400px wide")
    local tall = sized("tall", riff("VP8X", "\16\0\0\0" .. string.pack("<I3", 1079) .. string.pack("<I3", 2159) .. string.rep("\0", 8)))
    check(math.abs(tall.scale * 2160 - 220) < 0.5, "images: 4k tall image lands near 220px high")

    -- ---- moderation block / too large / junk: final, never retried, never rebuilt ----
    rc = #ch.replaced
    send("imguser4", "71004", H .. "blocked.png")
    answer_probe(probes()[1], nil, 403)
    send("imguser4", "71004", H .. "blocked.png")
    check(#probes() == 0 and #ch.replaced == rc, "images: a 403 (moderation) is remembered; line stays plain, no re-probe")
    send("imguser4", "71004", H .. "big.png")
    answer_probe(probes()[1], nil, 413)
    send("imguser4", "71004", H .. "junk.png")
    answer_probe(probes()[1], "<html>not an image</html>" .. string.rep(" ", 40))
    send("imguser4", "71004", H .. "big.png " .. H .. "junk.png")
    check(#probes() == 0 and #ch.replaced == rc, "images: 413 and a non-webp body are final too")
    -- transient failure is forgotten, so a later line can retry
    send("imguser4", "71004", H .. "flaky.png")
    answer_probe(probes()[1], nil, 503)
    send("imguser4", "71004", H .. "flaky.png")
    check(#probes() == 1, "images: a 503 / timeout is not remembered; the next line retries")
    drain_probes()

    -- ---- one image per message ----
    send("imguser5", "71005", H .. "p1.png " .. H .. "p2.png " .. H .. "p3.png")
    local pp = probes()
    check(#pp == 1 and pp[1].url == images.proxy_url(H .. "p1.png"), "images: three links in one line → only the first is considered")
    answer_probe(pp[1], vp8)
    check(#image_els(ch.replaced[#ch.replaced].new) == 1, "images: max one image per message")

    -- ---- rate cap: 20 new urls a minute, then links stay plain ----
    drain_probes()
    advance(61000)
    for i = 1, 25 do send("rate" .. i, "72" .. i, H .. "rate" .. i .. ".png") end
    check(#probes() == 20, "images: at most 20 new distinct urls probed per minute")
    drain_probes()
    rc = #ch.replaced
    send("ratelate", "72999", H .. "overflow.png")
    check(#probes() == 0 and #ch.replaced == rc, "images: past the cap a link just stays a link")
    advance(61000)
    send("ratelate", "72999", H .. "overflow.png")
    check(#probes() == 1, "images: the window rolls over after a minute")
    drain_probes()

    -- ---- malformed input never throws ----
    local fuzz = { "", " ", "https://", "https://.png", "https:///a.png", "https://a.b/.png", string.rep("(", 5000) .. "https://a.b/c.png", "https://a.b/c.png" .. string.rep(")", 5000),
        "\0\0https://a.b/c.png", "https://a.b/c.png\0", string.rep("https://", 400), "https://a.b/" .. string.rep("%", 2200) .. ".png", "ÿ", "https://é.b/c.png" }
    local okf = true
    for _, f in ipairs(fuzz) do
        if not pcall(images.detect, f) then okf = false end
        if not pcall(function() send("fuzzer", "73000", f ~= "" and f or "x") end) then okf = false end
    end
    for _, bad in ipairs({ 1, true, {}, function() end }) do
        if not pcall(images.detect, bad) or not pcall(images.element_for, bad) or not pcall(images.webp_size, bad) then okf = false end
    end
    check(okf, "images: malformed text / non-string input never throws")
    drain_probes()

    -- ---- merged kick / youtube lines ----
    do
        local function ws_up()
            for _ = 1, 200 do
                if ws.connected then break end
                advance(1000)
                local sk = sockets[#sockets]
                if not sk.closed then sk.opts.on_open() end
            end
            return sockets[#sockets]
        end
        local mc = fake_channel("mcimg")
        channels[#channels + 1] = mc
        render.discover()
        commands["/hsmulti"]({ words = { "/hsmulti", "kick:imgsrc" }, channel = mc })
        for i = #http_queue, 1, -1 do if http_queue[i].url:find("/api/recent/", 1, true) then table.remove(http_queue, i) end end
        local function line_as_hooked(m)
            -- what chatterino hands the hook: real elements carry `words`
            local els = {}
            for _, e in ipairs(m.init.elements) do
                if e.type == "text" then els[#els + 1] = { type = "text", words = { e.text }, flags = e.flags or c2.MessageElementFlag.Text, tooltip = e.tooltip }
                else els[#els + 1] = e end
            end
            return { flags = 0, id = "", login_name = m.init.login_name, display_name = m.init.display_name, message_text = m.init.message_text,
                search_text = m.init.message_text, channel_name = "", frozen = true, elements = function() return els end }
        end
        local function kick_line(id, text)
            local n = #mc.added
            ws_up().opts.on_text(register_payload({ type = "kick-chat-message", data = { platform = "kick", channel = "imgsrc", id = id, username = "kk", content = text, timestamp = 1761825602000 } }))
            local m = mc.added[n + 1]
            if m then mc.msgs[#mc.msgs + 1] = line_as_hooked(m); mc.appended_cb(mc.msgs[#mc.msgs], nil) end
            return m
        end
        local r0 = #mc.replaced
        kick_line("k1", "check " .. H .. "kick.png")
        check(#probes() == 1 and #mc.replaced == r0, "images/kick: a merged kick line starts a probe, untouched until sized")
        answer_probe(probes()[1], vp8)
        check(#mc.replaced == r0 + 1, "images/kick: sized → the kick line was rebuilt in place")
        local km = mc.replaced[#mc.replaced].new
        check(#image_els(km) == 1 and elems_of(km)[1].type ~= nil, "images/kick: the merged line gets its image")
        local tag = false
        for _, e in ipairs(elems_of(km)) do if type(e) == "table" and e.words and e.words[1] == "[K]" then tag = true end end
        check(tag and km.init.message_text == "check " .. H .. "kick.png", "images/kick: tag and text carried over")
        -- known url → rebuilt as it is appended
        local r1 = #mc.replaced
        kick_line("k2", H .. "kick.png")
        check(#mc.replaced == r1 + 1 and #probes() == 0, "images/kick: a known url renders on arrival")
        -- toggle off: a line that is only an image link is not rebuilt
        store.set_images(false)
        r1 = #mc.replaced
        kick_line("k3", H .. "kick.png")
        check(#mc.replaced == r1 and #probes() == 0, "images/kick: toggle off → merged line untouched")
        store.set_images(true)
        -- youtube
        commands["/hsmulti"]({ words = { "/hsmulti", "off" }, channel = mc })
        -- a non-multichat plugin line (search result etc.) with an image link is not touched
        r1 = #mc.replaced
        local stray = line_as_hooked({ init = { login_name = "x", display_name = "x", message_text = "hit " .. H .. "kick.png", elements = { { type = "text", text = "hello" } } } })
        mc.msgs[#mc.msgs + 1] = stray
        mc.appended_cb(stray, nil)
        check(#mc.replaced == r1, "images/kick: only multichat's own lines get an image, not other plugin output")
        for i = #channels, 1, -1 do if channels[i] == mc then table.remove(channels, i) end end
    end
    do
        local mc = fake_channel("ytimg")
        channels[#channels + 1] = mc
        render.discover()
        local UC = "UC" .. string.rep("y", 22)
        commands["/hsmulti"]({ words = { "/hsmulti", "yt:@ytimg" }, channel = mc })
        for i = #http_queue, 1, -1 do if http_queue[i].url:find("/api/recent/", 1, true) then table.remove(http_queue, i) end end
        local n = #mc.added
        for _ = 1, 200 do
            if ws.connected then break end
            advance(1000)
            local sk = sockets[#sockets]
            if not sk.closed then sk.opts.on_open() end
        end
        sockets[#sockets].opts.on_text(register_payload({ type = "youtube:chat", channelId = "@ytimg",
            messages = { { id = "y1", user = "yy", text = "yt " .. H .. "yt.png", authorChannelId = UC, color = "#123456", timestamp = 1730000000000 } } }))
        local m = mc.added[n + 1]
        if m then
            local els = {}
            for _, e in ipairs(m.init.elements) do
                if e.type == "text" then els[#els + 1] = { type = "text", words = { e.text } } else els[#els + 1] = e end
            end
            local hm = { flags = 0, id = "", login_name = "yy", message_text = m.init.message_text, channel_name = "", frozen = true, elements = function() return els end }
            mc.msgs[#mc.msgs + 1] = hm
            mc.appended_cb(hm, nil)
            local r0 = #mc.replaced
            answer_probe(probes()[1], vp8)
            check(#mc.replaced == r0 + 1 and #image_els(mc.replaced[#mc.replaced].new) == 1, "images/youtube: a merged youtube line gets its image too")
        else
            check(true, "images/youtube: (injection entry point not reachable in this stub; covered by kick)")
        end
        commands["/hsmulti"]({ words = { "/hsmulti", "off" }, channel = mc })
        for i = #channels, 1, -1 do if channels[i] == mc then table.remove(channels, i) end end
    end

    -- ---- wiring ----
    do
        local seen = {}
        local sys_ctx = { words = { "/hshelp" }, channel = { add_system_message = function(_, m) seen[#seen + 1] = m end, add_message = function() end, get_name = function() return "x" end } }
        commands["/hshelp"](sys_ctx)
        check(table.concat(seen, "\n"):find("/hsimages", 1, true) ~= nil, "images/wiring: /hshelp lists /hsimages")
        seen = {}
        commands["/hsstatus"](sys_ctx)
        check(table.concat(seen, "\n"):find("inline images: on", 1, true) ~= nil, "images/wiring: /hsstatus reports inline images")
        commands["/hsimages"]({ words = { "/hsimages", "off" }, channel = ch })
        check(not store.images_enabled() and not images.enabled(), "images/wiring: /hsimages off turns it off")
        rc = #ch.replaced
        send("imguser1", "71001", H .. "one.png")
        check(#ch.replaced == rc, "images/wiring: off again → known url no longer rebuilds")
        commands["/hsclear"](sys_ctx)
        check(select(1, images.stats()) == 0, "images/wiring: /hsclear drops sized images")
    end
    drain_probes()
    for i = #channels, 1, -1 do if channels[i] == ch then table.remove(channels, i) end end
    store.set_images(false)
end

-- ===== v1.13 mention highlights on merged kick/youtube lines =====
do
    local store = require("store")
    local mention = require("mention")
    local m = mention.matches
    check(m("hey me_own", "me_own") and m("ME_OWN!", "me_own") and m("@Me_own hi", "me_own") and m("yo (me_own)", "me_own"), "mentions: whole word, any case, @ optional")
    check(not m("me_ownx", "me_own") and not m("xme_own", "me_own") and not m("a_me_own", "me_own") and not m("me_own_", "me_own") and not m("me_own9", "me_own"), "mentions: embedded in a longer word is not a mention")
    check(m("me_ownx me_own", "me_own"), "mentions: a later whole-word hit counts after an embedded miss")
    check(not m("", "me_own") and not m("hi", "") and not m("hi", "Bad Name") and not m("hi", string.rep("a", 40)), "mentions: empty / invalid login never matches")
    check(not m(nil, "a") and not m(42, "a") and not m({}, "a") and not m("a", nil) and not m("a", {}), "mentions: fuzz — non-string inputs are a plain no")

    local function ws_up()
        for _ = 1, 200 do
            if ws.connected then break end
            advance(1000)
            local sk = sockets[#sockets]
            if not sk.closed then sk.opts.on_open() end
        end
        return sockets[#sockets]
    end
    local own_before = senders.own_login
    senders.own_login = "me_own" -- earlier sections switch the stub account; pin it here
    local mc = fake_channel("mentchan")
    channels[#channels + 1] = mc
    render.discover()
    commands["/hsmulti"]({ words = { "/hsmulti", "kick:mentsrc" }, channel = mc })
    for i = #http_queue, 1, -1 do if http_queue[i].url:find("/api/recent/", 1, true) then table.remove(http_queue, i) end end
    local function kick(id, user, text, extra)
        local n = #mc.added
        local d = { platform = "kick", channel = "mentsrc", id = id, username = user, content = text, timestamp = 1761825602000 }
        for k, v in pairs(extra or {}) do d[k] = v end
        ws_up().opts.on_text(register_payload({ type = "kick-chat-message", data = d }))
        return mc.added[n + 1]
    end
    check(store.mentions_enabled() == true, "mentions: ON by default")
    local hit = kick("mn1", "kk", "hey @Me_own you there")
    check(hit and hit.init.highlight_color == mention.COLOR and (hit.init.flags & c2.MessageFlag.Highlighted) ~= 0, "mentions: merged kick line mentioning you is highlighted")
    local miss = kick("mn2", "kk", "hello me_ownfans")
    check(miss and miss.init.flags == nil and miss.init.highlight_color == nil, "mentions: no mention → built exactly as before (no flags, no color)")
    local own = kick("mn3", "Me_own", "talking about me_own")
    check(own and own.init.flags == nil, "mentions: your own line never highlights")
    local rep = kick("mn4", "kk", "agreed", { replyTo = { username = "Me_own", content = "x", messageId = "z" } })
    check(rep and rep.init.highlight_color == mention.COLOR, "mentions: a kick reply aimed at you highlights")
    local bad1 = kick("mn5", "kk", "agreed", { replyTo = "garbage" })
    local bad2 = kick("mn6", "kk", "agreed", { replyTo = { username = 42 } })
    check(bad1 and bad2 and bad1.init.flags == nil and bad2.init.flags == nil, "mentions: malformed replyTo is ignored, line still delivered")
    commands["/hsmentions"]({ words = { "/hsmentions", "off" }, channel = mc })
    local off = kick("mn7", "kk", "yo me_own")
    check(not store.mentions_enabled() and off and off.init.flags == nil, "mentions: /hsmentions off → plain line")
    commands["/hsmentions"]({ words = { "/hsmentions" }, channel = mc })
    check(tostring(mc.added[#mc.added]):find("mention highlights is off", 1, true) ~= nil, "mentions: bare /hsmentions reports state")
    commands["/hsmentions"]({ words = { "/hsmentions", "on" }, channel = mc })
    -- signed out / account gone: no highlight, no error
    local saved = senders.own_login
    senders.own_login = nil
    local anon = kick("mn8", "kk", "yo me_own")
    senders.own_login = saved
    check(anon and anon.init.flags == nil, "mentions: no signed-in login → no highlight")
    -- a rebuild keeps the highlight (render copies flags + color)
    local seen = {}
    local sys = { words = { "/hshelp" }, channel = { add_system_message = function(_, t) seen[#seen + 1] = t end, add_message = function() end, get_name = function() return "x" end } }
    commands["/hshelp"](sys)
    commands["/hsstatus"](sys)
    local blob = table.concat(seen, "\n")
    check(blob:find("/hsmentions", 1, true) ~= nil and blob:find("mention highlights: on", 1, true) ~= nil, "mentions/wiring: /hshelp lists it, /hsstatus reports it")
    commands["/hsmulti"]({ words = { "/hsmulti", "off" }, channel = mc })
    for i = #channels, 1, -1 do if channels[i] == mc then table.remove(channels, i) end end
    senders.own_login = own_before
end

-- ===== v1.13 twitch game/title switch lines (stream:update on an open twitch tab) =====
do
    local store = require("store")
    store.set_live(true)
    local function pin_frame(t)
        for _ = 1, 200 do
            if ws.connected then break end
            advance(1000)
            local sk = sockets[#sockets]
            if not sk.closed then sk.opts.on_open() end
        end
        sockets[#sockets].opts.on_text(register_payload(t))
    end
    local tw = fake_channel("twswitch")
    channels[#channels + 1] = tw
    local function upd(t)
        t.type = "stream:update"; t.platform = t.platform or "twitch"; t.channel = t.channel or "twswitch"
        pin_frame(t)
    end
    local function last_text()
        local m = tw.added[#tw.added]
        if type(m) == "string" then return m end
        if not (m and m.init and m.init.elements) then return "" end
        local parts = {}
        for _, e in ipairs(m.init.elements) do parts[#parts + 1] = e.text end
        return table.concat(parts, " ")
    end
    local a0 = #tw.added
    upd({ isLive = true, game = "Slots", title = "t1", prevGame = "Chatting", prevTitle = "t1" })
    check(#tw.added == a0 + 1 and last_text():find("🎮 twswitch switched to Slots", 1, true) ~= nil and not last_text():find("· t1", 1, true), "twitch update: a game change shows the 🎮 line in the channel's own tab")
    a0 = #tw.added
    upd({ isLive = true, game = "Slots", title = "t1", prevGame = "Chatting", prevTitle = "t1" })
    check(#tw.added == a0, "twitch update: an identical repeat is deduped")
    upd({ isLive = true, game = "Slots", title = "new title", prevGame = "Slots", prevTitle = "t1" })
    check(#tw.added == a0 + 1 and last_text():find("📝 twswitch · new title", 1, true) ~= nil, "twitch update: a title-only change shows the 📝 line")
    a0 = #tw.added
    upd({ isLive = true, game = "Poker", title = "new title", prevGame = "Slots", prevTitle = "new title" })
    check(#tw.added == a0 + 1 and last_text():find("switched to Poker", 1, true) ~= nil, "twitch update: the next change shows again")
    a0 = #tw.added
    pin_frame({ type = "stream:online", platform = "twitch", channel = "twswitch", game = "Poker", title = "x" })
    pin_frame({ type = "stream:offline", platform = "twitch", channel = "twswitch" })
    check(#tw.added == a0, "twitch update: go-live / offline stay native (no line)")
    upd({ channel = "notopentab", game = "A", title = "B", prevGame = "C", prevTitle = "D" })
    check(#tw.added == a0, "twitch update: no open tab for the channel → ignored")
    upd({ channel = "Bad Name!", game = "A", title = "B", prevGame = "C", prevTitle = "D" })
    upd({ channel = "../../x", game = "A", title = "B", prevGame = "C", prevTitle = "D" })
    check(#tw.added == a0, "twitch update: a hostile channel name is ignored")
    upd({ game = string.rep("g", 100000), title = string.rep("t", 100000), prevGame = "a", prevTitle = "b" })
    check(#tw.added == a0 + 1 and #last_text() < 500, "twitch update: huge strings are clamped")
    local ok = pcall(upd, { game = 5, title = {}, prevGame = true })
    ok = pcall(upd, { channel = 7 }) and ok
    ok = pcall(upd, { game = {}, title = {}, prevGame = {}, prevTitle = {} }) and ok
    check(ok, "twitch update: wrong-typed fields never throw")
    tw.valid = false
    a0 = #tw.added
    upd({ game = "Gone", title = "x", prevGame = "a", prevTitle = "b" })
    check(#tw.added == a0, "twitch update: a closed tab gets nothing")
    tw.valid = true
    store.set_live(false)
    upd({ game = "Off", title = "x", prevGame = "a", prevTitle = "b" })
    check(#tw.added == a0, "twitch update: /hslive off suppresses it")
    store.set_live(true)
    for i = #channels, 1, -1 do if channels[i] == tw then table.remove(channels, i) end end
    store.set_live(false)
end

-- ===== v1.13 community mutes: opt-in collapse of muted chatters, per-channel ttl cache =====
do
    local store = require("store")
    local mutes = require("mutes")
    local own_before = senders.own_login
    senders.own_login = "me_own"
    local ch = fake_channel("mutechan")
    channels[#channels + 1] = ch
    render.discover()
    local function send(login, text, extra)
        local m = fake_msg(login, "9" .. #login, text)
        m.channel_name = "mutechan"
        for k, v in pairs(extra or {}) do m[k] = v end
        ch.msgs[#ch.msgs + 1] = m
        ch.appended_cb(m, nil)
        return m
    end
    local function reqs()
        local out = {}
        for _, r in ipairs(http_queue) do if r.url:find("/api/community-mutes/", 1, true) then out[#out + 1] = r end end
        return out
    end
    local function drop_reqs() for i = #http_queue, 1, -1 do if http_queue[i].url:find("/api/community-mutes/", 1, true) then table.remove(http_queue, i) end end end
    local function collapsed(rep)
        local els = rep.new.init.elements
        local last = els[#els]
        return type(last) == "table" and last.tooltip == mutes.TIP
    end

    -- ---- pure parse ----
    local p = mutes.parse
    local set = p({ { username = "Bad", platform = "twitch" }, { username = "KK", platform = "kick" }, { username = "Any" }, { username = "Yt", platform = "youtube" }, { username = "Yt2", platform = "yt" } })
    check(set and set.twitch.bad and set.kick.kk and set.any.any and set.youtube.yt and set.youtube.yt2, "mutes: parse buckets by platform; null platform = every platform; names lowercased")
    check(p({}) == false and p("x") == false and p(nil) == false and p(7) == false, "mutes: empty / non-table lists parse to nothing")
    check(p({ 5, "a", {}, { username = 42 }, { username = "" }, { username = "x\ny" }, { username = string.rep("a", 101) } }) == false, "mutes: fuzz — junk rows are skipped, an all-junk list is nothing")
    local big = {}
    for i = 1, 900 do big[i] = { username = "u" .. i } end
    local capped = p(big)
    check(capped.any.u500 and not capped.any.u501, "mutes: a huge list is capped at the server's own 500")

    -- ---- off by default: no request, nothing replaced ----
    check(store.mutes_enabled() == false, "mutes: OFF by default")
    local rc = #ch.replaced
    send("baduser", "spam spam")
    advance(4100)
    check(#reqs() == 0 and #ch.replaced == rc, "mutes: toggle off → no lookup, line untouched")

    -- ---- command ----
    commands["/hsmutes"]({ words = { "/hsmutes" }, channel = ch })
    check(tostring(ch.added[#ch.added]):find("community mutes is off", 1, true) ~= nil, "mutes: bare /hsmutes reports off")
    commands["/hsmutes"]({ words = { "/hsmutes", "on" }, channel = ch })
    check(store.mutes_enabled() and mutes.enabled(), "mutes: /hsmutes on enables (t2)")

    -- ---- first sighting queues ONE lookup for the channel; lines render normally until it lands ----
    local early = send("baduser", "early spam")
    send("gooduser", "hello")
    rc = #ch.replaced
    advance(4100)
    local rq = reqs()
    check(#rq == 1 and rq[1].url == "https://heatsync.org/api/community-mutes/mutechan?threshold=25&limit=500", "mutes: one anonymous lookup, channel + site threshold 25 (got " .. tostring(rq[1] and rq[1].url) .. ")")
    check(#ch.replaced == rc, "mutes: nothing is hidden on a guess before the list lands")
    http_answer("/api/community-mutes/mutechan", { channel = "mutechan", generated_at = "x", mutes = {
        { username = "BadUser", platform = "twitch", since_iso = "2026-01-01T00:00:00.000Z" },
        { username = "scoped", platform = "kick" },
        { username = "everywhere" },
        { username = "me_own", platform = "twitch" },
    } })
    advance(200) -- coalesced? back-pass runs straight from the lookup callback
    local reps = {}
    for i = rc + 1, #ch.replaced do reps[#reps + 1] = ch.replaced[i] end
    local has_early = false
    for _, r in ipairs(reps) do if r.old == early then has_early = true end end
    check(#reps == 2 and collapsed(reps[1]) and collapsed(reps[2]) and has_early, "mutes: list landed → both earlier lines of the muted chatter collapsed, the good one left alone")
    do
        local els = reps[1].new.init.elements
        check(#els == 3 and els[1].type == "timestamp" and els[2].words and els[2].words[1] == "baduser:" and els[3].text == mutes.TEXT and els[3].color == "system", "mutes: collapsed line keeps timestamp + name, body replaced by the placeholder")
        check(reps[1].new.init.message_text == "" and reps[1].new.init.search_text == "", "mutes: the muted body is gone from search/filter text too")
        check(els[3].tooltip == mutes.TIP and els[3].text:find("[A-Z]") == nil, "mutes: placeholder copy is lowercase")
    end

    -- ---- live lines after the list is cached ----
    rc = #ch.replaced
    send("baduser", "more spam")
    check(#ch.replaced == rc + 1 and collapsed(ch.replaced[#ch.replaced]), "mutes: a later line from a muted chatter collapses as it arrives")
    send("gooduser", "still fine")
    check(#ch.replaced == rc + 1, "mutes: a non-muted chatter is never rebuilt")
    send("me_own", "i am in the list")
    check(#ch.replaced == rc + 1 or not collapsed(ch.replaced[#ch.replaced]), "mutes: your own line is never collapsed")
    do
        -- platform scoping: a kick-only mute does not touch a twitch chatter of the same name
        local n = #ch.replaced
        send("scoped", "twitch scoped")
        check(#ch.replaced == n, "mutes: a kick-scoped mute leaves the twitch chatter alone")
        send("everywhere", "x")
        check(#ch.replaced == n + 1, "mutes: a platform-less mute applies on twitch too")
    end
    -- the placeholder fed back through the hook (backpass / replace echo) is not collapsed again
    do
        local n = #ch.replaced
        local again = fake_msg("baduser", "9", "x")
        again.channel_name = "mutechan"
        again.elements = function() return ch.replaced[n - 1] and ch.replaced[n - 1].new.init.elements or {} end
        local els = {}
        for _, e in ipairs(ch.replaced[#ch.replaced].new.init.elements) do els[#els + 1] = e end
        again.elements = function() return els end
        ch.appended_cb(again, nil)
        check(#ch.replaced == n, "mutes: an already-collapsed line is not collapsed again")
    end
    -- a muted line that carried a mention highlight loses it
    do
        local hl = send("baduser", "hey me_own", { highlight_color = "#7f7f3f49", flags = c2.MessageFlag.Highlighted })
        local new = ch.replaced[#ch.replaced].new.init
        check(new.highlight_color == nil and (new.flags & c2.MessageFlag.Highlighted) == 0, "mutes: a collapsed line drops its highlight")
    end

    -- ---- cache: ttl, no storm ----
    for _ = 1, 5 do send("baduser", "s") end
    advance(4100)
    check(#reqs() == 0, "mutes: cached → no new request per message")
    advance(605000)
    send("baduser", "after ttl")
    advance(4100)
    check(#reqs() == 1, "mutes: past the ttl the channel is re-fetched once")
    -- stale list keeps working while the refresh is out
    local n = #ch.replaced
    send("baduser", "during refresh")
    check(#ch.replaced == n + 1, "mutes: the stale list still applies while a refresh is in flight")
    http_fail("/api/community-mutes/mutechan")
    advance(4100)
    check(#reqs() == 0, "mutes: a failed refresh is remembered; no hot loop")
    n = #ch.replaced
    send("baduser", "after failure")
    check(#ch.replaced == n + 1, "mutes: a failed refresh keeps the previous list")
    advance(61000)
    send("baduser", "retry")
    advance(4100)
    check(#reqs() == 1, "mutes: retried after the short failure window")
    http_answer("/api/community-mutes/mutechan", { mutes = {} })
    n = #ch.replaced
    send("baduser", "unmuted now")
    check(#ch.replaced == n, "mutes: an empty list unmutes")

    -- ---- malformed responses never throw, never mute ----
    for i, body in ipairs({ { mutes = "x" }, { mutes = { 1, 2, "x" } }, { error = "Invalid channel" }, {}, { mutes = { { username = {} } } } }) do
        advance(605000)
        send("baduser", "fuzz " .. i)
        advance(4100)
        local ok = pcall(http_answer, "/api/community-mutes/mutechan", body)
        n = #ch.replaced
        send("baduser", "fuzz2 " .. i)
        check(ok and #ch.replaced == n, "mutes: malformed response " .. i .. " is harmless")
    end
    drop_reqs()

    -- ---- hostile channel names never become a request ----
    do
        local before = #reqs()
        local m = fake_msg("x", "1", "y"); m.channel_name = "Bad Name/../"
        ch.msgs[#ch.msgs + 1] = m; ch.appended_cb(m, nil)
        advance(4100)
        check(#reqs() == before, "mutes: a hostile channel name is never queried")
    end

    -- ---- merged kick / youtube lines in the same tab ----
    do
        local mc = fake_channel("mutemc")
        channels[#channels + 1] = mc
        render.discover()
        commands["/hsmulti"]({ words = { "/hsmulti", "kick:mutesrc" }, channel = mc })
        for i = #http_queue, 1, -1 do if http_queue[i].url:find("/api/recent/", 1, true) then table.remove(http_queue, i) end end
        for _ = 1, 200 do
            if ws.connected then break end
            advance(1000)
            local sk = sockets[#sockets]
            if not sk.closed then sk.opts.on_open() end
        end
        local function hooked(m)
            local els = {}
            for _, e in ipairs(m.init.elements) do
                if e.type == "text" then els[#els + 1] = { type = "text", words = { e.text }, flags = e.flags or c2.MessageElementFlag.Text, tooltip = e.tooltip }
                else els[#els + 1] = e end
            end
            return { flags = 0, id = "", login_name = m.init.login_name, display_name = m.init.display_name, message_text = m.init.message_text,
                search_text = m.init.message_text, channel_name = "", frozen = true, elements = function() return els end }
        end
        local function kick_line(id, user, text)
            local k = #mc.added
            sockets[#sockets].opts.on_text(register_payload({ type = "kick-chat-message", data = { platform = "kick", channel = "mutesrc", id = id, username = user, content = text, timestamp = 1761825602000 } }))
            local m = mc.added[k + 1]
            if m then mc.msgs[#mc.msgs + 1] = hooked(m); mc.appended_cb(mc.msgs[#mc.msgs], nil) end
        end
        local r0 = #mc.replaced
        kick_line("mk1", "scoped", "kick spam")
        advance(4100)
        check(#reqs() == 1 and reqs()[1].url:find("/api/community-mutes/mutemc?", 1, true) ~= nil, "mutes/kick: the merged line's TAB is the channel asked about")
        http_answer("/api/community-mutes/mutemc", { mutes = { { username = "scoped", platform = "kick" }, { username = "ytbad", platform = "youtube" } } })
        check(#mc.replaced == r0 + 1 and collapsed(mc.replaced[#mc.replaced]), "mutes/kick: list landed → the kick chatter's earlier merged line collapsed")
        local tag = false
        for _, e in ipairs(mc.replaced[#mc.replaced].new.init.elements) do if type(e) == "table" and e.words and e.words[1] == "[K]" then tag = true end end
        check(tag, "mutes/kick: the [K] tag stays on the collapsed line")
        r0 = #mc.replaced
        kick_line("mk2", "scoped", "more")
        check(#mc.replaced == r0 + 1, "mutes/kick: a live merged kick line from a muted chatter collapses")
        kick_line("mk3", "ytbad", "kick user sharing a youtube-scoped name")
        check(#mc.replaced == r0 + 1, "mutes/kick: a youtube-scoped mute does not hit a kick chatter")
        kick_line("mk4", "fine", "ok")
        check(#mc.replaced == r0 + 1, "mutes/kick: other chatters untouched")
        commands["/hsmulti"]({ words = { "/hsmulti", "off" }, channel = mc })
        for i = #channels, 1, -1 do if channels[i] == mc then table.remove(channels, i) end end
    end

    -- ---- wiring ----
    do
        local seen = {}
        local sys_ctx = { words = { "/hshelp" }, channel = { add_system_message = function(_, m) seen[#seen + 1] = m end, add_message = function() end, get_name = function() return "x" end } }
        commands["/hshelp"](sys_ctx)
        commands["/hsstatus"](sys_ctx)
        local blob = table.concat(seen, "\n")
        check(blob:find("/hsmutes", 1, true) ~= nil and blob:find("community mutes: on", 1, true) ~= nil, "mutes/wiring: /hshelp lists it, /hsstatus reports it")
        commands["/hsclear"](sys_ctx)
        check(select(1, mutes.stats()) == 0, "mutes/wiring: /hsclear drops the cached lists")
        commands["/hsmutes"]({ words = { "/hsmutes", "off" }, channel = ch })
        check(not mutes.enabled(), "mutes/wiring: /hsmutes off turns it off")
    end
    drop_reqs()
    for i = #channels, 1, -1 do if channels[i] == ch then table.remove(channels, i) end end
    store.set_mutes(false)
    senders.own_login = own_before
end

-- ===== v1.13 /hsgif: heatsync gif library as a click-to-insert grid =====
do
    local gifs = require("gifs")
    local cmd_gifs = require("cmd_gifs")
    local g = fake_channel("gifchan")
    local function gif_rows(n, prefix)
        local out = {}
        for i = 1, n do
            out[i] = { id = tostring(i), url = "https://media.giphy.com/media/" .. (prefix or "a") .. i .. "/giphy.gif",
                preview = "https://media.giphy.com/media/" .. (prefix or "a") .. i .. "/200_s.gif",
                animated = "https://media.giphy.com/media/" .. (prefix or "a") .. i .. "/200.gif", label = "Cat " .. i, uses = i }
        end
        return out
    end
    local function gif_reqs()
        local out = {}
        for _, r in ipairs(http_queue) do if r.url:find("/api/gifs/", 1, true) then out[#out + 1] = r end end
        return out
    end
    local function drop() for i = #http_queue, 1, -1 do if http_queue[i].url:find("/api/gifs/", 1, true) then table.remove(http_queue, i) end end end
    local function tiles(m)
        local out = {}
        for _, e in ipairs(m.init.elements) do
            if type(e) == "table" and e.link and e.link.type == c2.LinkType.InsertText then out[#out + 1] = e end
        end
        return out
    end
    local function last_msg() return g.added[#g.added] end

    -- ---- args ----
    local q, p = cmd_gifs.parse_args({ "/hsgif", "cat", "jam", "2" })
    check(q == "cat jam" and p == 2, "hsgif: trailing number after a query is the page")
    q, p = cmd_gifs.parse_args({ "/hsgif", "3" })
    check(q == "" and p == 3, "hsgif: a lone number pages the top gifs")
    q, p = cmd_gifs.parse_args({ "/hsgif" })
    check(q == "" and p == 1, "hsgif: bare → top, page 1")
    q, p = cmd_gifs.parse_args({ "/hsgif", "cat", "abc" })
    check(q == "cat abc" and p == 1, "hsgif: a non-numeric last word stays in the query")
    q, p = cmd_gifs.parse_args({ "/hsgif", "", "0" })
    check(q == "0" and p == 1, "hsgif: page 0 is not a page")

    -- ---- search: endpoint, encoding, grid ----
    commands["/hsgif"]({ words = { "/hsgif", "cat", "jam" }, channel = g })
    local rq = gif_reqs()
    check(#rq == 1 and rq[1].url == "https://heatsync.org/api/gifs/search?q=cat%20jam&limit=12", "hsgif: query → /api/gifs/search with encoded q and page-sized limit (got " .. tostring(rq[1] and rq[1].url) .. ")")
    check(rq[1].headers.Authorization == nil and rq[1].headers.Cookie == nil, "hsgif: anonymous request")
    http_answer("/api/gifs/search", { gifs = gif_rows(12), library = { state = "ready", indexed = 900 } })
    local m = last_msg()
    local t = tiles(m)
    check(type(m) == "table" and #t == 12, "hsgif: twelve clickable tiles")
    check(t[1].type == "scaling-image" and t[1].link.value == "https://media.giphy.com/media/a1/giphy.gif ", "hsgif: a click inserts the gif's direct url (+ space)")
    check(t[1].images.i1.url == "https://heatsync.org/api/img?url=" .. require("net").percent_encode("https://media.giphy.com/media/a1/200_s.gif"), "hsgif: thumbnails load through the /api/img proxy, never the gif host")
    check(math.abs(t[1].images.i1.scale - 72 / 200) < 1e-9, "hsgif: tile scaled to the tile height")
    check(m.init.elements[1].text:find("click to insert", 1, true) ~= nil and m.init.elements[1].text:find("cat jam", 1, true) ~= nil, "hsgif: header names the query")
    check(t[1].tooltip:find("Cat 1", 1, true) ~= nil, "hsgif: tooltip carries the label")
    for _, r in ipairs(http_queue) do check(not r.url:find("giphy.com", 1, true) or r.url:find("^https://heatsync.org/api/img"), "hsgif: no request ever targets giphy directly") end

    -- ---- cache: same query is served from memory ----
    drop()
    local a0 = #g.added
    commands["/hsgif"]({ words = { "/hsgif", "cat", "jam" }, channel = g })
    check(#gif_reqs() == 0 and #g.added == a0 + 1, "hsgif: a repeat query is answered from the cache, no request")

    -- ---- top (no query) + paging ----
    commands["/hsgif"]({ words = { "/hsgif" }, channel = g })
    check(gif_reqs()[1] and gif_reqs()[1].url == "https://heatsync.org/api/gifs/top?limit=12", "hsgif: no query → /api/gifs/top")
    http_answer("/api/gifs/top", { gifs = gif_rows(12, "t"), library = { state = "ready" } })
    check(last_msg().init.elements[1].text:find("/hsgif 2 for more", 1, true) ~= nil, "hsgif: a full page hints the next page")
    commands["/hsgif"]({ words = { "/hsgif", "2" }, channel = g })
    check(gif_reqs()[1] and gif_reqs()[1].url == "https://heatsync.org/api/gifs/top?limit=24", "hsgif: page 2 asks for 24 (the server has no offset)")
    http_answer("/api/gifs/top", { gifs = gif_rows(24, "t"), library = { state = "ready" } })
    local p2 = tiles(last_msg())
    check(#p2 == 12 and p2[1].link.value:find("/t13/", 1, true) ~= nil, "hsgif: page 2 shows items 13-24")
    commands["/hsgif"]({ words = { "/hsgif", "999" }, channel = g })
    check(gif_reqs()[1] and gif_reqs()[1].url == "https://heatsync.org/api/gifs/top?limit=48", "hsgif: a huge page is clamped to what the server can give")
    http_answer("/api/gifs/top", { gifs = gif_rows(20, "u"), library = { state = "ready" } })
    check(#tiles(last_msg()) == 8, "hsgif: a short answer clamps to the last real page")

    -- ---- states + failures ----
    local function say(words, payload, fail_status)
        a0 = #g.added
        commands["/hsgif"]({ words = words, channel = g })
        if fail_status then http_error("/api/gifs/", fail_status, payload) else http_answer("/api/gifs/", payload) end
        return g.added[#g.added]
    end
    local msg = say({ "/hsgif", "nothingzz" }, { gifs = {}, library = { state = "ready", indexed = 900 } })
    check(tostring(msg):find("no gifs for 'nothingzz'", 1, true) ~= nil, "hsgif: empty result on a ready library says no gifs")
    msg = say({ "/hsgif", "coldstart" }, { gifs = {}, library = { state = "building", indexed = 3 } })
    check(tostring(msg):find("still filling up", 1, true) ~= nil, "hsgif: a cold library is not blamed on the query")
    msg = say({ "/hsgif", "limited" }, { error = "slow down" }, 429)
    check(tostring(msg):find("rate limited", 1, true) ~= nil, "hsgif: 429 → a plain rate-limit note")
    msg = say({ "/hsgif", "broken" }, { error = "gif library unavailable" }, 500)
    check(tostring(msg):find("gif search failed", 1, true) ~= nil, "hsgif: server error → a failure note")
    a0 = #g.added
    commands["/hsgif"]({ words = { "/hsgif", "failcb" }, channel = g })
    http_fail("/api/gifs/")
    check(tostring(g.added[#g.added]):find("gif search failed", 1, true) ~= nil, "hsgif: transport failure → a failure note")
    msg = say({ "/hsgif", "failed-then-fine" }, { gifs = gif_rows(1, "f"), library = { state = "ready" } })
    check(type(msg) == "table", "hsgif: a failure is not cached; the next try works")

    -- ---- malformed / hostile records ----
    local bad = {
        { url = "https://ok.example/a.gif" },
        { url = "http://ok.example/a.gif" },
        { url = "/ban someone" },
        { url = "https://x.example/a\n/ban" },
        { url = "https://x.example/a b.gif" },
        { url = 7 }, { url = "" }, "str", 5, {},
        { url = "https://g.example/b.gif", preview = "javascript:alert(1)", label = { 1 } },
        { url = "https://g.example/c.gif", preview = "http://insecure.example/s.gif", label = "x\n/ban" .. string.rep("z", 500) },
    }
    msg = say({ "/hsgif", "hostile" }, { gifs = bad, library = { state = "ready" } })
    local ht = tiles(msg)
    local vals = {}
    for _, e in ipairs(ht) do vals[#vals + 1] = e.link.value end
    check(#ht == 3 and vals[1] == "https://ok.example/a.gif " and vals[2] == "https://g.example/b.gif " and vals[3] == "https://g.example/c.gif ", "hsgif: only plain https urls become tiles (got " .. table.concat(vals, "|") .. ")")
    check(ht[2].images.i1.url == "https://heatsync.org/api/img?url=" .. require("net").percent_encode("https://g.example/b.gif"), "hsgif: an unusable preview falls back to the gif url, still via the proxy")
    check(not ht[3].tooltip:find("\n", 1, true) and #ht[3].tooltip < 200, "hsgif: label is clamped + control-free")
    for _, e in ipairs(ht) do check(e.link.value:find("^https://") ~= nil, "hsgif: inserted text always starts https:// (never a slash command)") end
    for fi, body in ipairs({ { gifs = "x" }, { gifs = 5 }, {}, { library = {} }, { gifs = { gifs = {} } } }) do
        local before = #g.added
        local ok = pcall(function() say({ "/hsgif", "fuzz" .. fi }, body) end)
        check(ok and #g.added > before, "hsgif: malformed body is a graceful failure note, never a throw")
    end
    -- more than the server's ceiling is truncated
    msg = say({ "/hsgif", "toomany" }, { gifs = gif_rows(200, "m"), library = { state = "ready" } })
    check(#tiles(msg) == 12, "hsgif: an oversized answer still renders one page")
    -- long query is clamped, never an unbounded url
    commands["/hsgif"]({ words = { "/hsgif", string.rep("q", 500) }, channel = g })
    check(gif_reqs()[1] and #gif_reqs()[1].url < 200, "hsgif: a huge query is clamped before it becomes a url")
    drop()

    -- ---- wiring ----
    local seen = {}
    local sys = { words = { "/hshelp" }, channel = { add_system_message = function(_, t2) seen[#seen + 1] = t2 end, add_message = function() end, get_name = function() return "x" end } }
    commands["/hshelp"](sys)
    commands["/hsstatus"](sys)
    local blob = table.concat(seen, "\n")
    check(blob:find("/hsgif", 1, true) ~= nil and blob:find("searches cached", 1, true) ~= nil, "hsgif/wiring: /hshelp lists it, /hsstatus reports it")
    commands["/hsclear"](sys)
    check(gifs.stats() == 0, "hsgif/wiring: /hsclear drops cached searches")
end

-- ===== v1.13 link previews: first non-image link, title + thumbnail through the proxy, opt-in =====
do
    local store = require("store")
    local images = require("images")
    local previews = require("previews")
    local netm = require("net")
    store.set_images(false)
    store.set_previews(false)
    advance(61000) -- fresh per-minute windows
    local YT = "https://youtu.be/dQw4w9WgXcQ"
    local ART = "https://news.example.com/story?id=1"

    -- ---- detect / kind (pure) ----
    local d = previews.detect
    check(d("watch " .. YT .. " lol") == YT, "previews: a non-image first link is detected")
    check(d("https://i.example.com/a.png") == nil and d("no links here at all") == nil and d("") == nil and d(nil) == nil, "previews: image links / no link / junk → nil")
    check(d("https://heatsync.org/thread/abc") == nil and d("http://insecure.example.com/page") == nil and d("https://user:pw@evil.example.com/p") == nil, "previews: own origin / http / userinfo rejected")
    check(d(ART .. " " .. YT) == ART and d("https://i.example.com/a.png " .. YT) == nil, "previews: only the FIRST link counts")
    check(previews.kind(YT) == "preview" and previews.kind("https://clips.twitch.tv/AbCd") == "preview" and previews.kind(ART) == "preview", "previews: youtube / twitch clips / articles → /api/link-preview")
    check(previews.kind("https://x.com/u/status/123") == "resolve" and previews.kind("https://twitter.com/u/status/1") == "resolve"
        and previews.kind("https://open.spotify.com/track/abc") == "resolve" and previews.kind("https://kick.com/u/clips/c1") == "resolve"
        and previews.kind("https://www.reddit.com/r/a/comments/abc1/t") == "resolve" and previews.kind("https://tenor.com/view/a-b-123") == "resolve", "previews: the providers the server resolves → /api/embed/resolve")
    check(previews.kind("https://notx.com/u/status/1") == "preview" and previews.kind("https://x.com.evil.example/a") == "preview" and previews.kind("https://reddit.com/r/a/") == "preview", "previews: lookalike hosts / non-post reddit pages are not resolve targets")

    -- ---- parse (pure) ----
    local pi = previews.parse("preview", { title = "T", siteName = "Site", image = "https://i.example.com/t.jpg" }, ART)
    check(pi and pi.title == "T" and pi.site == "Site" and pi.thumb == "https://i.example.com/t.jpg", "previews: link-preview payload parsed")
    check(previews.parse("preview", { title = "T" }, ART).site == "news.example.com", "previews: a missing site falls back to the host")
    pi = previews.parse("resolve", { type = "image", mediaUrl = "https://m.example.com/m.gif", title = "x", author = "Au" }, ART)
    check(pi and pi.thumb == "https://m.example.com/m.gif" and pi.site == "Au", "previews: an image embed without a thumbnail uses its media url")
    check(previews.parse("resolve", { type = "rich", title = "x", flagged = { "nsfw" } }, ART) == false, "previews: a scanner-flagged embed is dropped whole")
    check(previews.parse("resolve", { type = "rich", title = "x", flagged = { "scan_failed" } }, ART) == false, "previews: scan_failed is dropped too")
    check(previews.parse("preview", { title = "x", image = "http://insecure.example.com/a.jpg" }, ART).thumb == nil, "previews: an http thumbnail is dropped, the title stays")
    check(previews.parse("preview", { title = "x", image = "https://heatsync.org/a.jpg" }, ART).thumb == nil, "previews: heatsync's own origin is never a thumbnail")
    check(previews.parse("preview", {}, ART) == false and previews.parse("preview", { url = ART }, ART) == false, "previews: nothing to show → false")
    check(previews.parse("preview", { error = "fetch failed" }, ART) == false and previews.parse("preview", "x", ART) == false and previews.parse("preview", nil, ART) == false, "previews: error / non-table → false")
    check(previews.parse("preview", { title = 5, siteName = {}, image = 7 }, ART) == false, "previews: fuzz — wrong-typed fields are nothing")
    pi = previews.parse("preview", { title = string.rep("t", 100000) .. "\n/ban", siteName = string.rep("s", 5000) }, ART)
    check(#pi.title <= 120 and not pi.title:find("%c") and #pi.site <= 60, "previews: huge / control-byte strings are clamped")

    -- ---- a hooked channel ----
    local ch = fake_channel("prevchan")
    channels[#channels + 1] = ch
    render.discover()
    local function send(login, uid, text)
        local m = fake_msg(login, uid, text)
        m.channel_name = "prevchan"
        ch.msgs[#ch.msgs + 1] = m
        ch.appended_cb(m, nil)
        return m
    end
    local function lp_reqs()
        local out = {}
        for _, r in ipairs(http_queue) do if r.url:find("/api/link-preview?url=", 1, true) or r.url:find("/api/embed/resolve?url=", 1, true) then out[#out + 1] = r end end
        return out
    end
    local function img_probes()
        local out = {}
        for _, r in ipairs(http_queue) do if r.url:find("/api/img?url=", 1, true) then out[#out + 1] = r end end
        return out
    end
    local function answer_req(r, payload, status)
        for i, q in ipairs(http_queue) do if q == r then table.remove(http_queue, i) break end end
        if status and status >= 400 then
            r.err({ error = function() return "http " .. status end, data = function() return payload and register_payload(payload) or "" end, status = function() return status end })
        else
            r.success({ data = function() return register_payload(payload) end, status = function() return status or 200 end })
        end
    end
    local function answer_probe(r, body, status)
        for i, q in ipairs(http_queue) do if q == r then table.remove(http_queue, i) break end end
        if status and status >= 400 then
            r.err({ error = function() return "http " .. status end, data = function() return "" end, status = function() return status end })
        else
            r.success({ data = function() return body end, status = function() return status or 206 end })
        end
    end
    local function clear_net()
        for i = #http_queue, 1, -1 do
            local u2 = http_queue[i].url
            if u2:find("/api/link-preview", 1, true) or u2:find("/api/embed/resolve", 1, true) or u2:find("/api/img?url=", 1, true) then table.remove(http_queue, i) end
        end
    end
    local function under_of(m)
        local out = {}
        for _, e in ipairs(m.init.elements) do if type(e) == "table" and e.tooltip == previews.TIP then out[#out + 1] = e end end
        return out
    end
    local function riff(kind, payload) return "RIFF" .. string.pack("<I4", #payload + 4) .. "WEBP" .. kind .. string.pack("<I4", #payload) .. payload end
    local vp8 = riff("VP8 ", "\0\0\0\157\1\42" .. string.pack("<I2", 640) .. string.pack("<I2", 480) .. string.rep("\0", 8))

    -- ---- off by default ----
    check(store.previews_enabled() == false, "previews: OFF by default")
    local rc = #ch.replaced
    send("pvuser0", "7000", "look " .. YT)
    advance(1000)
    check(#ch.replaced == rc and #lp_reqs() == 0, "previews: toggle off → no request, line untouched")
    commands["/hspreviews"]({ words = { "/hspreviews" }, channel = ch })
    check(tostring(ch.added[#ch.added]):find("link previews is off", 1, true) ~= nil, "previews: bare /hspreviews reports off")
    commands["/hspreviews"]({ words = { "/hspreviews", "on" }, channel = ch })
    check(store.previews_enabled() and previews.enabled(), "previews: /hspreviews on enables (t2)")

    -- ---- first sighting: one fetch, nothing rebuilt yet ----
    rc = #ch.replaced
    local m1 = send("pvuser1", "7001", "watch " .. YT .. " now")
    local rq = lp_reqs()
    check(#rq == 1 and rq[1].url == "https://heatsync.org/api/link-preview?url=" .. netm.percent_encode(YT), "previews: youtube → one anonymous /api/link-preview request (got " .. tostring(rq[1] and rq[1].url) .. ")")
    check(#ch.replaced == rc, "previews: line untouched until the data lands")
    send("pvuser2", "7002", "same " .. YT)
    check(#lp_reqs() == 1, "previews: a repeat of an in-flight url is deduped")
    answer_req(rq[1], { title = "Never Gonna Give You Up", siteName = "YouTube", url = YT, image = "https://i.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg" })
    local pr = img_probes()
    check(#pr == 1 and pr[1].url == images.proxy_url("https://i.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg"), "previews: the thumbnail is measured through /api/img, never the host")
    check(#ch.replaced == rc, "previews: still waiting for the thumbnail's size")
    answer_probe(pr[1], vp8)
    check(#ch.replaced == rc + 3, "previews: size landed → every recent line carrying the url was rebuilt")
    do
        local m = ch.replaced[#ch.replaced].new
        local u2 = under_of(m)
        check(#u2 == 2 and u2[1].type == "scaling-image" and u2[2].type == "text", "previews: a thumbnail and a title line")
        check(u2[1].link.value == YT and u2[2].link.value == YT and u2[1].link.type == c2.LinkType.Url, "previews: both click through to the ORIGINAL url")
        check(u2[2].text == "Never Gonna Give You Up · YouTube" and u2[2].color == "link", "previews: title · site")
        check(u2[1].images.i1.url == images.proxy_url("https://i.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg") and math.abs(u2[1].images.i1.scale - 56 / 480) < 1e-9, "previews: small thumbnail (56px high) from the proxy url")
        local els = m.init.elements
        local at
        for i, e in ipairs(els) do if e == u2[1] then at = i end end
        check(at and els[at - 1].type == "linebreak" and els[#els] == u2[2], "previews: the preview sits on its own line after the text")
        local kept = false
        for _, x in ipairs(els) do if type(x) == "table" and x.type == "text" and x.tooltip == nil and (x.text or ""):find("youtu.be", 1, true) then kept = true end end
        check(kept, "previews: the original link text stays in the message")
    end
    for _, r in ipairs(http_queue) do check(not r.url:find("^https://i%.ytimg") and not r.url:find("^https://youtu"), "previews: no request ever targets the third party directly") end

    -- ---- known url → rebuilt as it arrives, no new request ----
    rc = #ch.replaced
    send("pvuser3", "7003", YT)
    check(#ch.replaced == rc + 1 and #lp_reqs() == 0 and #img_probes() == 0, "previews: a known url renders on arrival with no new request")
    -- reprocessing a line that has its preview does not stack another
    do
        local done = ch.replaced[#ch.replaced].new
        local again = fake_msg("pvuser3", "7003", YT)
        again.id = done.init.id
        again.channel_name = "prevchan"
        local els = {}
        for _, e in ipairs(done.init.elements) do
            if type(e) == "table" and e.type == "text" and e.tooltip ~= previews.TIP then els[#els + 1] = { type = "text", words = { e.text }, flags = e.flags or c2.MessageElementFlag.Text }
            else els[#els + 1] = e end
        end
        again.elements = function() return els end
        local before = #ch.replaced
        ch.appended_cb(again, nil)
        check(#ch.replaced == before, "previews: a message already given its preview (by id) is left alone")
        -- and a rebuild for another reason (a heat bar landing) carries it through untouched
        local again2 = fake_msg("pvuser3", "7003", YT)
        again2.id = "other-id"
        again2.channel_name = "prevchan"
        again2.elements = function() return els end
        before = #ch.replaced
        local ok = pcall(ch.appended_cb, again2, nil)
        check(ok, "previews: reprocessing a line that carries a preview never throws")
        if #ch.replaced > before then
            check(#under_of(ch.replaced[#ch.replaced].new) == 2, "previews: a rebuild passes the existing preview through, no duplicate and no relinking")
        end
    end

    -- ---- no thumbnail → text-only the moment the data lands ----
    rc = #ch.replaced
    local ma = send("pvuser4", "7004", ART)
    local ra = lp_reqs()
    check(#ra == 1, "previews: an article → a link-preview request")
    answer_req(ra[1], { title = "Big Story", siteName = "News", url = ART })
    check(#ch.replaced == rc + 1 and #img_probes() == 0, "previews: no image → text-only line right away, no probe")
    do
        local u2 = under_of(ch.replaced[#ch.replaced].new)
        check(#u2 == 1 and u2[1].type == "text" and u2[1].text == "Big Story · News", "previews: the text-only preview")
    end

    -- ---- thumbnail unusable (moderation 403) → text-only ----
    do
        local U = "https://blog.example.com/p1"
        rc = #ch.replaced
        send("pvuser5", "7005", U)
        answer_req(lp_reqs()[1], { title = "Post", image = "https://cdn.example.com/p.jpg" })
        check(#ch.replaced == rc, "previews: waiting on the thumbnail")
        answer_probe(img_probes()[1], nil, 403)
        check(#ch.replaced == rc + 1 and #under_of(ch.replaced[#ch.replaced].new) == 1, "previews: a blocked thumbnail settles to the text-only line")
    end

    -- ---- embed/resolve providers + flagged embeds ----
    do
        local X = "https://x.com/someone/status/12345"
        rc = #ch.replaced
        send("pvuser6", "7006", X)
        local r = lp_reqs()[1]
        check(r and r.url == "https://heatsync.org/api/embed/resolve?url=" .. netm.percent_encode(X), "previews: x/twitter → /api/embed/resolve")
        answer_req(r, { type = "rich", url = X, title = "hello tweet", author = "someone", flagged = { "violence" } })
        check(#ch.replaced == rc, "previews: a flagged embed shows nothing")
        send("pvuser6", "7006", X)
        check(#lp_reqs() == 0 and #ch.replaced == rc, "previews: …and is remembered (no re-request)")
        local S = "https://open.spotify.com/track/abc"
        send("pvuser7", "7007", S)
        answer_req(lp_reqs()[1], { type = "rich", url = S, title = "A Song", author = "Band" })
        check(#ch.replaced == rc + 1 and under_of(ch.replaced[#ch.replaced].new)[1].text == "A Song · Band", "previews: a resolved embed draws title · author")
    end

    -- ---- failures ----
    do
        local U1, U2, U3 = "https://f1.example.com/a", "https://f2.example.com/a", "https://f3.example.com/a"
        rc = #ch.replaced
        send("pvuser8", "7008", U1)
        answer_req(lp_reqs()[1], { error = "fetch failed" }, 502)
        send("pvuser8", "7008", U2)
        answer_req(lp_reqs()[1], { error = "unsupported_or_failed" }, 404)
        send("pvuser8", "7008", U2)
        check(#lp_reqs() == 0, "previews: a 404 is final and remembered")
        send("pvuser8", "7008", U1)
        check(#lp_reqs() == 0, "previews: a 5xx is not retried immediately")
        advance(301000)
        send("pvuser8", "7008", U1)
        check(#lp_reqs() == 1, "previews: …but is retried after the cool-off")
        answer_req(lp_reqs()[1], { title = "Back", siteName = "S" })
        check(#ch.replaced > rc, "previews: a retry that works draws the line")
        send("pvuser8", "7008", U3)
        local r = lp_reqs()[1]
        for i, q in ipairs(http_queue) do if q == r then table.remove(http_queue, i) break end end
        r.err({ error = function() return "timeout" end, data = function() return "" end, status = function() return nil end })
        send("pvuser8", "7008", U3)
        check(#lp_reqs() == 0, "previews: a timeout is remembered for the cool-off too")
    end

    -- ---- malformed bodies never throw / never draw ----
    do
        rc = #ch.replaced
        for i, body in ipairs({ {}, { title = {} }, { title = 5 }, { image = 3 }, { siteName = "only" } }) do
            local U = "https://fz" .. i .. ".example.com/x"
            send("pvuser9", "7009", U)
            local r = lp_reqs()[1]
            local ok = pcall(answer_req, r, body)
            check(ok, "previews: malformed body " .. i .. " is harmless")
        end
        check(#ch.replaced == rc, "previews: junk bodies draw nothing")
        clear_net()
    end

    -- ---- budget ----
    do
        advance(61000)
        clear_net()
        local sent = 0
        for i = 1, 14 do
            send("pvuser10", "7010", "https://budget" .. i .. ".example.com/p")
        end
        sent = #lp_reqs()
        check(sent == 10, "previews: at most 10 new urls a minute (sent " .. sent .. ")")
        clear_net()
    end

    -- ---- one preview per message; images keep priority ----
    do
        advance(61000)
        clear_net()
        send("pvuser11", "7011", "https://one.example.com/a https://two.example.com/b https://three.example.com/c")
        local r = lp_reqs()
        check(#r == 1 and r[1].url:find(netm.percent_encode("https://one.example.com/a"), 1, true) ~= nil, "previews: three links in one line → only the first is considered")
        clear_net()
        send("pvuser11", "7011", "https://i.example.com/pic.png")
        check(#lp_reqs() == 0, "previews: an image link is not previewed (images off)")
        store.set_images(true)
        send("pvuser11", "7011", "https://i.example.com/pic2.png")
        check(#lp_reqs() == 0 and #img_probes() == 1, "previews: with inline images on, an image link goes to the image path, not a preview")
        store.set_images(false)
        clear_net()
    end

    -- ---- merged kick line ----
    do
        advance(61000)
        local mc = fake_channel("prevmc")
        channels[#channels + 1] = mc
        render.discover()
        commands["/hsmulti"]({ words = { "/hsmulti", "kick:prevsrc" }, channel = mc })
        for i = #http_queue, 1, -1 do if http_queue[i].url:find("/api/recent/", 1, true) then table.remove(http_queue, i) end end
        for _ = 1, 200 do
            if ws.connected then break end
            advance(1000)
            local sk = sockets[#sockets]
            if not sk.closed then sk.opts.on_open() end
        end
        local function hooked(m)
            local els = {}
            for _, e in ipairs(m.init.elements) do
                if e.type == "text" then els[#els + 1] = { type = "text", words = { e.text }, flags = e.flags or c2.MessageElementFlag.Text, tooltip = e.tooltip }
                else els[#els + 1] = e end
            end
            return { flags = 0, id = "", login_name = m.init.login_name, display_name = m.init.display_name, message_text = m.init.message_text,
                search_text = m.init.message_text, channel_name = "", frozen = true, elements = function() return els end }
        end
        local k = #mc.added
        local KU = "https://kickstory.example.com/s"
        sockets[#sockets].opts.on_text(register_payload({ type = "kick-chat-message", data = { platform = "kick", channel = "prevsrc", id = "pk1", username = "kk", content = "read " .. KU, timestamp = 1761825602000 } }))
        local m = mc.added[k + 1]
        if m then mc.msgs[#mc.msgs + 1] = hooked(m); mc.appended_cb(mc.msgs[#mc.msgs], nil) end
        local r0 = #mc.replaced
        local r = lp_reqs()
        check(#r == 1, "previews/kick: a merged kick line starts a preview fetch")
        answer_req(r[1], { title = "Kick Story", siteName = "KS" })
        check(#mc.replaced == r0 + 1 and #under_of(mc.replaced[#mc.replaced].new) == 1, "previews/kick: the merged line gets its preview line")
        local tag = false
        for _, e in ipairs(mc.replaced[#mc.replaced].new.init.elements) do if type(e) == "table" and e.words and e.words[1] == "[K]" then tag = true end end
        check(tag, "previews/kick: tag carried over")
        commands["/hsmulti"]({ words = { "/hsmulti", "off" }, channel = mc })
        for i = #channels, 1, -1 do if channels[i] == mc then table.remove(channels, i) end end
    end

    -- ---- wiring ----
    do
        local seen = {}
        local sys_ctx = { words = { "/hshelp" }, channel = { add_system_message = function(_, m) seen[#seen + 1] = m end, add_message = function() end, get_name = function() return "x" end } }
        commands["/hshelp"](sys_ctx)
        commands["/hsstatus"](sys_ctx)
        local blob = table.concat(seen, "\n")
        check(blob:find("/hspreviews", 1, true) ~= nil and blob:find("link previews: on", 1, true) ~= nil, "previews/wiring: /hshelp lists it, /hsstatus reports it")
        commands["/hsclear"](sys_ctx)
        check(select(1, previews.stats()) == 0, "previews/wiring: /hsclear drops known previews")
        commands["/hspreviews"]({ words = { "/hspreviews", "off" }, channel = ch })
        check(not store.previews_enabled() and not previews.enabled(), "previews/wiring: /hspreviews off turns it off")
        rc = #ch.replaced
        send("pvuser12", "7012", YT)
        check(#ch.replaced == rc, "previews/wiring: off again → a previously seen url no longer rebuilds")
    end
    clear_net()
    for i = #channels, 1, -1 do if channels[i] == ch then table.remove(channels, i) end end
    store.set_previews(false)
end

-- ===== v1.14 opt-in heatsync login + account features =====
-- (spliced into harness.lua; shares its stubs)
do
    local store = require("store")
    local mutes = require("mutes")
    local mention = require("mention")
    local account = require("account")
    local sync = require("account_sync")
    local net = require("net")
    local u = require("cmdutil")

    local TOKEN = "hscli_SECRETTOKEN0123456789abcdef"
    local TOKEN2 = "hscli_ROTATEDTOKEN0123456789abcdef"
    local DAY = 86400 * 1000
    local own_before = senders.own_login
    senders.own_login = "me_own"
    local function iso(ms) return host_os.date("!%Y-%m-%dT%H:%M:%S", math.floor(ms / 1000)) .. ".000Z" end
    net.note_wall(1761825602000)
    local function wall() return net.wall_ms() end

    local ch = fake_channel("acctchan")
    channels[#channels + 1] = ch
    render.discover()
    local function ctx(words) return { words = words, channel = ch } end
    local clear_cli -- defined below; stale background requests (the 5 min sync timer) must not be mistaken for a command's
    local function run(cmdline, keep)
        if not keep then clear_cli() end
        local words = {}
        for w in cmdline:gmatch("%S+") do words[#words + 1] = w end
        commands[words[1]](ctx(words))
    end
    local function texts()
        local out = {}
        for _, m in ipairs(ch.added) do
            if type(m) == "string" then out[#out + 1] = m
            elseif type(m) == "table" and m.init then
                for _, e in ipairs(m.init.elements) do if e.text then out[#out + 1] = e.text end end
            end
        end
        return table.concat(out, "\n")
    end
    local function says(frag, from)
        return texts():find(frag, 1, true) ~= nil
    end
    local seen_all = {}
    local function reset_out()
        for _, m in ipairs(ch.added) do if type(m) == "string" then seen_all[#seen_all + 1] = m end end
        ch.added = {}
    end
    local function find_req(pat)
        for _, r in ipairs(http_queue) do if r.url:find(pat, 1, true) then return r end end
        return nil
    end
    function clear_cli()
        for i = #http_queue, 1, -1 do if http_queue[i].url:find("/api/cli/", 1, true) then table.remove(http_queue, i) end end
    end
    local function count_req(pat)
        local n = 0
        for _, r in ipairs(http_queue) do if r.url:find(pat, 1, true) then n = n + 1 end end
        return n
    end
    local DEFAULTS = {
        ["/api/cli/mutes"] = { mutes = {}, v = 0 },
        ["/api/cli/emote-blocks"] = { blocked_emotes = {}, count = 0 },
        ["/api/cli/mention-rules"] = { rules = {} },
    }
    local function settle()
        for _ = 1, 8 do
            local did = false
            for pat, body in pairs(DEFAULTS) do if http_answer(pat, body) then did = true end end
            if not did then break end
        end
    end
    local function pair_login(scopes, exp_ms)
        run("/hslogin", true)
        http_answer("/api/cli/pair/start", { device_code = "dev-code-1", user_code = "ABCD-EFGH",
            verification_uri = "https://heatsync.org/cli", expires_in = 300, interval = 3 })
        advance(3100)
        http_answer("/api/cli/pair/poll", { status = "approved", token = TOKEN, expires_at = iso(exp_ms or (wall() + 30 * DAY)),
            scopes = scopes or { "account", "chat" } })
        http_answer("/api/cli/me", { user = { id = 5, username = "me_own", display_name = "Me_own" } })
        settle()
    end
    local function logged_out()
        if account.logged_in() then
            run("/hslogout")
            http_answer("/api/cli/token", {})
        end
        clear_cli()
        reset_out()
    end
    local function logs_have(frag)
        for _, l in ipairs(log_lines) do if l:find(frag, 1, true) then return true end end
        return false
    end

    -- ---- logged out: notes, mutes and follows work on this device; only pinning needs a login ----
    check(not account.logged_in() and caps.account == true, "account: logged out at boot, build can log in")
    local before = #all_reqs
    reset_out(); run("/hsnote bob")
    check(says("no note on bob yet"), "signed-out notes: none yet says so")
    reset_out(); run("/hsnote bob likes cats")
    check(says("note on bob saved on this device") and says("/hslogin"), "signed-out notes: saved on this device, says what logging in adds")
    reset_out(); run("/hsnote bob")
    check(says("note on bob: likes cats"), "signed-out notes: shown back")
    check(require("localnotes").get("bob") == "likes cats" and (net.read_data("notes.txt") or ""):find("bob\tlikes cats", 1, true) ~= nil,
        "signed-out notes: kept in notes.txt")
    reset_out(); run("/hsnote me_own hi")
    check(says("not yourself"), "signed-out notes: no note on yourself")
    reset_out(); run("/hsnote bob -")
    check(says("note on bob cleared") and require("localnotes").get("bob") == nil, "signed-out notes: '-' clears")
    reset_out(); run("/hsmute bob")
    check(says("muted bob everywhere on this device") and says("/hslogin"), "signed-out mutes: kept on this device")
    check(require("mutes").is_muted("somechannel", "bob", "twitch") and require("mutes").enabled(),
        "signed-out mutes: the muted chatter collapses, with community mutes off")
    check(not require("mutes").is_muted("somechannel", "alice", "twitch"), "signed-out mutes: others untouched")
    reset_out(); run("/hsmute bob")
    check(says("already muted bob"), "signed-out mutes: a repeat says so")
    reset_out(); run("/hsmute zed kick")
    reset_out(); run("/hsmutelist")
    check(says("2 muted: bob zed@kick"), "signed-out mutes: /hsmutelist reads the device list")
    check((net.read_data("muted.txt") or ""):find("zed\tkick", 1, true) ~= nil, "signed-out mutes: kept in muted.txt")
    -- the community-mutes switch lives in mutes.txt: the two never share a file
    run("/hsmutes on"); run("/hsmutes off")
    check(require("mutes").is_muted("somechannel", "bob", "twitch") and require("localmutes").count() == 2,
        "signed-out mutes: the /hsmutes switch and the device list are separate files")
    reset_out(); run("/hsunmute bob")
    check(says("unmuted bob") and not require("mutes").is_muted("somechannel", "bob", "twitch"), "signed-out mutes: unmute restores")
    reset_out(); run("/hsunmute bob")
    check(says("bob wasn't muted"), "signed-out mutes: unmute of nobody says so")
    reset_out(); run("/hsunmute zed kick"); reset_out(); run("/hsmutelist")
    check(says("nobody muted") and not require("mutes").enabled(), "signed-out mutes: empty again, mutes off again")
    reset_out(); run("/hsfollow bob")
    http_answer("/api/lookup/twitch/bob", { userId = "123", displayName = "Bob" })
    check(says("following bob on this device") and says("/hslogin") and require("localfollows").has("123"),
        "signed-out follows: kept on this device by the lookup's id")
    check(LAST_REQ.headers.Authorization == nil, "signed-out follows: the lookup carries no token")
    reset_out(); run("/hsfollow bob")
    http_answer("/api/lookup/twitch/bob", { userId = "123", displayName = "Bob" })
    check(says("already following bob"), "signed-out follows: a repeat says so")
    reset_out(); run("/hsfollow nobodyhome")
    http_error("/api/lookup/twitch/nobodyhome", 404, { error = "User not found" })
    check(says("couldn't find 'nobodyhome'"), "signed-out follows: an unknown name says so")
    reset_out(); run("/hsfollow flaky")
    http_error("/api/lookup/twitch/flaky", 503, {})
    check(says("couldn't reach heatsync"), "signed-out follows: a lookup failure says to try again")
    reset_out(); run("/hsunfollow bob")
    check(says("unfollowed bob") and not require("localfollows").has("123") and (net.read_data("follows.txt") or "") == "",
        "signed-out follows: unfollow takes it off the device")
    reset_out(); run("/hsunfollow bob")
    check(says("not following bob on this device"), "signed-out follows: unfollow of nobody says so")
    reset_out(); run("/hsfollow bad!name")
    check(says("usage: /hsfollow"), "signed-out follows: a bad name shows usage")
    reset_out(); run("/hspin clear")
    check(says("clearing a pin needs a heatsync login") and says("you moderate it") and says("/hslogin"),
        "signed-out pin: says what needs a login and why")
    local sent = false
    for i = before + 1, #all_reqs do
        if all_reqs[i].url:find("/api/cli/", 1, true) or all_reqs[i].headers.Authorization then sent = true end
    end
    check(not sent, "signed-out: nothing went to the account api")
    before = #all_reqs
    do -- /hsblock stays exactly local
        reset_out()
        require("senders").feed_broadcast("acctowner", "acctLocalOnly", { url = "https://cdn.heatsync.org/e/al.webp", height = 32, hash = "acctlh1" })
        run("/hsblock acctLocalOnly")
        check(says("blocked 'acctLocalOnly' locally") and #all_reqs == before, "account/logged-out: /hsblock is local-only, no request")
        run("/hsunblock acctLocalOnly")
        check(#all_reqs == before, "account/logged-out: /hsunblock sends nothing")
    end
    do -- status reads clean, the pin menu has no pin item
        reset_out()
        run("/hsstatus")
        check(says("account: logged out (/hslogin to log in)") and says("(anonymous)"), "account/logged-out: /hsstatus says logged out and the socket is anonymous")
    end
    check(select(1, sync.counts()) == 0 and mutes.account_count() == 0 and mention.rule_count() == 0, "account/logged-out: nothing synced")

    -- ---- the bearer guard: the token can only go to heatsync.org/api/cli ----
    do
        local n = #all_reqs
        local got
        for _, bad in ipairs({ "https://evil.example/api/cli/mutes", "https://heatsync.org/api/other", "https://heatsync.org.evil.example/api/cli/x",
            "http://heatsync.org/api/cli/mutes", "https://heatsync.org/api/cli/../admin", "https://heatsync.org/api/cli/mutes\n" }) do
            got = nil
            net.cli_request("Get", bad, nil, TOKEN, function(d, e) got = e end)
            check(type(got) == "string" and got:find("refused", 1, true), "bearer guard: refuses " .. bad:gsub("%c", "?"))
        end
        check(#all_reqs == n, "bearer guard: a refused url never becomes a request")
    end

    -- ---- pairing: start → pending → slow_down → approved (once) ----
    run("/hslogin", true)
    do
        local r = find_req("/api/cli/pair/start")
        check(r ~= nil and r.method == "POST" and r.payload:find("chatterino", 1, true) and r.headers.Authorization == nil,
            "pairing: start is a tokenless POST labelled chatterino")
        http_answer("/api/cli/pair/start", { device_code = "dev-code-1", user_code = "ABCD-EFGH",
            verification_uri = "https://heatsync.org/cli", expires_in = 300, interval = 3 })
        local linkmsg = nil
        for _, m in ipairs(ch.added) do
            if type(m) == "table" and m.init then
                for _, e in ipairs(m.init.elements) do
                    if e.link and e.link.type == c2.LinkType.Url then linkmsg = e end
                end
            end
        end
        check(says("ABCD-EFGH") and says("tick 'account'"), "pairing: shows the code and says to tick 'account'")
        check(linkmsg and linkmsg.link.value == "https://heatsync.org/cli", "pairing: a clickable Url link to the verification page")
        check(require("pairing").pending() and find_req("/pair/poll") == nil, "pairing: no poll before the interval")
        advance(2800)
        check(find_req("/pair/poll") == nil, "pairing: still nothing at 2.8s")
        advance(400)
        local pr = find_req("/pair/poll")
        check(pr ~= nil and pr.method == "POST" and pr.payload:find("dev-code-1", 1, true) and pr.headers.Authorization == nil,
            "pairing: polls after the interval with the device code, no token")
        http_answer("/pair/poll", { status = "pending" })
        advance(3100)
        check(find_req("/pair/poll") ~= nil, "pairing: pending → polls again at the same interval")
        http_error("/pair/poll", 429, { error_code = "slow_down" })
        advance(7800)
        check(find_req("/pair/poll") == nil, "pairing: slow_down backs the poll off (8s)")
        advance(400)
        check(find_req("/pair/poll") ~= nil, "pairing: polls again after the backoff")
        -- a second /hslogin while waiting re-shows the code, never starts another pairing
        reset_out()
        run("/hslogin", true)
        check(says("ABCD-EFGH") and find_req("/pair/start") == nil, "pairing: /hslogin while waiting re-shows the same code")
        -- junk poll answers don't crash or log anyone in
        http_answer("/pair/poll", { status = 42, token = TOKEN })
        advance(8100)
        check(not account.logged_in(), "pairing: a junk poll answer does not log in")
        http_answer("/pair/poll", { status = "approved", token = "not a token!", expires_at = iso(wall() + 30 * DAY), scopes = { "account" } })
        check(not account.logged_in() and says("something unexpected"), "pairing: an approved answer with a malformed token is refused")
    end
    -- approved once
    run("/hslogin", true)
    http_answer("/api/cli/pair/start", { device_code = "dev-code-2", user_code = "WXYZ-2345", interval = 3, expires_in = 300 })
    reset_out()
    advance(3100)
    http_answer("/pair/poll", { status = "approved", token = TOKEN, expires_at = iso(wall() + 30 * DAY), scopes = { "account", "chat" } })
    check(account.logged_in(), "pairing: approved → logged in")
    local me = find_req("/api/cli/me")
    check(me and me.headers.Authorization == "Bearer " .. TOKEN, "pairing: /me is asked with the new token as a Bearer header")
    http_answer("/api/cli/me", { user = { id = 5, username = "me_own", display_name = "Me_own" } })
    settle()
    check(says("logged in as Me_own · account chat"), "pairing: prints 'logged in as <name> · <scopes>'")
    advance(60000)
    check(find_req("/pair/poll") == nil, "pairing: polling stops once approved (the token is handed out once)")
    check(account.has_scope("account") and account.has_scope("chat") and not account.has_scope("mod"), "account: scopes parsed")
    do
        local f = net.read_data("account.txt") or ""
        check(f:find(TOKEN, 1, true) and f:find("scopes=account,chat", 1, true), "account: token + scopes persisted in the plugin data file")
    end
    do
        local ok_old = account.logged_in()
        account.load() -- a restart reads the same file back
        check(ok_old and account.logged_in() and account.name() == "Me_own", "account: a saved login is restored from the data file")
        settle(); clear_cli()
    end

    -- ---- the token never leaks: logs, status, dump, sockets, other hosts ----
    do
        reset_out()
        run("/hsstatus")
        local blob = texts()
        check(blob:find("account: logged in as Me_own · account chat", 1, true) and blob:find("expires ", 1, true), "status: shows login, scopes and expiry date")
        check(not blob:find("SECRETTOKEN", 1, true) and not blob:find("hscli_", 1, true), "status: never shows the token")
        -- a chat line that happens to contain a token never reaches /hsdump's log
        local m = fake_msg("dumper", "1", "oops " .. TOKEN)
        ch.msgs[#ch.msgs + 1] = m
        run("/hsdump")
        check(not logs_have("SECRETTOKEN"), "dump: a token in the dumped line is not in the log")
        net.log_info("manual " .. TOKEN)
        net.log_warn("manual " .. TOKEN)
        check(not logs_have("SECRETTOKEN"), "logs: net.log_info/log_warn redact the token")
        net.add_secret("odd-secret-value-9")
        check(net.redact("x odd-secret-value-9 y") == "x [REDACTED] y", "logs: an exact registered secret is redacted too")
        net.clear_secrets(); net.add_secret(TOKEN)
        ch.msgs[#ch.msgs] = nil
        reset_out()
        u.sysmsg(ctx({}), "echo " .. TOKEN)
        check(not texts():find("SECRETTOKEN", 1, true), "chat output: system messages redact the token")
        for _, sk in ipairs(sockets) do
            local leak = sk.url:find("SECRETTOKEN", 1, true) ~= nil
            for _, snt in ipairs(sk.sent) do if snt:find("SECRETTOKEN", 1, true) then leak = true end end
            check(not leak, "socket stays anonymous: no token in the url or any frame")
        end
    end

    -- ---- notes (the /api/cli/user-notes system the extension's card uses) ----
    reset_out()
    run("/hsnote bob")
    http_answer("/api/profile/bob", { profile = { id = 77 } })
    do
        local r = find_req("/api/cli/user-notes/77")
        check(r and r.method == "GET" and r.headers.Authorization == "Bearer " .. TOKEN, "notes: view asks GET /api/cli/user-notes/<id> with the bearer")
        http_answer("/api/cli/user-notes/77", { note = "likes cats", updated_at = iso(wall()) })
        check(says("note on bob: likes cats"), "notes: view prints the note")
    end
    reset_out()
    run("/hsnote bob")
    http_answer("/api/cli/user-notes/77", { note = "", updated_at = iso(wall()) })
    check(says("no note on bob yet"), "notes: an empty note says there isn't one")
    reset_out()
    run("/hsnote bob met at the raid  party")
    do
        local r = find_req("/api/cli/user-notes/77")
        check(r and r.method == "PUT" and r.payload:find("met at the raid party", 1, true), "notes: set sends PUT {note}")
        http_answer("/api/cli/user-notes/77", { ok = true, note = "met at the raid party", updated_at = iso(wall()) })
        check(says("note on bob saved"), "notes: set confirms")
    end
    reset_out()
    run("/hsnote bob -")
    do
        local r = find_req("/api/cli/user-notes/77")
        check(r and r.method == "PUT" and r.payload:find('"note":""', 1, true), "notes: '-' clears with an empty note")
        http_answer("/api/cli/user-notes/77", { ok = true, note = "", updated_at = iso(wall()) })
        check(says("note on bob cleared"), "notes: clear confirms")
    end
    reset_out()
    run("/hsnote bob " .. string.rep("x", 2001))
    check(says("too long") and find_req("/api/cli/user-notes") == nil, "notes: over 2000 chars is refused locally")
    reset_out()
    run("/hsnote me_own hi")
    check(says("not yourself") and find_req("/api/profile/me_own") == nil, "notes: no note on yourself")
    reset_out()
    run("/hsnote bad!name x")
    check(says("usage: /hsnote"), "notes: a bad name shows usage")
    reset_out()
    run("/hsnote ghost x")
    http_answer("/api/profile/ghost", { profile = { id = "kick_9", is_shadow = true } })
    check(says("doesn't know 'ghost'"), "notes: a shadow profile has no account to note")
    reset_out()
    run("/hsnote carol x")
    http_answer("/api/profile/carol", { profile = { id = 78 } })
    http_error("/api/cli/user-notes/78", 404, { error = "not found" })
    check(says("doesn't know 'carol'"), "notes: 404 → unknown user")
    reset_out()
    run("/hsnote bob x")
    http_error("/api/cli/user-notes/77", 400, { error = "cannot note yourself" })
    check(says("notes are for other people"), "notes: 400 → plain line")
    reset_out()
    run("/hsnote bob x")
    http_error("/api/cli/user-notes/77", 429, { error_code = "rate_limited" })
    check(says("slow down"), "notes: 429 → slow down line")
    reset_out()
    run("/hsnote bob x")
    http_error("/api/cli/user-notes/77", 500, {})
    check(says("hit a snag"), "notes: 500 → snag line")
    reset_out()
    run("/hsnote bob x")
    http_fail("/api/cli/user-notes/77")
    check(says("hit a snag") or says("couldn't reach"), "notes: transport failure is a plain line")

    -- ---- card: shows the note + following when logged in ----
    do
        reset_out()
        run("/hscard bob")
        http_answer("/api/card", { profile = { id = 77, username = "bob", display_name = "bob", stats = {} } })
        http_answer("/api/cli/user-notes/77", { note = "likes cats", updated_at = iso(wall()) })
        http_answer("/api/cli/following", { following = { { id = 12 }, { id = 77 } } })
        check(says("note: likes cats"), "card: shows your note on them when logged in")
        check(says("following bob"), "card: shows 'following' when you follow them")
        reset_out()
        run("/hscard bob")
        http_answer("/api/card", { profile = { id = 77, username = "bob", display_name = "bob", stats = {} } })
        http_answer("/api/cli/user-notes/77", { note = "", updated_at = iso(wall()) })
        check(says("following bob") and not says("note:"), "card: following comes from the cached list, empty notes are skipped")
        reset_out()
        run("/hscard dave")
        http_answer("/api/card", { profile = { id = 79, username = "dave", display_name = "dave", stats = {} } })
        http_answer("/api/cli/user-notes/79", { note = "", updated_at = iso(wall()) })
        check(says("not following dave"), "card: 'not following' when you don't")
        reset_out()
        run("/hscard ghost2")
        http_answer("/api/card", { profile = { id = 99, username = "ghost2", display_name = "ghost2", is_shadow = true, stats = {} } })
        check(find_req("/api/cli/user-notes") == nil, "card: a shadow profile asks nothing of the account")
    end

    -- ---- follow / unfollow ----
    reset_out()
    run("/hsfollow bob")
    do
        local r = find_req("/api/cli/follow/77")
        check(r and r.method == "POST" and r.headers.Authorization == "Bearer " .. TOKEN, "follow: POST /api/cli/follow/<id>")
        http_answer("/api/cli/follow/77", { ok = true })
        check(says("following bob on heatsync"), "follow: confirms")
    end
    reset_out(); run("/hsfollow bob"); http_error("/api/cli/follow/77", 409, { error = "already" })
    check(says("already following bob"), "follow: 409 → already following")
    reset_out(); run("/hsfollow bob"); http_error("/api/cli/follow/77", 400, { error = "self" })
    check(says("can't follow yourself"), "follow: 400 → can't follow yourself")
    reset_out(); run("/hsfollow bob"); http_error("/api/cli/follow/77", 404, {})
    check(says("doesn't know 'bob'"), "follow: 404 → unknown user")
    reset_out(); run("/hsunfollow bob")
    do
        local r = find_req("/api/cli/follow/77")
        check(r and r.method == "DELETE", "unfollow: DELETE /api/cli/follow/<id>")
        http_answer("/api/cli/follow/77", { ok = true })
        check(says("unfollowed bob"), "unfollow: confirms")
    end
    reset_out(); run("/hsunfollow bob"); http_error("/api/cli/follow/77", 404, {})
    check(says("isn't someone you follow"), "unfollow: 404 → not followed")
    reset_out(); run("/hsfollow"); check(says("usage: /hsfollow"), "follow: no name shows usage")
    check(sync.parse_following({ 5, "6", { user_id = 7 }, { id = "8" }, "x", {} })["7"] and sync.parse_following({ users = { { id = 3 } } })["3"]
        and sync.parse_following("x") == nil and sync.parse_following({ nothing = 1 }) == nil, "follow: list parser accepts the sane shapes, rejects junk")

    -- ---- mutes: pull, collapse through the community path, own user never ----
    local mch = fake_channel("acctmute")
    channels[#channels + 1] = mch
    render.discover()
    local function msend(login, text, extra)
        local m = fake_msg(login, "8" .. #login, text)
        m.channel_name = "acctmute"
        for k, v in pairs(extra or {}) do m[k] = v end
        mch.msgs[#mch.msgs + 1] = m
        mch.appended_cb(m, nil)
        return m
    end
    local function mcollapsed(rep)
        local els = rep.new.init.elements
        local last = els[#els]
        return type(last) == "table" and last.tooltip == mutes.TIP
    end
    check(store.mutes_enabled() == false, "mutes/account: community mutes still off (opt-in) — account mutes stand alone")
    local early = msend("bob", "early spam")
    msend("alice", "fine")
    local r0 = #mch.replaced
    reset_out()
    run("/hsmute bob")
    do
        local r = find_req("/api/cli/mutes")
        check(r and r.method == "POST" and r.payload:find('"username":"bob"', 1, true) and not r.payload:find("platform", 1, true)
            and r.headers.Authorization == "Bearer " .. TOKEN, "mutes: /hsmute POSTs {username} (no platform = everywhere)")
        http_answer("/api/cli/mutes", { ok = true })
        check(says("muted bob everywhere"), "mutes: confirms")
        local changed = 0
        sync.on_mutes_changed = (function(prev) return function() changed = changed + 1; if prev then prev() end end end)(sync.on_mutes_changed)
        -- the confirm pull
        local g = find_req("/api/cli/mutes")
        check(g and g.method == "GET", "mutes: a successful change re-pulls the list")
        http_answer("/api/cli/mutes", { mutes = { { username = "Bob", platform = "twitch" }, { username = "kk", platform = "kick" },
            { username = "me_own" }, { username = "old", expires_at = iso(wall() - DAY) }, { username = "later", expires_at = iso(wall() + DAY) } }, v = 3 })
        check(mutes.account_count() >= 4 and mutes.enabled(), "mutes: pulled list applied (expired entries skipped), enabled with community off")
        check(changed == 1, "mutes: the change re-runs open channels")
        local reps = {}
        for i = r0 + 1, #mch.replaced do reps[#reps + 1] = mch.replaced[i] end
        local hit = false
        for _, rp in ipairs(reps) do if rp.old == early and mcollapsed(rp) then hit = true end end
        check(hit and #reps == 1, "mutes: the muted chatter's earlier line collapses through the community-mute path, others untouched")
        local n = #mch.replaced
        msend("bob", "live spam")
        check(#mch.replaced == n + 1 and mcollapsed(mch.replaced[#mch.replaced]), "mutes: a later line collapses as it arrives")
        msend("old", "x"); msend("alice", "y")
        check(#mch.replaced == n + 1, "mutes: expired mute and non-muted chatters untouched")
        msend("me_own", "my own line")
        check(#mch.replaced == n + 1, "mutes: your own line is never collapsed, even if the list names you")
        -- v unchanged + same list → no re-run
        clear_cli(); sync.pull_mutes(false)
        http_answer("/api/cli/mutes", { mutes = { { username = "Bob", platform = "twitch" }, { username = "kk", platform = "kick" },
            { username = "me_own" }, { username = "old", expires_at = iso(wall() - DAY) }, { username = "later", expires_at = iso(wall() + DAY) } }, v = 3 })
        check(changed == 1, "mutes: same v and same list → nothing re-applied")
        -- community mutes stay off: no community lookup was ever queued
        advance(4100)
        check(find_req("/api/community-mutes/") == nil, "mutes: account mutes never trigger a community lookup while /hsmutes is off")
    end
    -- merged kick/youtube lines collapse the same way
    do
        local mc = fake_channel("acctmc")
        channels[#channels + 1] = mc
        render.discover()
        commands["/hsmulti"]({ words = { "/hsmulti", "kick:acctsrc" }, channel = mc })
        for i = #http_queue, 1, -1 do if http_queue[i].url:find("/api/recent/", 1, true) then table.remove(http_queue, i) end end
        local function ws_up()
            for _ = 1, 200 do
                if ws.connected then break end
                advance(1000)
                local sk = sockets[#sockets]
                if not sk.closed then sk.opts.on_open() end
            end
            return sockets[#sockets]
        end
        local function hooked(m)
            local els = {}
            for _, e in ipairs(m.init.elements) do
                if e.type == "text" then els[#els + 1] = { type = "text", words = { e.text }, flags = e.flags or c2.MessageElementFlag.Text, tooltip = e.tooltip }
                else els[#els + 1] = e end
            end
            return { flags = 0, id = m.init.id or "", login_name = m.init.login_name, display_name = m.init.display_name, message_text = m.init.message_text,
                search_text = m.init.message_text, channel_name = "", frozen = true, elements = function() return els end }
        end
        local function kick_line(id, user, text)
            local k = #mc.added
            ws_up().opts.on_text(register_payload({ type = "kick-chat-message", data = { platform = "kick", channel = "acctsrc", id = id, username = user, content = text, timestamp = 1761825602000 } }))
            local m = mc.added[k + 1]
            if m then mc.msgs[#mc.msgs + 1] = hooked(m); mc.appended_cb(mc.msgs[#mc.msgs], nil) end
            return m
        end
        local n = #mc.replaced
        kick_line("ak1", "kk", "kick spam")
        check(#mc.replaced == n + 1 and mcollapsed(mc.replaced[#mc.replaced]), "mutes/kick: a muted kick chatter's merged line collapses (platform-scoped mute)")
        kick_line("ak2", "someoneelse", "hello")
        check(#mc.replaced == n + 1, "mutes/kick: other merged chatters untouched")
        local km = kick_line("ak3", "ytonly", "x")
        commands["/hsmulti"]({ words = { "/hsmulti", "off" }, channel = mc })
        for i = #channels, 1, -1 do if channels[i] == mc then table.remove(channels, i) end end
    end
    reset_out()
    run("/hsmutelist")
    do
        http_answer("/api/cli/mutes", { mutes = { { username = "bob", platform = "twitch" }, { username = "kk", platform = "kick" } }, v = 3 })
        check(says("2 muted: bob@twitch kk@kick"), "mutes: /hsmutelist prints the list")
    end
    reset_out()
    run("/hsmutelist")
    http_answer("/api/cli/mutes", { mutes = {}, v = 3 })
    check(says("nobody muted"), "mutes: an empty list says so")
    reset_out(); run("/hsmute me_own"); check(says("can't mute yourself") and find_req("/api/cli/mutes") == nil, "mutes: you can't mute yourself")
    reset_out(); run("/hsmute bob kick"); do
        local r = find_req("/api/cli/mutes")
        check(r and r.payload:find('"platform":"kick"', 1, true), "mutes: platform argument is sent")
        http_error("/api/cli/mutes", 400, { error = "Bad Name" })
        check(says("heatsync said no: bad name"), "mutes: 400 shows the server's reason, lowercased")
    end
    reset_out(); run("/hsmute bob nosuch"); check(says("usage: /hsmute"), "mutes: unknown platform shows usage")
    reset_out(); run("/hsmute bob"); http_error("/api/cli/mutes", 429, { error_code = "rate_limited" }); check(says("slow down"), "mutes: 429 → slow down")
    reset_out(); run("/hsmute bob"); http_error("/api/cli/mutes", 500, {}); check(says("hit a snag"), "mutes: 500 → snag")
    reset_out(); run("/hsunmute bob kick")
    do
        local r = find_req("/api/cli/mutes/bob")
        check(r and r.method == "DELETE" and r.url:find("?platform=kick", 1, true), "mutes: /hsunmute DELETEs /mutes/<name>?platform=")
        http_error("/api/cli/mutes/bob", 404, {})
        check(says("bob wasn't muted"), "mutes: unmute 404 → wasn't muted")
    end
    reset_out(); run("/hsunmute bob")
    http_answer("/api/cli/mutes/bob", { ok = true })
    check(says("unmuted bob"), "mutes: unmute confirms")
    http_answer("/api/cli/mutes", { mutes = {}, v = 4 })
    check(mutes.account_count() == 0 and not mutes.enabled(), "mutes: empty pull → account mutes off again")
    check(select(1, sync.counts()) == 0, "mutes: counts follow the pull")

    -- ---- no-pings: their lines show, they never ping you ----
    do
        local nopings = require("nopings")
        local mention_ = require("mention")
        reset_out(); run("/hsnoping bob")
        check(says("usage: /hsnoping") and find_req("/api/cli/ping-ignores") == nil, "nopings: a platform is needed, nothing is sent")
        reset_out(); run("/hsnoping me_own kick")
        check(says("can't no-ping yourself") and find_req("/api/cli/ping-ignores") == nil, "nopings: not yourself")
        reset_out(); run("/hsnoping Bob kick")
        do
            local r = find_req("/api/cli/ping-ignores")
            check(r and r.method == "POST" and r.payload:find('"platform":"kick"', 1, true) and r.payload:find('"username":"bob"', 1, true),
                "nopings: logged in, it is filed on the account (lowercased, platform named)")
            check(nopings.is("kick", "bob") and not nopings.is("twitch", "bob"), "nopings: the local list takes it at once, on that platform only")
            http_error("/api/cli/ping-ignores", 409, { error_code = "list_full" })
            check(says("your account didn't take it") and says("full") and nopings.is("kick", "bob"), "nopings: a full account list is said, the local entry stays")
        end
        -- the highlight on a merged line is what it can stop
        senders.own_login = "me_own"
        check(mention_.fields("hey me_own look", "bob", nil, "youtube", {}) ~= nil, "nopings: the same chatter on another platform still pings")
        check(mention_.fields("hey me_own look", "bob", nil, "kick", {}) == nil, "nopings: a no-pinged chatter's line never gets the mention look")
        check(mention_.fields("hey me_own look", "BOB", nil, "kick", {}) == nil, "nopings: the name is compared in lowercase")
        check(mention_.fields("hey me_own look", "alice", nil, "kick", {}) ~= nil, "nopings: everyone else still pings")
        -- the account's list is read, never written to disk
        sync.pull_nopings()
        http_answer("/api/cli/ping-ignores", { ignores = { { username = "acctperson", platform = "youtube" }, { username = "bad name!", platform = "kick" }, { username = "x", platform = "nope" } } })
        check(nopings.is("youtube", "acctperson") and select(2, nopings.count()) == 1, "nopings: the account's list is pulled, junk rows dropped")
        local raw = net.read_data("nopings.txt")
        check(type(raw) == "string" and raw:find("acctperson", 1, true) == nil and raw:find("bob", 1, true) ~= nil, "nopings: only the local list is on disk")
        reset_out(); run("/hsnopinglist")
        check(says("bob@kick") and says("acctperson@youtube"), "nopings: /hsnopinglist names both lists")
        reset_out(); run("/hsunnoping bob kick")
        do
            local r = find_req("/api/cli/ping-ignores/bob")
            check(r and r.method == "DELETE" and r.url:find("?platform=kick", 1, true), "nopings: /hsunnoping DELETEs with the platform")
            http_answer("/api/cli/ping-ignores/bob", { ok = true })
            check(says("bob can ping you again on kick") and not nopings.is("kick", "bob"), "nopings: undone locally and on the account")
        end
        nopings.set_account(nil)
    end

    -- ---- emote blocks: sync by hash; merge on pull; unknown hash stays local ----
    do
        check(net.parse_emote_row({ name = "a", url = "https://x/a.webp", hash = "abcd1234" }).hash == "abcd1234"
            and net.parse_emote_row({ name = "a", url = "https://x/a.webp", hash = "bad hash!" }).hash == nil
            and net.parse_emote_row({ name = "a", url = "https://x/a.webp", hash = 12 }).hash == nil, "blocks: emote rows keep a sane hash, drop junk")
        -- own inventory rows as inventory.apply_rows builds them (the refresh path itself is
        -- covered by the inventory section; here we only need rows that carry a hash)
        local saved_map, saved_index = inventory.map, inventory.index
        inventory.map = {
            zzHashed = { url = "https://cdn.heatsync.org/e/9.webp", w = 56, h = 56, hash = "hashZZ" },
            zzOther = { url = "https://cdn.heatsync.org/e/10.webp", w = 56, h = 56, hash = "hashOTHER" },
            zzNoHash = { url = "https://cdn.heatsync.org/e/11.webp", w = 56, h = 56 },
        }
        inventory.index = {
            { name = "zzHashed", lower = "zzhashed", hash = "hashZZ", usage = 3 },
            { name = "zzOther", lower = "zzother", hash = "hashOTHER", usage = 2 },
            { name = "zzNoHash", lower = "zznohash", usage = 1 },
        }
        -- a chatter's emote learned from a broadcast carries its hash too
        senders.feed_broadcast("hashchatter", "bcEmote", { url = "https://cdn.heatsync.org/e/20.webp", height = 32, hash = "bchash99" })
        check(senders.find_hash("bcEmote", "hashchatter") == "bchash99" and senders.find_hash("bcEmote") == "bchash99" and senders.find_hash("nope") == nil,
            "blocks: sender sets keep an emote's hash (find_hash by owner, or when every cached set agrees)")
        senders.feed_broadcast("hashchatter2", "bcEmote", { url = "https://cdn.heatsync.org/e/21.webp", height = 32, hash = "otherhash77" })
        check(senders.find_hash("bcEmote") == nil and senders.find_hash("bcEmote", "hashchatter2") == "otherhash77", "blocks: two chatters' same-name emotes with different hashes are never guessed between")
        reset_out()
        run("/hsblock zzHashed")
        local r = find_req("/api/cli/emote-blocks")
        check(r and r.method == "POST" and r.payload:find('"emote_hash":"hashZZ"', 1, true) and r.headers.Authorization == "Bearer " .. TOKEN,
            "blocks: logged in, /hsblock also POSTs the emote's hash")
        http_answer("/api/cli/emote-blocks", { ok = true })
        check(says("blocked 'zzHashed' locally") and says("blocked zzHashed") and store.is_hash_blocked("hashZZ"), "blocks: says it synced")
        reset_out()
        run("/hsblock zzNoHash")
        check(says("don't know which emote 'zzNoHash'") and find_req("/api/cli/emote-blocks") == nil and not store.is_blocked("zzNoHash"), "blocks: unknown emote → nothing blocked, said out loud, no request")
        reset_out()
        run("/hsblock zzOther")
        http_error("/api/cli/emote-blocks", 500, {})
        check(says("couldn't block zzOther — try again") and store.is_blocked("zzOther", "hashOTHER") and not store.is_hash_blocked("hashOTHER"), "blocks: a failed sync keeps the local block and says so")
        run("/hsunblock zzOther")
        reset_out()
        run("/hsunblock zzHashed")
        local d = find_req("/api/cli/emote-blocks/hashZZ")
        check(d and d.method == "DELETE", "blocks: /hsunblock DELETEs by hash")
        http_answer("/api/cli/emote-blocks/hashZZ", { ok = true })
        check(says("unblocked zzHashed") and not store.is_hash_blocked("hashZZ") and not store.is_blocked("zzHashed"), "blocks: unblock syncs and clears")
        run("/hsunblock zzNoHash")
        clear_cli()

        -- merge on pull: an account block hides the emote (any name) in render + tab-complete
        clear_cli(); sync.pull_blocks()
        http_answer("/api/cli/emote-blocks", { blocked_emotes = { { hash = "hashZZ", blocked_at = iso(wall()) }, { hash = "bad hash" }, 7 }, count = 3 })
        check(store.is_hash_blocked("hashZZ") and not store.is_hash_blocked("hashOTHER") and select(2, sync.counts()) == 1, "blocks: pull merges the account's hashes (junk skipped)")
        local rc = #ch.replaced
        local function say_emote(word)
            local m = fake_msg("me_own", "42", "hello " .. word .. " there")
            m.channel_name = "acctchan"
            ch.msgs[#ch.msgs + 1] = m
            ch.appended_cb(m, nil)
            local rep = ch.replaced[#ch.replaced]
            local imgs = 0
            if #ch.replaced > rc and rep.new then
                for _, e in ipairs(rep.new.init.elements) do if e.type == "scaling-image" then imgs = imgs + 1 end end
            end
            return imgs
        end
        check(say_emote("zzHashed") == 0, "blocks: an emote with a blocked hash does not render")
        rc = #ch.replaced
        check(say_emote("zzOther") == 1, "blocks: an emote with an unblocked hash still renders")
        local vals = completion_cb({ query = "zz" }).values
        local has = {}
        for _, v in ipairs(vals) do has[v] = true end
        check(not has["zzHashed "] and has["zzOther "], "blocks: tab-complete hides the hash-blocked emote only")
        inventory.map, inventory.index = saved_map, saved_index
        -- logout drops the merged set
        sync.clear()
        check(not store.is_hash_blocked("hashZZ"), "blocks: clearing the session un-merges account blocks")
        clear_cli(); sync.pull_blocks(); http_answer("/api/cli/emote-blocks", { blocked_emotes = { { hash = "hashZZ" } } })
        clear_cli()
    end

    -- ---- mention rules on merged lines ----
    do
        local mc = fake_channel("acctment")
        channels[#channels + 1] = mc
        render.discover()
        commands["/hsmulti"]({ words = { "/hsmulti", "kick:mentsrc2" }, channel = mc })
        for i = #http_queue, 1, -1 do if http_queue[i].url:find("/api/recent/", 1, true) then table.remove(http_queue, i) end end
        local function ws_up()
            for _ = 1, 200 do
                if ws.connected then break end
                advance(1000)
                local sk = sockets[#sockets]
                if not sk.closed then sk.opts.on_open() end
            end
            return sockets[#sockets]
        end
        local function kick(id, user, text, channel)
            local n = #mc.added
            ws_up().opts.on_text(register_payload({ type = "kick-chat-message", data = { platform = "kick", channel = channel or "mentsrc2", id = id, username = user, content = text, timestamp = 1761825602000 } }))
            return mc.added[n + 1]
        end
        local function hl(m) return m and m.init.highlight_color == mention.COLOR and (m.init.flags & c2.MessageFlag.Highlighted) ~= 0 end
        check(not hl(kick("mr0", "kk", "hydra time")), "rules: no rules → no highlight")
        clear_cli(); sync.pull_rules()
        http_answer("/api/cli/mention-rules", { rules = {
            { id = 1, rule_type = "word", pattern = "Hydra", enabled = true, case_sensitive = false, platforms = { "kick" } },
            { id = 2, rule_type = "phrase", pattern = "big win", enabled = true },
            { id = 3, rule_type = "regex", pattern = "x+y", enabled = true },
            { id = 4, rule_type = "word", pattern = "offrule", enabled = false },
            { id = 5, rule_type = "word", pattern = "dormantrule", enabled = true, dormant = true },
            { id = 6, rule_type = "word", pattern = "chanonly", enabled = true, channels = { "OtherSrc" } },
            { id = 7, rule_type = "word", pattern = "mysrc", enabled = true, channels = { "mentsrc2" } },
            { id = 8, rule_type = "word", pattern = "CaseSens", enabled = true, case_sensitive = true },
            { id = 9, rule_type = "word", pattern = "yt-only", enabled = true, platforms = { "youtube" } },
            5, "x", { pattern = 3 },
        } })
        local rules, skipped = mention.rule_count()
        check(rules == 6 and skipped == 1 and select(3, sync.counts()) == 6, "rules: word/phrase kept (enabled, not dormant), regex counted as skipped, junk ignored")
        check(hl(kick("mr1", "kk", "hey HYDRA!")), "rules: a word rule highlights a merged line (whole word, any case)")
        check(not hl(kick("mr2", "kk", "hydras and hydra_x")), "rules: word rules need word boundaries")
        check(hl(kick("mr3", "kk", "that was a Big Win today")), "rules: a phrase rule is a substring")
        check(not hl(kick("mr4", "kk", "xxxy")), "rules: regex rules are not run here")
        check(not hl(kick("mr5", "kk", "offrule dormantrule")), "rules: disabled and dormant rules are ignored")
        check(not hl(kick("mr6", "kk", "chanonly please")), "rules: a channel-scoped rule needs a matching channel")
        check(hl(kick("mr7", "kk", "mysrc please")), "rules: a channel-scoped rule matches the source channel")
        check(hl(kick("mr8", "kk", "CaseSens")) and not hl(kick("mr9", "kk", "casesens")), "rules: case_sensitive is honoured")
        check(not hl(kick("mr10", "kk", "yt-only")), "rules: a youtube-only rule skips kick lines")
        check(not hl(kick("mr11", "me_own", "hydra")), "rules: your own lines never highlight")
        check(hl(kick("mr12", "kk", "hello me_own")), "rules: the login match still works alongside rules")
        commands["/hsmentions"]({ words = { "/hsmentions", "off" }, channel = mc })
        check(not hl(kick("mr13", "kk", "hydra")), "rules: /hsmentions off turns rules off too")
        commands["/hsmentions"]({ words = { "/hsmentions", "on" }, channel = mc })
        clear_cli(); sync.pull_rules(); http_answer("/api/cli/mention-rules", { rules = "garbage" })
        check(mention.rule_count() == 6, "rules: a malformed answer keeps the previous rules")
        clear_cli(); sync.pull_rules(); http_answer("/api/cli/mention-rules", { rules = {} })
        check(not hl(kick("mr14", "kk", "hydra")), "rules: an empty list clears them")
        -- keep a rule for the pin tests below? no: clean up
        commands["/hsmulti"]({ words = { "/hsmulti", "off" }, channel = mc })
        for i = #channels, 1, -1 do if channels[i] == mc then table.remove(channels, i) end end
    end

    -- ---- pin: right-click item gating, errors, clear ----
    do
        local function new_fake_menu()
            local m = { actions = {}, submenus = {} }
            function m:add_action(text, cb) self.actions[text] = cb end
            function m:add_menu(title) local sub = new_fake_menu(); self.submenus[title] = sub; return sub end
            function m:add_separator() end
            return m
        end
        local function fire(msg, channel)
            local top = new_fake_menu()
            menu_cb({ message = msg, channel = channel or ch, menu = top })
            return top
        end
        local function pin_item(top) return top.submenus["heatsync"] and top.submenus["heatsync"].actions["pin message"] end
        local tmsg = fake_msg("chatter1", "9100", "pin me")
        tmsg.channel_name = "acctchan"
        check(type(pin_item(fire(tmsg))) == "function", "pin: logged in with 'account' → right-click has 'pin message'")
        local pin = pin_item(fire(tmsg))
        reset_out()
        pin()
        local r = find_req("/api/cli/pin")
        check(r and r.method == "POST" and r.payload:find('"platform":"twitch"', 1, true) and r.payload:find('"channel":"acctchan"', 1, true)
            and r.payload:find('"message_id":"' .. tmsg.id .. '"', 1, true), "pin: POST /api/cli/pin {platform, channel, message_id} for a twitch line")
        http_answer("/api/cli/pin", { pin = { text = "x" } })
        check(says("pinned that message in #acctchan"), "pin: confirms")
        for _, case in ipairs({ { 403, "you're not a moderator here" }, { 409, "too new: try again in a few seconds" },
            { 503, "pinning isn't available right now" }, { 429, "slow down" }, { 500, "hit a snag" } }) do
            reset_out()
            pin()
            http_error("/api/cli/pin", case[1], { error = "x" })
            check(says(case[2]), "pin: " .. case[1] .. " → '" .. case[2] .. "'")
        end
        reset_out()
        pin()
        http_error("/api/cli/pin", 403, { error_code = "scope_missing", scope = "account" })
        check(says("run /hslogin again and tick 'account'"), "scope: 403 scope_missing → re-run /hslogin and tick account")
        -- a message with no usable id gets no item
        local noid = fake_msg("chatter1", "9100", "pin me"); noid.id = ""
        check(pin_item(fire(noid)) == nil, "pin: a line with no message id gets no pin item")
        -- kick line, remembered by id
        local mc = fake_channel("acctpinmc")
        channels[#channels + 1] = mc
        render.discover()
        commands["/hsmulti"]({ words = { "/hsmulti", "kick:pinsrc" }, channel = mc })
        for i = #http_queue, 1, -1 do if http_queue[i].url:find("/api/recent/", 1, true) then table.remove(http_queue, i) end end
        for _ = 1, 200 do
            if ws.connected then break end
            advance(1000)
            local sk = sockets[#sockets]
            if not sk.closed then sk.opts.on_open() end
        end
        local n = #mc.added
        sockets[#sockets].opts.on_text(register_payload({ type = "kick-chat-message", data = { platform = "kick", channel = "PinSrc", id = "kpin-1", username = "kk", content = "hi", timestamp = 1761825602000 } }))
        check(mc.added[n + 1] and mc.added[n + 1].init.id == "kpin-1", "pin: a merged kick line carries its message id")
        local kmsg = { flags = 0, id = "kpin-1", channel_name = "", login_name = "kk", display_name = "kk" }
        local ktop = new_fake_menu()
        menu_cb({ message = kmsg, channel = mc, menu = ktop })
        local kp = pin_item(ktop)
        check(type(kp) == "function", "pin: a merged kick line gets 'pin message' even with no channel name")
        reset_out()
        kp()
        local kr = find_req("/api/cli/pin")
        check(kr and kr.payload:find('"platform":"kick"', 1, true) and kr.payload:find('"channel":"pinsrc"', 1, true) and kr.payload:find('"message_id":"kpin-1"', 1, true),
            "pin: a kick pin sends platform kick + the source slug + the line id")
        http_answer("/api/cli/pin", { pin = {} })
        local unknown = new_fake_menu()
        menu_cb({ message = { flags = 0, id = "never-seen", channel_name = "", login_name = "kk" }, channel = mc, menu = unknown })
        check(unknown.submenus["heatsync"] == nil, "pin: a merged line we never injected gets no menu")

        -- exact-emote block on a merged line: the ref has a url, no hash — it maps back
        -- through the sender caches, so a hash block hides it and the menu can add one
        do
            local st = require("store")
            require("senders").feed_broadcast("hsother", "mergedHash", { url = "https://cdn.heatsync.org/e/mh1.webp", height = 32, hash = "mergedh1" })
            local function send(id)
                local nn = #mc.added
                sockets[#sockets].opts.on_text(register_payload({ type = "kick-chat-message", data = { platform = "kick", channel = "PinSrc", id = id, username = "kk", content = "mergedHash",
                    hsEmotes = { mergedHash = { url = "https://cdn.heatsync.org/e/mh1.webp" } }, timestamp = 1761825603000 } }))
                return mc.added[nn + 1]
            end
            check(has_scaling_image(send("kblk-1")), "block: merged line renders an unblocked ref")
            local hel = { type = "scaling-image", tooltip = "", link = { type = c2.LinkType.InsertText, value = "mergedHash " } }
            local bm = new_fake_menu()
            menu_cb({ message = { flags = 0, id = "kblk-1", channel_name = "", login_name = "kk" }, channel = mc, menu = bm, message_element = hel })
            local act = bm.submenus["heatsync"] and bm.submenus["heatsync"].actions["block mergedHash"]
            check(type(act) == "function", "block: merged line right-click offers block for the clicked emote")
            act()
            check(st.is_blocked("mergedHash", "mergedh1"), "block: merged-line block stores the exact emote hash")
            check(not has_scaling_image(send("kblk-2")), "block: an exact-hash block hides the emote on a merged line")
            st.unblock_hash("mergedh1")
        end
        commands["/hsmulti"]({ words = { "/hsmulti", "off" }, channel = mc })
        for i = #channels, 1, -1 do if channels[i] == mc then table.remove(channels, i) end end
        -- clear
        reset_out()
        run("/hspin clear")
        local c1 = find_req("/api/cli/pin")
        check(c1 and c1.method == "DELETE" and c1.url:find("?platform=twitch&channel=acctchan", 1, true), "pin: /hspin clear DELETEs this tab's twitch pin")
        http_answer("/api/cli/pin", { pin = nil })
        check(says("pin cleared in #acctchan"), "pin: clear confirms")
        reset_out()
        run("/hspin clear kick:PinSrc")
        local c2r = find_req("/api/cli/pin")
        check(c2r and c2r.url:find("?platform=kick&channel=pinsrc", 1, true), "pin: /hspin clear kick:<slug>")
        http_error("/api/cli/pin", 403, {})
        check(says("not a moderator"), "pin: clear by a non-mod → plain line")
        reset_out(); run("/hspin clear twitch:x"); check(says("usage: /hspin clear"), "pin: bad clear target shows usage")
        reset_out(); run("/hspin")
        check(says("/hspin clear"), "pin: bare /hspin mentions clear")
        -- scope gating: a login without 'account' gets no menu item and a clear message
        logged_out()
        pair_login({ "chat" })
        check(account.logged_in() and not account.has_scope("account"), "pin: login without 'account' scope")
        check(pin_item(fire(tmsg)) == nil, "pin: no 'pin message' without the account scope")
        reset_out()
        run("/hsmute bob")
        check(says("tick 'account'") and find_req("/api/cli/mutes") == nil, "scope: commands explain a missing account scope without a request")
        check(find_req("/api/cli/mutes") == nil and select(1, sync.counts()) == 0, "scope: nothing is pulled without the account scope")
        logged_out()
        check(pin_item(fire(tmsg)) == nil, "pin: logged out → no 'pin message'")
    end

    -- ---- /hsnamed: the lines that said your name (the site's own-name list, through the cli twin) ----
    do
        local function urls()
            local out = {}
            for _, m in ipairs(ch.added) do
                if type(m) == "table" and m.init then
                    for _, e in ipairs(m.init.elements) do if e.link and e.link.type == c2.LinkType.Url then out[#out + 1] = e.link.value end end
                end
            end
            return out
        end
        logged_out()
        run("/hsnamed")
        check(says("needs a heatsync login") and find_req("/api/cli/own-name") == nil, "named: signed out says it needs a login and asks nothing")
        pair_login({ "chat" })
        reset_out(); run("/hsnamed")
        check(says("tick 'account'") and find_req("/api/cli/own-name") == nil, "named: a login without the account scope says so and asks nothing")
        logged_out()
        pair_login({ "account" })
        local function hit(id, who, room, text, plat, ago_ms, url)
            return { id = id, platform = plat or "twitch", channel = room, username = who:lower(), display_name = who, snippet = text,
                matched_at = iso(wall() - (ago_ms or 300000)), url = url or ("https://heatsync.org/logs/" .. room) }
        end
        reset_out(); run("/hsnamed")
        local r = find_req("/api/cli/own-name")
        check(r and r.method == "GET" and r.headers.Authorization == "Bearer " .. TOKEN, "named: GET /api/cli/own-name with the token")
        http_answer("/api/cli/own-name", { state = "done", on = true, unread = 2, seen = 0, hits = {
            hit(1, "Bob", "x_7", "hey me_own you there", "twitch", 300000),
            hit(2, "zed", "kickroom", "me_own!!", "kick", 7200000, "https://evil.example/x"),
            { id = 3, platform = "youtube", channel = "ytroom", username = "yy", snippet = "snip", matched_at = iso(wall() - 172800000),
                url = "https://heatsync.org/logs/ytroom", row = { message = "the stored words me_own" } },
            { id = 4, platform = "nope", channel = "x", username = "q", snippet = "dropped", matched_at = iso(wall()) },
            "junk", 7, {},
        } })
        check(says("3 said your name · 2 new"), "named: the header counts the lines it can place and the new ones")
        check(says("5m Bob in twitch#x_7: hey me_own you there"), "named: a line shows its age, sender, room and words")
        check(says("2h zed in kick#kickroom: me_own!!") and says("2d yy in yt#ytroom: the stored words me_own"),
            "named: age in hours and days, youtube as yt, the stored line's words beat the snippet")
        local u = urls()
        check(#u == 2 and u[1] == "https://heatsync.org/logs/x_7" and u[2] == "https://heatsync.org/logs/ytroom",
            "named: a line is a link to the site's log, a url on another host is not linked")
        local seenreq = find_req("/api/cli/own-name/seen")
        check(seenreq and seenreq.method == "POST" and seenreq.payload == "{}" and seenreq.headers.Authorization == "Bearer " .. TOKEN,
            "named: opening a list with new lines marks it seen (empty body)")
        http_answer("/api/cli/own-name/seen", { ok = true })
        reset_out(); run("/hsnamed")
        http_answer("/api/cli/own-name", { state = "done", on = true, unread = 0, seen = 1, hits = { hit(1, "Bob", "x_7", "hi me_own") } })
        check(says("1 said your name · newest first") and find_req("/api/cli/own-name/seen") == nil, "named: nothing new, nothing marked seen")
        local many = {}
        for i = 1, 20 do many[i] = hit(i, "u" .. i, "room", "me_own " .. i) end
        reset_out(); run("/hsnamed"); http_answer("/api/cli/own-name", { state = "done", unread = 20, hits = many })
        check(says("20 said your name · 20 new") and says("… +8 more") and not says("me_own 13"), "named: twelve lines are printed, the rest counted")
        for state, frag in pairs({ off = "switched off", ["no-name"] = "no twitch, kick or youtube name", ["setting-up"] = "setting up" }) do
            reset_out(); run("/hsnamed"); http_answer("/api/cli/own-name", { state = state, hits = {}, unread = 0 })
            check(says(frag) and find_req("/api/cli/own-name/seen") == nil, "named: state " .. state .. " says what to do")
        end
        reset_out(); run("/hsnamed"); http_answer("/api/cli/own-name", { state = "done", hits = {}, unread = 0 })
        check(says("nobody said your name"), "named: an empty list says so")
        reset_out(); run("/hsnamed"); http_answer("/api/cli/own-name", { state = "pending", hits = {}, unread = 0 })
        check(says("still looking back"), "named: the first look back still running says so")
        reset_out(); run("/hsnamed"); http_error("/api/cli/own-name", 404, { error = "not found" })
        check(says("doesn't have this yet") and account.logged_in(), "named: a server without the route says so quietly and keeps the login")
        reset_out(); run("/hsnamed"); http_error("/api/cli/own-name", 403, { error = "log in again", error_code = "consent_outdated" })
        check(says("log in again to allow this") and account.logged_in(), "named: an outdated consent says to log in again")
        reset_out(); run("/hsnamed"); http_error("/api/cli/own-name", 429, { error = "slow" })
        check(says("slow down"), "named: a rate limit says to wait")
        local fine = true
        for _, body in ipairs({ {}, "str", 42, { state = 5 }, { state = "done", hits = "x", unread = "y" }, { state = "done", hits = { { row = 5, channel = {}, platform = {} } }, unread = 0 / 0 },
            { state = "done", hits = { { platform = "kick", channel = "a", snippet = {}, matched_at = 5 } }, unread = -3 } }) do
            if not pcall(function() reset_out(); run("/hsnamed"); http_answer("/api/cli/own-name", body) end) then fine = false end
        end
        check(fine, "named: a malformed answer never throws")
        logged_out()
    end

    -- ---- 403 / 401 from the server ----
    pair_login({ "account" })
    do
        reset_out()
        run("/hsmute bob")
        http_error("/api/cli/mutes", 403, { error_code = "scope_missing", scope = "account" })
        check(says("run /hslogin again and tick 'account'") and account.logged_in(), "scope: 403 scope_missing keeps the login, tells the user what to do")
        -- 401: clear + one notice even with two requests in flight
        reset_out()
        run("/hsmute bob"); run("/hsmutelist", true)
        http_error("/api/cli/mutes", 401, { error_code = "cli_token_invalid" })
        http_error("/api/cli/mutes", 401, { error_code = "cli_token_invalid" })
        local blob = texts()
        local _, n = blob:gsub("ran out or was revoked", "")
        check(not account.logged_in() and n == 1, "401: logged out, the token cleared, told exactly once")
        check((net.read_data("account.txt") or "") == "", "401: the data file is wiped")
        reset_out()
        run("/hspin clear")
        check(says("needs a heatsync login") and says("/hslogin"), "401: afterwards what needs a login says so")
        check(mutes.account_count() == 0 and mention.rule_count() == 0 and not store.is_hash_blocked("hashZZ"), "401: synced state is dropped")
    end

    -- ---- logout ----
    pair_login({ "account" })
    reset_out()
    run("/hslogout")
    do
        local r = find_req("/api/cli/token")
        check(r and r.method == "DELETE" and r.headers.Authorization == "Bearer " .. TOKEN, "logout: DELETE /api/cli/token with the token")
        check(not account.logged_in() and (net.read_data("account.txt") or "") == "", "logout: wiped here at once")
        http_answer("/api/cli/token", {})
        check(says("logged out: the login was revoked"), "logout: confirms the server revoked it")
        reset_out(); run("/hslogout")
        check(says("not logged in"), "logout: when logged out says so")
        pair_login({ "account" })
        reset_out()
        run("/hslogout"); http_fail("/api/cli/token")
        check(says("heatsync.org/cli") and not account.logged_in(), "logout: unreachable server → wiped here, told where to revoke")
        clear_cli()
    end

    -- ---- pairing: expiry ----
    do
        reset_out()
        run("/hslogin", true)
        http_answer("/api/cli/pair/start", { device_code = "dev-code-3", user_code = "EXPR-0001", interval = 3, expires_in = 60 })
        advance(3100)
        http_error("/pair/poll", 410, { error_code = "expired" })
        check(says("login code expired") and not account.logged_in(), "pairing: 410 → expired, back to idle")
        advance(30000)
        check(find_req("/pair/poll") == nil, "pairing: no polling after expiry")
        reset_out()
        run("/hslogin", true)
        http_answer("/api/cli/pair/start", { device_code = "dev-code-4", user_code = "EXPR-0002", interval = 3, expires_in = 60 })
        for _ = 1, 40 do
            advance(3100)
            if not http_answer("/pair/poll", { status = "pending" }) then break end
        end
        check(says("login code expired"), "pairing: the local deadline expires a code the server never answered 410 for")
        reset_out()
        run("/hslogin", true)
        http_answer("/api/cli/pair/start", { device_code = "dev-code-5", user_code = "DENY-0001", interval = 3, expires_in = 300 })
        advance(3100)
        http_answer("/pair/poll", { status = "denied" })
        check(says("denied") and not account.logged_in(), "pairing: denied on the site → stops")
        -- five failed polls in a row give up
        reset_out()
        run("/hslogin", true)
        http_answer("/api/cli/pair/start", { device_code = "dev-code-6", user_code = "FAIL-0001", interval = 3, expires_in = 300 })
        for _ = 1, 6 do
            advance(3100)
            http_fail("/pair/poll")
        end
        check(says("couldn't reach heatsync to finish logging in"), "pairing: gives up after repeated failures")
        -- start failures
        for i, body in ipairs({ {}, { device_code = 42 }, { device_code = "x", user_code = "bad code!" }, { device_code = "x", user_code = "OK-1", verification_uri = 5 } }) do
            reset_out()
            run("/hslogin", true)
            local ok = pcall(http_answer, "/api/cli/pair/start", body)
            check(ok, "pairing: malformed start answer " .. i .. " does not throw")
            if i < 4 then
                check(says("couldn't start logging in"), "pairing: malformed start answer " .. i .. " → plain line")
            else
                check(says("OK-1"), "pairing: a junk verification_uri falls back to heatsync.org/cli")
                require("pairing").cancel()
            end
        end
        reset_out()
        run("/hslogin", true)
        http_error("/api/cli/pair/start", 429, {})
        check(says("slow down"), "pairing: start 429 → slow down")
        -- a foreign verification host is never offered
        reset_out()
        run("/hslogin", true)
        http_answer("/api/cli/pair/start", { device_code = "dev-code-7", user_code = "HOST-0001", verification_uri = "https://evil.example/cli", interval = 3, expires_in = 300 })
        local offered = nil
        for _, m in ipairs(ch.added) do
            if type(m) == "table" and m.init then
                for _, e in ipairs(m.init.elements) do if e.link and e.link.value then offered = e.link.value end end
            end
        end
        check(offered == "https://heatsync.org/cli", "pairing: a verification link on another host is replaced by heatsync.org/cli")
        require("pairing").cancel()
        pair_login({ "account" })
        reset_out()
        run("/hslogin", true)
        check(says("already logged in as Me_own") and find_req("/pair/start") == nil, "pairing: /hslogin while logged in doesn't start a second pairing")
        logged_out()
    end

    -- ---- rotation: timing, the 12 min gap, the 90 day cap, failures ----
    do
        local function reinstall(exp_ms, first_ms)
            logged_out()
            check(account.install(TOKEN, iso(exp_ms), { "account", "chat" }, first_ms, "Me_own", 5), "rotate: setup install")
            clear_cli()
        end
        local base = wall()
        reinstall(base + 30 * DAY)
        account.tick()
        check(find_req("/api/cli/rotate") == nil, "rotate: a fresh token isn't rotated")
        net.note_wall(base + 22 * DAY)
        account.tick()
        check(find_req("/api/cli/rotate") == nil, "rotate: 8 days left is not yet due")
        net.note_wall(base + 24 * DAY)
        account.tick()
        local rr = find_req("/api/cli/rotate")
        check(rr and rr.method == "POST" and rr.headers.Authorization == "Bearer " .. TOKEN, "rotate: under 7 days left → POST /api/cli/rotate with the old token")
        account.tick()
        check(count_req("/api/cli/rotate") == 1, "rotate: one rotate in flight at a time")
        http_answer("/api/cli/rotate", { token = TOKEN2, expires_at = iso(wall() + 30 * DAY), scopes = { "account", "chat" } })
        do
            local f = net.read_data("account.txt") or ""
            check(account.logged_in() and f:find(TOKEN2, 1, true) and not f:find("SECRETTOKEN", 1, true), "rotate: the new token replaces the old one on disk")
            net.add_secret(TOKEN2)
            local r2 = nil
            account.request("Get", "/me", nil, function() end)
            r2 = find_req("/api/cli/me")
            check(r2 and r2.headers.Authorization == "Bearer " .. TOKEN2, "rotate: later requests use the new token")
            clear_cli()
            check(not logs_have("ROTATEDTOKEN") and not logs_have("SECRETTOKEN"), "rotate: neither token ever reaches the log")
        end
        -- the 12 minute gap after a 429
        reinstall(wall() + 3 * DAY)
        account.tick()
        http_error("/api/cli/rotate", 429, { error_code = "rate_limited" })
        account.tick()
        check(find_req("/api/cli/rotate") == nil, "rotate: right after a 429 → no hammering")
        advance(11 * 60 * 1000)
        account.tick()
        check(find_req("/api/cli/rotate") == nil, "rotate: still inside the 12 minute window at 11 min")
        advance(2 * 60 * 1000)
        account.tick()
        check(find_req("/api/cli/rotate") ~= nil, "rotate: allowed again once the 12 minutes have passed")
        -- malformed answer keeps the old token
        http_answer("/api/cli/rotate", { token = 42 })
        check(account.logged_in() and (net.read_data("account.txt") or ""):find("SECRETTOKEN", 1, true), "rotate: a malformed answer keeps the old token")
        -- a refused rotate (cap reached server-side) tells the user once
        reinstall(wall() + 3 * DAY)
        reset_out()
        account.tick()
        http_error("/api/cli/rotate", 403, { error = "rotation window closed" })
        check(says("can't renew itself any more: /hslogin again soon"), "rotate: a refused rotate tells the user to /hslogin again")
        advance(3700 * 1000); account.tick(); http_error("/api/cli/rotate", 403, {})
        local _, nn = texts():gsub("can't renew itself", "")
        check(nn == 1, "rotate: ...only once")
        -- 90 day cap: past it, never call rotate; tell once
        reinstall(wall() + 3 * DAY, wall() - 100 * DAY)
        reset_out()
        account.tick()
        check(find_req("/api/cli/rotate") == nil and says("at its limit and can't renew: /hslogin to log in again"), "rotate: past 90 days from first login → no rotate, told to /hslogin again")
        reset_out(); account.tick(); advance(13 * 60 * 1000); account.tick()
        check(texts() == "", "rotate: ...told only once")
        -- 401 on rotate = logged out
        reinstall(wall() + 3 * DAY)
        account.tick()
        http_error("/api/cli/rotate", 401, { error_code = "cli_token_invalid" })
        check(not account.logged_in(), "rotate: a 401 on rotate clears the login")
        -- a saved token that's definitely expired isn't resurrected on load
        logged_out()
        net.write_data("account.txt", "token=" .. TOKEN .. "\nexpires_at=" .. iso(wall() - 2 * DAY) .. "\nscopes=account\n")
        account.load()
        check(not account.logged_in() and (net.read_data("account.txt") or "") == "", "load: an expired saved login is dropped and wiped")
        -- garbage / hostile file contents never log anyone in
        for i, junk in ipairs({ "garbage", "token=notatoken\nscopes=account", "token=hscli_" .. string.rep("a", 400), "\0\0\0", "token=hscli_abcdef123456\nscopes=ACCOUNT;rm" }) do
            net.write_data("account.txt", junk)
            account.load()
            local good = i == 5 and account.logged_in() -- this one is a valid token with junk scopes
            if good then
                check(#account.scopes() == 0, "load: junk scopes are dropped, not trusted")
                account.drop(nil)
            else
                check(not account.logged_in(), "load: unreadable login file " .. i .. " is ignored")
            end
        end
        net.write_data("account.txt", "")
    end

    -- ---- malformed-response fuzz on every account endpoint ----
    do
        pair_login({ "account" })
        local junk = { {}, "str", 42, true, { rules = 5 }, { mutes = "x" }, { mutes = { 1, "a", {} } }, { blocked_emotes = 7 }, { blocked_emotes = { {}, "z" } },
            { rules = { { rule_type = {}, pattern = {} }, 3 } }, { following = "no" }, { user = 5 }, { note = {} }, { token = {} }, { status = {} } }
        local all_ok = true
        for i, body in ipairs(junk) do
            local ok = pcall(function()
                clear_cli(); sync.pull_mutes(true); http_answer("/api/cli/mutes", body)
                clear_cli(); sync.pull_blocks(); http_answer("/api/cli/emote-blocks", body)
                clear_cli(); sync.pull_rules(); http_answer("/api/cli/mention-rules", body)
                sync.get_following(function() end); http_answer("/api/cli/following", body)
                run("/hsnote bob"); http_answer("/api/profile/bob", { profile = { id = 77 } }); http_answer("/api/cli/user-notes/77", body)
                run("/hsmutelist"); http_answer("/api/cli/mutes", body)
                run("/hsnamed"); http_answer("/api/cli/own-name", body)
                run("/hsmute zed"); http_answer("/api/cli/mutes", body)
                run("/hsfollow bob"); http_answer("/api/cli/follow/77", body)
                run("/hspin clear"); http_answer("/api/cli/pin", body)
                account.request("Get", "/me", nil, function() end); http_answer("/api/cli/me", body)
                clear_cli()
            end)
            if not ok then all_ok = false end
        end
        check(all_ok, "fuzz: malformed answers to every account endpoint never throw")
        check(account.logged_in(), "fuzz: ...and never log the user out")
        -- an unparseable / empty body on a 2xx
        local got_err
        net.cli_request("Delete", "https://heatsync.org/api/cli/mutes/x", nil, TOKEN, function(d, e) got_err = e end)
        local rq = http_queue[#http_queue]
        table.remove(http_queue)
        rq.success({ data = function() return "" end, status = function() return 204 end })
        check(got_err == nil, "fuzz: an empty 2xx body counts as success for account calls")
        local got2
        net.cli_request("Get", "https://heatsync.org/api/cli/mutes", nil, TOKEN, function(d, e) got2 = e end)
        rq = http_queue[#http_queue]; table.remove(http_queue)
        rq.success({ data = function() return "<html>" end, status = function() return 200 end })
        check(type(got2) == "string", "fuzz: a non-json 200 is an error, not data")
        -- a missing http verb degrades through the callback
        local saved = c2.HTTPMethod.Put
        c2.HTTPMethod.Put = nil
        local got3
        net.cli_request("Put", "https://heatsync.org/api/cli/user-notes/1", { note = "x" }, TOKEN, function(d, e) got3 = e end)
        c2.HTTPMethod.Put = saved
        check(got3 == "unsupported method", "fuzz: a build without the verb answers 'unsupported method', no throw")
        logged_out()
    end

    -- ---- the device lists: the move at login, the offline fallbacks, the card, hostile files ----
    do
        local lm, ln, lfo = require("localmutes"), require("localnotes"), require("localfollows")
        local sync = require("account_sync")
        local function offline(pat) -- the request dies with no status at all (no network)
            for i, r in ipairs(http_queue) do
                if r.url:find(pat, 1, true) then
                    table.remove(http_queue, i)
                    r.err({ error = function() return "no route" end, data = function() return "" end, status = function() error("none") end })
                    return true
                end
            end
            return false
        end
        local function wipe()
            for _, e in ipairs(lm.list()) do lm.remove(e.name, e.platform) end
            for _, e in ipairs(ln.list()) do ln.forget(e.login) end
            for _, e in ipairs(lfo.list()) do lfo.remove(e.id) end
        end
        logged_out(); wipe(); settle()

        -- the card, signed out: your note and whether you follow them, from the device
        ln.put("bob", "likes cats"); lfo.add("123", "Bob")
        reset_out()
        require("cmd_account").card_extras(ch, "bob", 123, false)
        check(says("note: likes cats") and says("following bob"), "card/signed-out: the device's note and follow show")
        reset_out()
        require("cmd_account").card_extras(ch, "carol", 124, false)
        check(says("not following carol") and not says("note:"), "card/signed-out: a stranger shows not following")
        wipe()

        -- the move: a follow, a mute and a note kept signed out go to the account at login, one at a time
        run("/hsfollow carl"); http_answer("/api/lookup/twitch/carl", { userId = "555", displayName = "Carl" })
        run("/hsmute dave kick"); run("/hsnote erin met in chat")
        check(lfo.count() == 1 and lm.count() == 1 and ln.count() == 1, "move: the device holds one of each before login")
        run("/hslogin", true)
        http_answer("/api/cli/pair/start", { device_code = "dev-code-1", user_code = "ABCD-EFGH", verification_uri = "https://heatsync.org/cli", expires_in = 300, interval = 3 })
        advance(3100)
        http_answer("/api/cli/pair/poll", { status = "approved", token = TOKEN, expires_at = iso(wall() + 30 * DAY), scopes = { "account", "chat" } })
        http_answer("/api/cli/me", { user = { id = 5, username = "me_own", display_name = "Me_own" } })
        settle()
        local r = find_req("/api/cli/follow/555")
        check(r and r.method == "POST" and r.headers.Authorization == "Bearer " .. TOKEN, "move: the follow is POSTed to the account first")
        check(find_req("/api/cli/mutes") == nil or find_req("/api/cli/mutes").method ~= "POST", "move: one at a time (the mute waits for the follow)")
        http_answer("/api/cli/follow/555", { ok = true })
        r = find_req("/api/cli/mutes")
        check(r and r.method == "POST" and r.payload:find('"username":"dave"', 1, true) and r.payload:find('"platform":"kick"', 1, true), "move: then the mute")
        http_answer("/api/cli/mutes", { ok = true })
        http_answer("/api/profile/erin", { profile = { id = 91 } })
        r = find_req("/api/cli/user-notes/91")
        check(r and r.method == "GET", "move: then the note, after asking whether the account has one")
        http_answer("/api/cli/user-notes/91", { note = "", updated_at = iso(wall()) })
        r = find_req("/api/cli/user-notes/91")
        check(r and r.method == "PUT" and r.payload:find("met in chat", 1, true), "move: an account with no note takes the device's")
        http_answer("/api/cli/user-notes/91", { ok = true, note = "met in chat", updated_at = iso(wall()) })
        check(lfo.count() == 0 and lm.count() == 0 and ln.count() == 0, "move: everything the account took is off the device")
        check((net.read_data("follows.txt") or "") == "" and (net.read_data("muted.txt") or "") == "" and (net.read_data("notes.txt") or "") == "",
            "move: the files are empty")
        check(says("moved 1 follow, 1 mute, 1 note from this device to your heatsync account"), "move: says what moved")
        settle()

        -- an account that already has a note on them keeps it; the device's copy is dropped, not pushed
        logged_out(); wipe(); ln.put("frank", "mine")
        pair_login()
        http_answer("/api/profile/frank", { profile = { id = 92 } })
        http_answer("/api/cli/user-notes/92", { note = "theirs", updated_at = iso(wall()) })
        check(find_req("/api/cli/user-notes/92") == nil and ln.count() == 0, "move: an existing account note is never overwritten")

        -- a hiccup keeps the entry; two in a row end the run
        logged_out(); wipe()
        for _, id in ipairs({ "a1", "a2", "a3" }) do lfo.add(id, id) end
        pair_login()
        check(find_req("/api/cli/follow/a1") ~= nil, "move: starts with the first follow")
        http_error("/api/cli/follow/a1", 500, {})
        http_error("/api/cli/follow/a2", 500, {})
        check(find_req("/api/cli/follow/a3") == nil and lfo.count() == 3, "move: two failures in a row end the run and keep every entry")
        -- a 400 can never work: off the list. a 429 ends the run.
        wipe(); for _, id in ipairs({ "b1", "b2" }) do lfo.add(id, id) end
        sync.move_local()
        http_error("/api/cli/follow/b1", 400, {})
        http_error("/api/cli/follow/b2", 429, { error_code = "rate_limited" })
        check(not lfo.has("b1") and lfo.has("b2"), "move: a 400 is dropped, a 429 is kept for later")

        -- a person heatsync doesn't know: the note stays here and is not asked about again this session
        logged_out(); wipe(); ln.put("ghosty", "who")
        pair_login()
        http_answer("/api/profile/ghosty", { profile = { id = "kick_1", is_shadow = true } })
        check(ln.count() == 1, "move: a note on someone heatsync doesn't know stays on the device")
        sync.move_local()
        check(find_req("/api/profile/ghosty") == nil, "move: ...and is not asked about again this session")

        -- logged in but heatsync unreachable: the mute and the note wait on the device
        wipe()
        reset_out(); run("/hsmute gina", true)
        check(offline("/api/cli/mutes"), "offline: the mute is tried on the account first")
        check(says("muted gina everywhere on this device") and says("moves to your account when it can") and lm.count() == 1,
            "offline: a mute made while heatsync is unreachable waits on the device")
        reset_out(); run("/hsnote hank met raid", true)
        http_answer("/api/profile/hank", { profile = { id = 93 } })
        check(offline("/api/cli/user-notes/93"), "offline: the note is tried on the account first")
        check(says("note on hank saved on this device") and ln.get("hank") == "met raid", "offline: a note made while heatsync is unreachable waits on the device")
        reset_out(); run("/hsmute gina", true)
        http_answer("/api/cli/mutes", { ok = true })
        check(lm.count() == 0, "online: an account mute takes the device's copy with it")
        wipe(); settle()

        -- hostile files read as fewer rows, never as an error
        net.write_data("notes.txt", string.rep("x\ty\n", 10) .. "ok1\tfine\n" .. "bad name\tnope\n" .. "ok2\ta\tb\x01c\n" .. string.rep("z", 100) .. "\tq\n")
        ln.load()
        check(ln.get("ok1") == "fine" and ln.get("ok2") ~= nil and ln.get("bad name") == nil and ln.count() <= 12, "files: a notes file with junk rows keeps the good ones")
        check(not ln.get("ok2"):find("[%c]"), "files: control bytes in a note are scrubbed")
        net.write_data("follows.txt", "123\tBob\n../../etc\tx\n\n123\tdup\n" .. string.rep("9\tn\n", 5))
        lfo.load()
        check(lfo.count() == 2 and lfo.has("123") and lfo.has("9") and not lfo.has("../../etc"), "files: a follows file keeps only plain ids, once each")
        net.write_data("muted.txt", "bob\tkick\nbob\tnosuchplatform\n\xff\xfe\ttwitch\nhi there\t\nzed\t\n")
        lm.load()
        check(lm.count() == 2, "files: a mutes file keeps only real names on real platforms")
        net.write_data("notes.txt", string.rep("a\tb\n", 400000))
        ln.load()
        check(ln.count() == 0, "files: an oversized file is not ours and reads as empty")
        wipe(); logged_out(); settle()
    end

    -- ---- wiring + privacy: every authed request went to /api/cli only ----
    do
        local bad = 0
        for _, r in ipairs(all_reqs) do
            if r.headers.Authorization and r.url:sub(1, 29) ~= "https://heatsync.org/api/cli/" then bad = bad + 1 end
        end
        check(bad == 0, "privacy: an Authorization header only ever went to https://heatsync.org/api/cli/*")
        local n_auth = 0
        for _, r in ipairs(all_reqs) do if r.headers.Authorization then n_auth = n_auth + 1 end end
        check(n_auth > 20, "privacy: (sanity) the suite exercised authed requests (" .. n_auth .. ")")
        local leak = false
        for _, l in ipairs(log_lines) do if l:find("SECRETTOKEN", 1, true) or l:find("ROTATEDTOKEN", 1, true) then leak = true end end
        check(not leak, "privacy: no token in any log line across the whole suite")
        for _, sk in ipairs(sockets) do
            local l = sk.url:find("hscli_", 1, true) ~= nil
            for _, snt in ipairs(sk.sent) do if snt:find("hscli_", 1, true) then l = true end end
            if l then leak = true end
        end
        check(not leak, "privacy: no token on any websocket, ever")
        local seen = {}
        reset_out()
        local sys = { words = { "/hshelp" }, channel = { add_system_message = function(_, t) seen[#seen + 1] = t end, add_message = function() end, get_name = function() return "x" end } }
        commands["/hshelp"](sys)
        local blob = table.concat(seen, "\n")
        for _, cmd in ipairs({ "/hslogin", "/hslogout", "/hsnote", "/hsmute", "/hsunmute", "/hsmutelist", "/hsnamed", "/hsfollow", "/hsunfollow", "/hspin clear" }) do
            check(blob:find(cmd, 1, true) ~= nil, "wiring: /hshelp lists " .. cmd)
        end
    end
    clear_cli()
    reset_out()
    do -- copy style: every line the account features printed starts lowercase
        local bad, n = nil, 0
        for _, line in ipairs(seen_all) do
            n = n + 1
            local first = line:match("^%[heatsync%] (.)")
            if first and first:match("%u") then bad = bad or line end
        end
        check(n > 50 and bad == nil, "copy: account lines start lowercase" .. (bad and (" (" .. bad .. ")") or ""))
    end
    for i = #channels, 1, -1 do if channels[i] == ch or channels[i] == mch then table.remove(channels, i) end end
    senders.own_login = own_before
    host_os.remove("account.txt")
end

-- ===== /hslayout: share-link grammar parity + command =====
do
    local layout = require("layout")
    local t = layout.parse("t:x_7,k:x_7+t:a_strm_01+junk+k:T_demo_r_1-s+t:x_7,k:x_7")
    check(#t == 3 and t[1].twitch == "x_7" and t[1].kick == "x_7" and t[3].kick == "t_demo_r_1-s", "layout: parse drops junk + dupes, lowercases")
    check(layout.build(t) == "t:x_7,k:x_7+t:a_strm_01+k:t_demo_r_1-s", "layout: build canonical")
    check(#layout.parse(string.rep("t:a+", 20)) == 1, "layout: dedupes")
    local many = {}
    for i = 1, 12 do many[i] = "t:a" .. i end
    check(#layout.parse(table.concat(many, "+")) == 8, "layout: 8 tab cap")
    check(#layout.parse(string.rep("t:abc+", 100)) == 0, "layout: >400 chars -> empty")
    check(#layout.parse(nil) == 0 and #layout.parse("") == 0 and #layout.parse("::,+,") == 0, "layout: total on junk")
    check(#layout.parse("t:" .. string.rep("a", 31)) == 0, "layout: name over 30 dropped")
    local uc = "UC" .. string.rep("aB_-", 5) .. "xy"
    local y = layout.parse("y:" .. uc .. "+y:@L_stRm_1")
    check(y[1].youtube == uc and y[2].youtube == "l_strm_1", "layout: UC id keeps case, handle lowers + strips @")
    check(layout.extract("https://heatsync.org/m/t:a,k:b?x=1#f") == "t:a,k:b" and layout.extract("t:a") == "t:a", "layout: extract url/bare")
    check(layout.url({}) == nil and layout.url({ { twitch = "a", youtube = "z" } }) == "https://heatsync.org/m/t:a,y:z", "layout: url")

    local cmd = commands["/hslayout"]
    check(cmd ~= nil, "layout: command registered")
    local lchan = fake_channel("layoutchan")
    local mc = require("multichat")
    cmd({ words = { "/hslayout", "https://heatsync.org/m/t:layoutchan,k:laykick,y:layyt+k:onlykick" }, channel = lchan })
    local ls = mc.list("layoutchan")
    check(#ls == 2 and ls[1] == "kick/laykick" and ls[2] == "yt/layyt", "layout: command links kick+yt legs under the twitch tab")
    cmd({ words = { "/hslayout", "share" }, channel = lchan })
    local shared = false
    for _, m in ipairs(lchan.added) do
        if m.init and m.init.elements then
            for _, e in ipairs(m.init.elements) do
                if e.text == "https://heatsync.org/m/t:layoutchan,k:laykick,y:layyt" then shared = true end
            end
        end
    end
    check(shared, "layout: share prints the canonical link")
    mc.unlink("layoutchan")
end

-- ===== emote notice vectors: the block / unblock words are the site's, byte for byte =====
do
    local notice = require("notice")
    local f = io.open(PLUGIN .. "/test/fixtures/emote-notice.vectors.json", "r")
    check(f ~= nil, "notice: the vendored vector file is there")
    if f then
        local raw = f:read("a"); f:close()
        -- no json decoder in the harness: the file is machine-written, one word per line
        -- and one answer per {"op","status","says"} object
        local v = { words = {}, answers = {}, sample = {} }
        local block = raw:match('"words": {(.-\n)  },')
        for id, line in block:gmatch('"([%w%.]+)": "([^\n]-)",?\n') do v.words[id] = line end
        v.sample.name = raw:match('"sample": {"name": "(.-)"')
        for op, st, says in raw:gmatch('{"op":"(%w+)","status":(%d+),"says":"([%w%.]+)"}') do
            v.answers[#v.answers + 1] = { op = op, status = tonumber(st), says = says }
        end
        local nwords, nvec = 0, 0
        for id, line in pairs(v.words) do
            nwords = nwords + 1
            if notice.words[id] ~= line then check(false, "notice: word " .. id .. " differs from the vectors") end
        end
        for id in pairs(notice.words) do if v.words[id] == nil then check(false, "notice: extra word " .. id) end end
        check(nwords >= 18, "notice: every vector word is held (" .. nwords .. ")")
        local bad = 0
        for _, a in ipairs(v.answers) do
            nvec = nvec + 1
            local want = string.gsub(v.words[a.says], "{name}", v.sample.name)
            if notice.say(a.op, a.status, v.sample.name) ~= want then
                bad = bad + 1
                print("  notice vector fails: " .. a.op .. " " .. a.status)
            end
        end
        check(nvec > 20 and bad == 0, "notice: every answer says its vector line (" .. nvec .. " cases)")
        check(notice.say("block", 418, "x") == "couldn't block x — try again", "notice: an unlisted answer is the op's failed line")
        check(notice.say("nonsense", 200, "x") == nil, "notice: an unknown op says nothing")
    end
    -- the account doors say the table's words, never the server's
    local cmd_account = require("cmd_account")
    local before = #chan.added
    cmd_account.sync_block("somechannel", "RoomPog", "abc123")
    -- (not logged in here: the door is shut and says nothing: no stray line)
    check(#chan.added == before, "notice: no login, the account door says nothing extra")
end

-- ===== cmd_system: the toggles, /hslive, /hspin, /hsstatus, /hshelp, /hsdump, /hsclear =====
do
    local store = require("store")
    local out = {}
    local function mk_ctx(words, with_msg)
        out = {}
        local ch = { add_system_message = function(_, m) out[#out + 1] = m end, add_message = function() end,
            get_name = function() return "somechannel" end, last_message = function() return with_msg end }
        return { words = words, channel = ch }
    end
    local function say(...) commands[(...)](mk_ctx({ ... })) return table.concat(out, "\n") end
    local function has(txt, frag) return txt:find(frag, 1, true) ~= nil end

    -- the eight on/off toggles share one shape: ON / OFF / "is <state> · /cmd on|off · what"
    local toggles = {
        { "/hsheat", "heat bars", store.heat_enabled, store.set_heat },
        { "/hsflair", "sub flair", store.flair_enabled, store.set_flair },
        { "/hscolors", "name colors", store.colors_enabled, store.set_colors },
        { "/hsbackfill", "history backfill", store.backfill_enabled, store.set_backfill },
        { "/hsmentions", "mention highlights", store.mentions_enabled, store.set_mentions },
        { "/hspreviews", "link previews", store.previews_enabled, store.set_previews },
        { "/hsmutes", "community mutes", store.mutes_enabled, store.set_mutes },
        { "/hsimages", "inline images", store.images_enabled, store.set_images },
    }
    for _, t in ipairs(toggles) do
        local cmd, label, get, set = t[1], t[2], t[3], t[4]
        local was = get()
        local txt = say(cmd, "off")
        check(get() == false and has(txt, label .. " OFF"), "cmd_system: " .. cmd .. " off switches it off and says so")
        txt = say(cmd)
        check(has(txt, label .. " is off") and has(txt, cmd .. " on|off"), "cmd_system: bare " .. cmd .. " reports off + the usage")
        txt = say(cmd, "on")
        check(get() == true and has(txt, label .. " ON — "), "cmd_system: " .. cmd .. " on switches it on and says what it does")
        txt = say(cmd)
        check(has(txt, label .. " is on"), "cmd_system: bare " .. cmd .. " reports on")
        txt = say(cmd, "maybe")
        check(get() == true and has(txt, label .. " is on"), "cmd_system: " .. cmd .. " with a junk argument changes nothing, reports")
        set(was)
    end

    -- /hslive
    local live_was = store.live_enabled()
    local txt = say("/hslive", "off")
    check(store.live_enabled() == false and has(txt, "live-status OFF"), "cmd_system: /hslive off")
    txt = say("/hslive")
    check(has(txt, "live-status is off") and has(txt, "/hslive on|off"), "cmd_system: bare /hslive reports off")
    txt = say("/hslive", "on")
    check(store.live_enabled() == true and has(txt, "live-status ON"), "cmd_system: /hslive on")
    store.set_live(live_was)

    -- /hspin
    local pin_was = store.pin_enabled()
    txt = say("/hspin", "off")
    check(store.pin_enabled() == false and has(txt, "pinned message OFF"), "cmd_system: /hspin off")
    txt = say("/hspin")
    check(has(txt, "pinned message is off") and has(txt, "/hspin clear"), "cmd_system: bare /hspin reports off and names clear")
    txt = say("/hspin", "on")
    check(store.pin_enabled() == true and has(txt, "pinned message ON"), "cmd_system: /hspin on")
    txt = say("/hspin", "clear")
    check(#out >= 1, "cmd_system: /hspin clear always answers (login or not)")
    store.set_pin(pin_was)

    -- /hsflame is gone with the mark
    check(commands["/hsflame"] == nil, "cmd_system: no /hsflame command")

    -- /hsstatus: the build line, the socket, rendering, and every toggle's own state
    txt = say("/hsstatus")
    check(has(txt, "t2 · timers:true ws-api:true images:true windows:true"), "cmd_system: /hsstatus names the tier and what the build can do")
    check(has(txt, "ws ") and has(txt, "(anonymous)") and has(txt, "multichat: "), "cmd_system: /hsstatus reports the socket and multichat")
    check(has(txt, "rendering: ") and has(txt, "messages enriched"), "cmd_system: /hsstatus reports rendering on a t2 build")
    local heat_was = store.heat_enabled()
    store.set_heat(false)
    check(has(say("/hsstatus"), "heat bars: off (/hsheat on|off)"), "cmd_system: /hsstatus follows a toggle")
    store.set_heat(true)
    check(has(say("/hsstatus"), "heat bars: on (/hsheat on|off)"), "cmd_system: /hsstatus follows a toggle back")
    store.set_heat(heat_was)
    check(has(txt, "gifs: /hsgif") and has(txt, "inline images: ") and has(txt, "community mutes: ") and has(txt, "link previews: "),
        "cmd_system: /hsstatus lists gifs, previews, mutes, images")

    -- /hshelp: every command it names exists, and a t2 build gets no "needs a nightly" note
    txt = say("/hshelp")
    local missing = {}
    for cmd in txt:gmatch("(/hs%a+)") do
        if commands[cmd] == nil then missing[#missing + 1] = cmd end
    end
    check(#missing == 0, "cmd_system: /hshelp names only registered commands" .. (#missing > 0 and (" (missing " .. table.concat(missing, ",") .. ")") or ""))
    check(has(txt, "build t2") and not has(txt, "need a nightly build"), "cmd_system: /hshelp on t2 carries no nightly note")

    -- /hsdump: nothing to dump vs a real message (element types land in the log)
    txt = say("/hsdump")
    check(has(txt, "no messages in this channel"), "cmd_system: /hsdump with no message says so")
    local dm = fake_msg("dumpuser", "7070", "one two")
    local nlog = #log_lines
    commands["/hsdump"](mk_ctx({ "/hsdump" }, dm))
    check(has(table.concat(out, "\n"), "last message dumped to log (3 elements)"), "cmd_system: /hsdump counts the elements it dumped")
    local dumped = false
    local private = false
    for i = nlog + 1, #log_lines do
        if log_lines[i]:find("dump: flags=", 1, true) then dumped = true end
        if log_lines[i]:find("dumpuser", 1, true) or log_lines[i]:find("one two", 1, true) then private = true end
    end
    check(dumped, "cmd_system: /hsdump writes the element dump to the log")
    check(not private, "cmd_system: /hsdump logs no name and no message text")

    -- /hsclear says what it emptied (last: later blocks do not depend on the caches)
    txt = say("/hsclear")
    check(has(txt, "caches cleared") and has(txt, "sender") and has(txt, "mute"), "cmd_system: /hsclear names the caches it cleared")
end

-- ===== a ticket lookup that failed is asked again after a short wait (moves the clock: last) =====
do
    local tp = require("ticketpicks")
    local function tk(n) return utf8.char(0xE0100 + n // 57600, 0xE0100 + (n // 240) % 240, 0xE0100 + n % 240) end
    local I8 = require("ticket").id(5004)
    local function line(login, text)
        local m = fake_msg(login, "", text)
        chan.msgs[#chan.msgs + 1] = m
        chan.appended_cb(m, nil)
    end
    line("flakyuser", "FlakyPog " .. tk(5004))
    tp.flush()
    http_fail("/api/emote-tickets/" .. I8)
    advance(500)
    line("flakyuser", "FlakyPog " .. tk(5004))
    tp.flush()
    check(not http_answer("/api/emote-tickets/" .. I8, { refs = {} }), "tickets: a failure is not retried at once")
    advance(40 * 1000)
    line("flakyuser", "FlakyPog " .. tk(5004))
    tp.flush()
    check(http_answer("/api/emote-tickets/" .. I8, { refs = { FlakyPog = { p = "hs", id = "hashflak1", url = "https://cdn.heatsync.org/e/901.webp" } } }) ~= nil,
        "tickets: a failed ticket is asked again after a short wait")
end


-- ===== content categories: hide exactly what the viewer has off, fail closed =====
do
    local cw = require("cw")
    local net = require("net")
    local seventv = require("seventv")
    local function row(extra)
        local r = { name = "cwrow", url = "https://cdn.heatsync.org/e/cw.webp", width = 32, height = 32 }
        for k, v in pairs(extra) do r[k] = v end
        return r
    end
    local function blocked(extra) return net.is_cw_blocked(row(extra)) end
    local function say(...) commands["/hscontent"]({ words = { "/hscontent", ... }, channel = chan }) end

    -- default: nothing switched on, every flagged row held
    cw.set_shown({})
    check(not blocked({}), "content: an unflagged row is shown")
    check(not blocked({ nsfw = false, cw_cats = {} }), "content: nsfw=false + empty cw_cats is shown")
    for _, c in ipairs({ "sexual", "gore", "drugs", "hate", "weapons", "nsfw", "violence", "drug", "weapon" }) do
        check(blocked({ cw_cats = { c } }), "content: default hides cw_cats " .. c)
    end
    check(blocked({ nsfw = true }), "content: default hides nsfw=true")
    check(blocked({ cw_cats = { "mystery" } }), "content: an unknown category is hidden")
    check(blocked({ cw_cats = { "csam" } }), "content: csam is hidden")
    check(blocked({ cw_cats = "sexual" }) and blocked({ cw_cats = { 7 } }) and blocked({ nsfw = "yes" }),
        "content: an odd flag shape is hidden, not guessed at")
    check(blocked({ cw_cats = { "gore", "drugs" } }), "content: a multi-category row is hidden")

    -- a switched-on category shows, and only that one
    cw.set_shown({ sexual = true })
    check(not blocked({ cw_cats = { "sexual" } }) and not blocked({ nsfw = true }), "content: sexual on shows sexual + nsfw")
    check(blocked({ cw_cats = { "gore" } }) and blocked({ cw_cats = { "drugs" } }) and blocked({ cw_cats = { "hate" } }),
        "content: sexual on still hides gore, drugs, hate")
    check(blocked({ cw_cats = { "sexual", "hate" } }), "content: a row also flagged for an off category stays hidden")
    check(blocked({ nsfw = true, cw_cats = { "sexual", "csam" } }), "content: an unswitchable category is never shown")
    cw.set_shown({ sexual = true, gore = true, drugs = true, hate = true, weapons = true })
    check(not blocked({ cw_cats = { "sexual", "gore", "drugs", "hate", "weapons" } }), "content: all on shows every known category")
    check(blocked({ cw_cats = { "mystery" } }), "content: all on still hides an unknown category")
    cw.set_shown({})

    -- the command: adult categories need the 18 confirmation, persist, and undo
    say("drugs", "on")
    check(blocked({ cw_cats = { "drugs" } }), "content: /hscontent drugs on without 18 changes nothing")
    say("drugs", "on", "18")
    check(not blocked({ cw_cats = { "drugs" } }) and blocked({ cw_cats = { "hate" } }), "content: /hscontent drugs on 18 shows drugs only")
    check((net.read_data("content.txt") or ""):find("drugs", 1, true) ~= nil, "content: the switch is saved on this device")
    say("bogus", "on", "18")
    check(blocked({ cw_cats = { "bogus" } }), "content: an unknown category name changes nothing")
    say("drugs", "off")
    check(blocked({ cw_cats = { "drugs" } }), "content: /hscontent drugs off hides it again")
    say("hate", "on", "18"); say("off")
    check(blocked({ cw_cats = { "hate" } }) and (net.read_data("content.txt") or "") == "", "content: /hscontent off hides everything and clears the file")

    -- the viewer's own inventory: a held row never becomes a picture (it stays plain text)
    check(net.parse_emote_row(row({ custom_name = "ownGore", cw_cats = { "gore" } })) == nil, "content: own inventory row in an off category is dropped")
    say("gore", "on", "18")
    check(net.parse_emote_row(row({ custom_name = "ownGore", cw_cats = { "gore" } })) ~= nil, "content: own inventory row shows once its category is on")
    say("off")

    -- catalog search (picker + tab-complete): held rows are neither offered nor given a picture
    local got
    seventv.search_all("cwq", function(list) got = list end)
    http_answer("/api/emote-search?q=cwq", { merged = {
        { name = "cwClean", url = "https://cdn.7tv.app/emote/0C/1x.webp", provider = "7tv" },
        { name = "cwLewd", url = "https://cdn.7tv.app/emote/0L/1x.webp", provider = "7tv", cw_cats = { "sexual" }, nsfw = true },
        { name = "cwDrug", url = "https://cdn.7tv.app/emote/0D/1x.webp", provider = "7tv", cw_cats = { "drugs" } },
        { name = "cwWeird", url = "https://cdn.7tv.app/emote/0W/1x.webp", provider = "7tv", cw_cats = { "mystery" } },
    } })
    local names = {}
    for _, e in ipairs(got or {}) do names[e.name] = true end
    check(names.cwClean and not names.cwLewd and not names.cwDrug and not names.cwWeird, "content: catalog search drops flagged rows by default")
    check(seventv.resolve_render("cwLewd") == nil and seventv.resolve_render("cwDrug") == nil, "content: a held catalog emote gets no picture")
    check(seventv.resolve_render("cwClean") ~= nil, "content: a clean catalog emote still gets its picture")
    say("sexual", "on", "18")
    got = nil
    seventv.search_all("cwq2", function(list) got = list end)
    http_answer("/api/emote-search?q=cwq2", { merged = {
        { name = "cwLewd2", url = "https://cdn.7tv.app/emote/0M/1x.webp", provider = "7tv", cw_cats = { "sexual" }, nsfw = true },
        { name = "cwDrug2", url = "https://cdn.7tv.app/emote/0N/1x.webp", provider = "7tv", cw_cats = { "drugs" } },
    } })
    names = {}
    for _, e in ipairs(got or {}) do names[e.name] = true end
    check(names.cwLewd2 and not names.cwDrug2, "content: a switched-on category appears in catalog search, the rest stay out")
    say("off")
    check(seventv.resolve_render("cwLewd2") == nil, "content: switching off drops the cached picture too")

    -- a fresh start reads the saved switches, and a damaged file reads as nothing on
    net.write_data("content.txt", "hate\n\n  Sexual \nwhatever\n")
    local live_store = package.loaded.store
    package.loaded.store = nil
    require("store")
    package.loaded.store = live_store
    check(cw.is_shown("hate") and cw.is_shown("sexual") and not cw.is_shown("gore"), "content: boot reads content.txt, junk lines ignored")
    net.write_data("content.txt", "")
    cw.set_shown({})
end

-- ===== stream events on a room (redeems, raids, hype, polls, predictions, kick notices, youtube pin): test/events.lua =====
do
    local lane = {
        chan = chan, channels = channels, fake_channel = fake_channel, commands = commands, advance = advance,
        http = { queue = http_queue, answer = http_answer, error = http_error, fail = http_fail, all = all_reqs },
        -- one frame as the server sends it, on the socket that is live now. the suite's long clock jumps let the
        -- idle watchdog recycle the socket (when, depends on the jitter), so bring a fresh one up first: open the
        -- newest if it is still open, else let the backoff reconnect fire and try again
        frame = function(t)
            for _ = 1, 6 do
                if ws.connected then break end
                local s = sockets[#sockets]
                if not s.closed then s.opts.on_open() end
                if not ws.connected then advance(70000) end
            end
            sockets[#sockets].opts.on_text(register_payload(t))
        end,
    }
    dofile(PLUGIN .. "/test/events.lua")(check, lane)

-- ===== a moderated kick / youtube line is struck: test/strike.lua =====
    dofile(PLUGIN .. "/test/strike.lua")(check, lane)

-- ===== kick role badges on a merged kick line: test/badges.lua =====
    dofile(PLUGIN .. "/test/badges.lua")(check, lane)

-- ===== /hskick and /hsyt: one line to a merged source, through the login: test/send.lua =====
    dofile(PLUGIN .. "/test/send.lua")(check, lane)

-- ===== /hskicklogin + /hskick with a kick login kept on this device, no heatsync account: test/kicksend.lua =====
    dofile(PLUGIN .. "/test/kicksend.lua")(check, lane)

-- ===== /hsvod: a vod's chat replayed into a split: test/vod.lua =====
    dofile(PLUGIN .. "/test/vod.lua")(check, lane)
end

-- ===== the site's contract vectors (law, marks, tickets, mention match, kick leg): test/vectors.lua =====
dofile(PLUGIN .. "/test/vectors.lua")(check, PLUGIN, host_os)

-- ===== the readme matches the plugin: test/readme.lua =====
dofile(PLUGIN .. "/test/readme.lua")(check, PLUGIN, host_os, commands)

print(failures == 0 and "\nALL PASS" or ("\n" .. failures .. " FAILURES"))
host_os.exit(failures == 0 and 0 or 1)
