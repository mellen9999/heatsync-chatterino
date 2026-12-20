-- a moderated kick / youtube line is struck: kick-moderation (delete one line, ban or time out a chatter) and
-- youtube:delete (message ids, or a banned author's channel id). run by test/harness.lua after the plugin is
-- loaded; `lane` carries what the harness owns (the open twitch tab, the socket, the command table).
local function run(check, lane)
    local chan, commands = lane.chan, lane.commands
    local DISABLED = 1 << 12 -- stands in for the host's own flag; the real value is the host's to give
    c2.MessageFlag.Disabled = DISABLED

    commands["/hsmulti"]({ words = { "/hsmulti", "kick:strikeroom" }, channel = chan })
    commands["/hsmulti"]({ words = { "/hsmulti", "yt:@strikeroom" }, channel = chan })

    -- what chatterino hands back for a line it holds: the fields we built, readable, with its elements
    local function held(init)
        return {
            flags = init.flags or 0, id = init.id, login_name = init.login_name, display_name = init.display_name,
            message_text = init.message_text, search_text = init.search_text, username_color = init.username_color,
            highlight_color = init.highlight_color or "", localized_name = "", user_id = "", channel_name = "",
            parse_time = 1, server_received_time = 1,
            elements = function() return init.elements end,
        }
    end
    local adopted = #chan.added
    local function adopt() -- every plugin line added since is now in the tab's scrollback
        for i = adopted + 1, #chan.added do
            local m = chan.added[i]
            if type(m) == "table" and m.init and m.init.id then chan.msgs[#chan.msgs + 1] = held(m.init) end
        end
        adopted = #chan.added
    end
    local replaced_from = #chan.replaced
    local function apply() -- a replacement takes the place of the line it replaced
        local out = {}
        for i = replaced_from + 1, #chan.replaced do
            local r = chan.replaced[i]
            out[#out + 1] = r
            for j, m in ipairs(chan.msgs) do
                if m == r.old then chan.msgs[j] = held(r.new.init) end
            end
        end
        replaced_from = #chan.replaced
        return out
    end
    local function find(id)
        for _, m in ipairs(chan.msgs) do if m.id == id then return m end end
    end
    local function struck(id) local m = find(id); return m and (m.flags & DISABLED) ~= 0 end

    local function kick_line(id, user, text)
        lane.frame({ type = "kick-chat-message", data = { platform = "kick", channel = "strikeroom", id = id, username = user,
            displayName = user, content = text, color = "#53fc18", timestamp = 1730000000000 } })
    end
    kick_line("sk1", "alice", "first")
    kick_line("sk2", "bob", "second")
    kick_line("sk3", "alice", "third")
    chan.msgs[#chan.msgs + 1] = held({ flags = 0, id = "tw1", login_name = "alice", display_name = "alice", message_text = "a twitch line by the same name",
        search_text = "x", username_color = "#ff0000", elements = {} })
    adopt()
    check(find("sk1") ~= nil and find("sk3") ~= nil, "strike: the kick lines are in the tab to be found")

    -- one deleted line
    lane.frame({ type = "kick-moderation", platform = "kick", channel = "StrikeRoom", action = "delete", messageId = "sk2", timestamp = 1 })
    local rep = apply()
    check(#rep == 1 and rep[1].new.init.id == "sk2", "strike: a kick delete replaces exactly the line it names")
    check(struck("sk2") and not struck("sk1") and not struck("sk3"), "strike: only the deleted line wears the host's disabled flag")
    local els = rep[1] and rep[1].new.init.elements or {}
    local kept_text = false
    for _, e in ipairs(els) do if e.text == "second" then kept_text = true end end
    check(kept_text, "strike: a struck line keeps what it said (the host greys it, as it does a deleted twitch line)")
    lane.frame({ type = "kick-moderation", platform = "kick", channel = "strikeroom", action = "delete", messageId = "sk2", timestamp = 1 })
    check(#apply() == 0, "strike: a delete seen twice (a rejoin replays it) strikes once")
    lane.frame({ type = "kick-moderation", platform = "kick", channel = "strikeroom", action = "delete", messageId = "not-a-line", timestamp = 1 })
    lane.frame({ type = "kick-moderation", platform = "kick", channel = "strikeroom", action = "delete", messageId = "tw1", timestamp = 1 })
    check(#apply() == 0 and not struck("tw1"), "strike: an id that is no merged line of this room strikes nothing (a twitch line is never touched)")

    -- a ban or timeout: every line of that chatter from that room, and a note
    local a0 = #chan.added
    lane.frame({ type = "kick-moderation", platform = "kick", channel = "strikeroom", action = "ban", username = "Alice", moderator = "modguy", timestamp = 5 })
    rep = apply()
    check(#rep == 2 and struck("sk1") and struck("sk3") and not struck("tw1"), "strike: a ban strikes the chatter's kick lines and not the same name on twitch")
    local note = chan.added[#chan.added]
    check(#chan.added == a0 + 1 and type(note) == "string" and note:find("[K]", 1, true) and note:find("Alice", 1, true) and note:find("banned", 1, true) and note:find("modguy", 1, true),
        "strike: a ban says who was banned, and by whom")
    lane.frame({ type = "kick-moderation", platform = "kick", channel = "strikeroom", action = "ban", username = "Alice", moderator = "modguy", timestamp = 5 })
    check(#apply() == 0 and #chan.added == a0 + 1, "strike: the same ban replayed strikes nothing and says nothing twice")
    kick_line("sk4", "carol", "hello")
    adopt()
    lane.frame({ type = "kick-moderation", platform = "kick", channel = "strikeroom", action = "timeout", username = "carol", durationSec = 600, timestamp = 6 })
    apply()
    local note2 = chan.added[#chan.added]
    check(struck("sk4") and type(note2) == "string" and note2:find("timed out for 10m", 1, true), "strike: a timeout strikes the line and says how long")
    lane.frame({ type = "kick-moderation", platform = "kick", channel = "strikeroom", action = "timeout", username = "carol", durationSec = 5, timestamp = 7 })
    check(chan.added[#chan.added]:find("timed out for 5s", 1, true), "strike: a short timeout is in seconds")

    -- not ours, or not a shape we know: nothing happens, nothing throws
    local n_rep = #chan.replaced
    local n_add = #chan.added
    lane.frame({ type = "kick-moderation", platform = "kick", channel = "unmerged", action = "ban", username = "bob", timestamp = 8 })
    lane.frame({ type = "kick-moderation", platform = "kick", channel = "strikeroom", action = "unban", username = "bob", timestamp = 8 })
    lane.frame({ type = "kick-moderation", platform = "kick", channel = "strikeroom", action = "ban", timestamp = 8 })
    lane.frame({ type = "kick-moderation", platform = "kick", channel = {}, action = "ban", username = "bob" })
    lane.frame({ type = "kick-moderation", platform = "kick", channel = "strikeroom", action = "delete", messageId = 5 })
    lane.frame({ type = "kick-moderation" })
    lane.frame({ type = "youtube:delete" })
    lane.frame({ type = "youtube:delete", channelId = "@strikeroom", messageIds = "x", authorChannelIds = 5 })
    check(#chan.replaced == n_rep and #chan.added == n_add, "strike: unmerged rooms, unknown actions and broken shapes do nothing")
    check(struck("sk2") and not struck("tw1"), "strike: lines the frames did not name stay as they were")

    -- youtube: message ids, and a banned author's channel id
    local function yt_line(id, user, author, text)
        lane.frame({ type = "youtube:chat", channelId = "@strikeroom", messages = { { type = "text", id = id, user = user, authorChannelId = author, text = text, timestamp = 1730000000100 } } })
    end
    yt_line("yt1", "Yuki", "UCaaaa", "hello yt")
    yt_line("yt2", "Zed", "UCbbbb", "bye yt")
    yt_line("yt3", "Zed", "UCbbbb", "again yt")
    adopt()
    lane.frame({ type = "youtube:delete", channelId = "@StrikeRoom", messageIds = { "yt1" } })
    rep = apply()
    check(#rep == 1 and struck("yt1") and not struck("yt2"), "strike: a youtube delete strikes the line its id names")
    a0 = #chan.added
    lane.frame({ type = "youtube:delete", channelId = "@strikeroom", authorChannelIds = { "UCbbbb" } })
    rep = apply()
    check(#rep == 2 and struck("yt2") and struck("yt3"), "strike: a youtube ban strikes every line of that author")
    check(#chan.added == a0, "strike: a youtube ban names no one, so it says nothing")

    -- an older build with no disabled flag: the line collapses to a placeholder, still idempotent
    c2.MessageFlag.Disabled = nil
    kick_line("sk5", "dave", "plain old build")
    adopt()
    lane.frame({ type = "kick-moderation", platform = "kick", channel = "strikeroom", action = "delete", messageId = "sk5", timestamp = 9 })
    rep = apply()
    local init = rep[1] and rep[1].new.init
    local texts = {}
    for _, e in ipairs(init and init.elements or {}) do if e.text then texts[#texts + 1] = e.text end end
    local joined = table.concat(texts, " ")
    check(#rep == 1 and init.message_text == "" and joined:find("<message deleted>", 1, true) and not joined:find("plain old build", 1, true),
        "strike: with no disabled flag the line collapses to <message deleted>, its words gone")
    lane.frame({ type = "kick-moderation", platform = "kick", channel = "strikeroom", action = "delete", messageId = "sk5", timestamp = 9 })
    check(#apply() == 0, "strike: a collapsed line is not collapsed again")
    c2.MessageFlag.Disabled = DISABLED
end

return run
