-- kick role badges on a merged kick line: short coloured words before the name (mod, vip, sub…), the same
-- words the extension and the desktop app use. run by test/harness.lua after the plugin is loaded.
local function run(check, lane)
    local brand = require("brand")
    local store = require("store")
    local chan, commands = lane.chan, lane.commands
    c2.MessageElementFlag.Badges = c2.MessageElementFlag.Badges or 8 -- the stub has no badge flag; the host does
    commands["/hsmulti"]({ words = { "/hsmulti", "kick:badgeroom" }, channel = chan })

    local function line(id, data)
        local n = #chan.added
        data.platform, data.channel, data.id = "kick", "badgeroom", id
        data.username = data.username or "chatter"
        data.displayName = data.displayName or "Chatter"
        data.content = data.content or "hi"
        data.color = "#53fc18"
        lane.frame({ type = "kick-chat-message", data = data })
        local m = chan.added[n + 1]
        return m and m.init
    end
    local function words(init) -- the text elements in order
        local out = {}
        for _, e in ipairs(init and init.elements or {}) do
            if e.type == "text" then out[#out + 1] = e end
        end
        return out
    end
    local function chip_texts(init)
        local t = {}
        for _, e in ipairs(words(init)) do
            if e.flags and c2.MessageElementFlag and e.flags == c2.MessageElementFlag.Badges then t[#t + 1] = e.text end
        end
        return table.concat(t, " ")
    end

    check(store.kickbadges_enabled() == true, "badges: kick role badges are on by default")
    local init = line("kb1", { badges = { { name = "subscriber", version = "3" }, { name = "moderator", version = "1" } } })
    check(init ~= nil, "badges: a kick line with badges is injected")
    check(chip_texts(init) == "mod sub", "badges: roles read as short words in a fixed order, whatever order the frame lists them")
    local w = words(init)
    check(w[1].text == "[K]" and w[2].text == "mod" and w[3].text == "sub" and w[4].text == "Chatter:", "badges: the words sit between the [K] tag and the name")
    check(w[2].color == brand.brand.mod and w[3].color == brand.palette.magenta, "badges: moderator wears the mod green, subscriber magenta")
    check(w[2].tooltip == "moderator · kick", "badges: the tooltip names the role in full")

    init = line("kb2", { badges = { { name = "broadcaster", version = "1" }, { name = "vip" }, { name = "og" }, { name = "founder" }, { name = "sub_gifter" } } })
    check(chip_texts(init) == "bc vip fdr og gift", "badges: broadcaster vip founder og and gifter words")
    init = line("kb3", { badges = {}, isVerified = true })
    check(chip_texts(init) == "vrfd", "badges: a verified channel's mark comes from isVerified")
    init = line("kb4", { badges = { { name = "verified" } }, isVerified = true })
    check(chip_texts(init) == "vrfd", "badges: verified once, not twice")
    init = line("kb5", { badges = { { name = "channel-own-badge-id" }, "junk", 5, { name = 7 }, {} } })
    check(chip_texts(init) == "", "badges: a role with no word, and junk entries, draw nothing")
    local many = { { name = "moderator" } }
    for i = 1, 5000 do many[#many + 1] = { name = "vip" .. i } end
    many[#many + 1] = { name = "og" }
    init = line("kb6", { badges = many })
    check(chip_texts(init) == "mod", "badges: a huge list is read only so far (a real line has a handful), never in full")
    init = line("kb7", {})
    check(chip_texts(init) == "" and words(init)[2].text == "Chatter:", "badges: a line with none is as before")
    init = line("kb8", { badges = "moderator" })
    check(init ~= nil and chip_texts(init) == "", "badges: a badges field of the wrong shape is ignored")

    local said = {}
    local sysctx = { words = { "/hsbadges", "off" }, channel = { add_system_message = function(_, m) said[#said + 1] = m end, add_message = function() end, get_name = function() return "x" end } }
    commands["/hsbadges"](sysctx)
    check(store.kickbadges_enabled() == false, "badges: /hsbadges off turns them off")
    init = line("kb9", { badges = { { name = "moderator" } } })
    check(init ~= nil and chip_texts(init) == "", "badges: off, a moderator's line has no word")
    sysctx.words = { "/hsbadges" }
    commands["/hsbadges"](sysctx)
    check(said[#said] and said[#said]:find("off", 1, true) and said[#said]:find("/hsbadges on|off", 1, true), "badges: a bare /hsbadges says it is off and how to switch")
    sysctx.words = { "/hsbadges", "on" }
    commands["/hsbadges"](sysctx)
    init = line("kb10", { badges = { { name = "moderator" } } })
    check(chip_texts(init) == "mod", "badges: back on, the word is back")
end

return run
