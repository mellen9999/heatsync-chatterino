-- /hsvod: a twitch vod's chat replayed into a split. run by test/harness.lua after the plugin is loaded.
local function run(check, lane)
    local vod = require("vod")
    local chan, commands, http, advance = lane.chan, lane.commands, lane.http, lane.advance

    check(vod.offset("1:02:03") == 3723 and vod.offset("1h2m3s") == 3723 and vod.offset("45") == 45,
        "vod: times read both ways")
    check(vod.offset("3s1h") == nil and vod.offset("1:2:3:4") == nil and vod.offset("") == nil, "vod: bad times refused")
    local id, at = vod.vod_ref("https://www.twitch.tv/videos/123?t=1m")
    check(id == "123" and at == 60 and vod.vod_ref("v9") == "9", "vod: a link and an id name a vod")
    check(vod.vod_ref("https://evil.example/videos/1") == nil and vod.vod_ref("twitch.tv/forsen") == nil,
        "vod: other links are not a vod")

    local start = 1798000200000
    check(vod.bucket_iso(start):match("^%d%d%d%d%-%d%d%-%d%dT%d%d:%d[05]Z$") ~= nil, "vod: a bucket is a five-minute mark")
    check(vod.parse_bucket({ v = 1, unavailable = true, lines = {} }) == nil, "vod: unreadable is not empty")

    local r = vod.new({ id = "1", channel = "forsen", start = start, duration = 3600000 }, 10)
    local ask = vod.tick(r, 0)
    check(ask[1] == start, "vod: asks for the bucket under the clock")
    vod.landed(r, start, vod.parse_bucket({ v = 1, saved = { day = true }, events = {
        { start + 500, "redeem", "al", "Al", "hydrate", nil, 500 },
    }, lines = {
        { start + 1000, "bob", "Bob", "#ff0000", {}, "first", nil, nil, 0, "a" },
        { start + 10400, "bob", "Bob", nil, {}, "\1ACTION later\1", nil, nil, 0, "b" },
        { 5 },
    } }))
    local _, lines, jump = vod.tick(r, 0)
    check(jump and #lines == 2 and lines[1].event == "Al redeemed hydrate (500)" and lines[2].text == "first",
        "vod: a jump shows what came before, events among the lines")
    local _, more = vod.tick(r, 500)
    check(#more == 1 and more[1].text == "later", "vod: playing adds what the clock crosses")
    r.playing = false
    vod.tick(r, 60000)
    check(r.pos == 10500, "vod: paused holds the clock")
    r.speed, r.playing = 4, true
    vod.tick(r, 500)
    check(r.pos == 12500, "vod: speed moves it faster")

    -- the command end to end
    local n = #chan.added
    local function said(part)
        for i = n + 1, #chan.added do
            local m = chan.added[i]
            local text = type(m) == "string" and m or (m.init and m.init.message_text) or m.text or ""
            if string.find(tostring(text), part, 1, true) then return m end
        end
        return nil
    end
    commands["/hsvod"]({ words = { "/hsvod", "https://www.twitch.tv/videos/42" }, channel = chan })
    check(http.answer("/api/twitch/vod/42", { channel_login = "forsen", created_at = "2026-12-22T10:00:00Z",
        duration_seconds = 3600, type = "archive" }) ~= nil, "vod: the facts come from heatsync's helix proxy")
    check(http.answer("/api/channel/forsen/emotes?platform=twitch", { emotes = {
        { name = "forsenE", url = "https://cdn.betterttv.net/emote/x/1x", provider = "bttv" },
    } }) ~= nil, "vod: the channel's emotes are asked")
    local t0 = 1797933600000 -- 2026-12-22T10:00:00Z
    check(http.answer("/api/replay/twitch/forsen/2026-12-22T10:00Z", { v = 1, saved = { day = true }, events = {},
        lines = { { t0 + 200, "bob", "Bob", nil, {}, "hello forsenE", nil, nil, 0, "z" } } }) ~= nil,
        "vod: lines come from the replay buckets")
    advance(1000)
    local line = said("hello forsenE")
    check(line ~= nil, "vod: the line is replayed into the split in time")
    local stamp, picture
    for _, e in ipairs(line and line.init.elements or {}) do
        if e.type == "text" and e.text == "[vod 0:00]" then stamp = true end
        if e.type == "scaling-image" then picture = true end
    end
    check(stamp and picture, "vod: it wears the vod time and draws the channel's emote")
    commands["/hsvod"]({ words = { "/hsvod", "pause" }, channel = chan })
    commands["/hsvod"]({ words = { "/hsvod", "+30" }, channel = chan })
    commands["/hsvod"]({ words = { "/hsvod", "stop" }, channel = chan })
    local asked = #http.all
    advance(5000)
    local replays = 0
    for i = asked + 1, #http.all do
        if http.all[i].url:find("/api/replay/", 1, true) then replays = replays + 1 end
    end
    check(replays == 0, "vod: stop ends the replay")
end

return run
