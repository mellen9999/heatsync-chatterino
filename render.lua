-- inline rendering (t2 / nightly only): heatsync emotes as real images and
-- >>id threadlinks as clickable links, via hook → rebuild → replace.
--
-- messages freeze once visible, so nothing is mutated: on_message_appended
-- (synchronous, fires before paint) prescans the raw text, and only when a
-- message actually contains a heatsync emote or threadlink is it rebuilt —
-- untouched elements (twitch emotes, badges, timestamps, reply curves) are
-- passed through as objects, which chatterino clones. the render DECISION on a
-- miss is two hash lookups per word and allocates nothing.
local net = require("net")
local modifiers = require("modifiers")
local caps = require("caps")
local inventory = require("inventory")
local senders = require("senders")
local room = require("room")
local lawdata = require("lawdata")
local ticket = require("ticket")
local ticketpicks = require("ticketpicks")
local store = require("store")
local ws = require("ws")
local heat = require("heat")
local flair = require("flair")
local recents = require("recents")
local images = require("images")
local mutes = require("mutes")
local previews = require("previews")
-- NOTE: render no longer requires `seventv` — it renders only the sender's
-- heatsync inventory; native chatterino handles 7tv/bttv/ffz. see has_hits.

local FLAME = "🔥"

-- archive relay: a DEMAND SIGNAL, not a content feed — tells heatsync WHICH
-- public twitch channel you're watching so its reader pool/EventSub can
-- archive it server-side. the server keeps only `channel` and rate-limits to
-- 1 per socket per channel per 5 min (ws-handlers.ts handleTwitchChatRelay),
-- so message text, username, message id and timestamp never leave the plugin
-- at all — there's nothing left to throttle per-message, only per-channel.
local RELAY_RESIGNAL_S = 300
local relay_sent = {} -- lowercase channel -> net.now() of the last signal sent

-- chatterino's /whispers and /mentions are twitch-typed virtual channels: worth
-- hooking (mentions carry emotes) but never a room to join, look up or archive
local function is_real_channel(name)
    return string.match(name, "^[a-z0-9_]+$") ~= nil
end

local function signal_relay(channel)
    if not store.archive_enabled() or not is_real_channel(channel) then return end
    local last = relay_sent[channel]
    local now = net.now()
    if last and (now - last) < RELAY_RESIGNAL_S then return end
    -- record only a frame that actually went out: while the socket is down
    -- the next 5s sweep retries, so a reconnect re-signals within seconds
    -- instead of waiting out a window that was never used
    if ws.send({ type = "twitch:chat:relay", channel = channel }) then
        relay_sent[channel] = now
    end
end

local M = {
    started = false,
    on_channel_found = nil, -- fn(platform, channel) → ws join
    on_channel_gone = nil,  -- fn(platform, channel) → ws leave (tab closed)
    boot_fn = nil,          -- fn() → one-time presence line for first channel
    boot_done = false,
    replaced_count = 0,
}

local hooked = {}   -- channel_name -> { handle, ch }
local processing = false
local fail_count = 0
local ok_streak = 0
-- clean processes needed to re-arm error logging after suppression. must be a
-- RUN, not a single success: the miss path (no HS content) is the common case
-- and returns cleanly, so resetting on any one success let a flapping fault
-- (throws on hit-messages, clean on the misses between) reset the counter every
-- other message and log forever. a sustained clean streak means the fault is
-- actually gone; a genuinely NEW, unrelated fault then still surfaces.
local RESET_STREAK = 50

-- sender emotes come from the heatsync inventory: native-height dims but a 1x
-- url, so they render through for_hs_emote (clamps the scale basis to the served
-- 1x line height — see img.lua) rather than the raw for_url.
local hs_imageset = require("img").for_hs_emote
local cw = require("cw")

local function thread_id(word)
    -- byte check first: keeps the per-word miss path to hash lookups only
    if string.byte(word, 1) ~= 62 then return nil end -- '>'
    return string.match(word, "^>>([a-z0-9]+)$")
end

-- extension-parity time gate: a message can only show an emote its sender
-- actually held at send time. `a` (added_at) is a lower bound, `u` (until /
-- last_seen, for a reused name) an upper bound — both ms, both optional. the
-- 120s slack absorbs clock skew between chatterino's local clock and the
-- server's timestamps. unknown message time (t == nil) never gates, matching
-- pre-gate behaviour for a build/tier without a usable time field.
local GATE_SLACK_MS = 120000

-- an emote entry only counts as a hit if it can actually render (unknown
-- source dims mean no scale factor, and a raw-size image is worse than text)
-- AND, when it carries add/remove bounds, the message time falls inside them.
local function renderable(emote, t)
    if emote == nil then return false end
    -- a held emote (cw.lua) has no picture to size: it draws its marker, inside the same time gate
    if emote.hidden == nil and (type(emote.h) ~= "number" or emote.h <= 0) then return false end
    if type(t) ~= "number" then return true end
    if emote.a and t < emote.a - GATE_SLACK_MS then return false end
    if emote.u and t >= emote.u + GATE_SLACK_MS then return false end
    return true
end

-- prescan: any word the law reads as a heatsync emote here (the room's set, then this sender's
-- inventory), or a threadlink? (skips blocked names). NB: we deliberately do NOT match the global
-- 7tv/bttv/ffz search cache here — see rebuild_text_element for why.
local function has_hits(text, read, t)
    for word in string.gmatch(text, "%S+") do
        -- read first: for a sender with no HS inventory in a room with no set (the common case)
        -- it is two table misses and no allocation
        if read then
            local rec, name = read(word)
            if rec and renderable(rec, t) and not store.is_blocked(name, rec.hash) then return true end
        end
        if thread_id(word) then return true end
    end
    return false
end

local function flush_run(elems, run, src)
    if #run == 0 then return end
    local init = {
        type = "text",
        text = table.concat(run, " "),
        color = src.color,
        style = src.style,
    }
    if src.flags then init.flags = src.flags end
    table.insert(elems, init)
    for i = #run, 1, -1 do run[i] = nil end
end

-- one crafted line ("x x x ...") could otherwise carry hundreds of emote/thread
-- elements, and the backpass re-runs this across up to BACKPASS_DEPTH messages on
-- every inventory change — bound the images we inject per rebuilt MESSAGE. matches
-- multichat's MAX_EMOTE_TOKENS. over budget → the word stays plain text.
local MAX_RENDER_TOKENS = 50

-- modifier tokens ("w!", "ffzX", "c!#ff8700") are read as the law reads them (site
-- shared/emote-mods.vectors.json, run by the harness): which emote a token changes depends
-- on the word AFTER it too, so a modifier word is held until the next non-modifier word.
-- the image itself can't be transformed, so the token is consumed and its effects fold
-- into the tooltip of the heatsync emote THIS PASS drew. state rides on `budget` for the
-- whole message because chatterino splits twitch text per word:
--   budget.last   the emote we just drew; cleared by any other word/element
--   budget.holds  modifier words not placed yet, in order; placed by settle() at the next
--                 non-modifier word, non-text element or the end of the message. a word the
--                 law leaves unbound is emitted as what it is (its emote, or plain text)
-- a token next to anything we did not draw is never touched.
local MAX_MOD_NAMES = 12 -- per emote; further tokens are still consumed, just not listed

local function attach_mods(entry, cls, word_tokens)
    for _, m in ipairs(cls.mods) do
        if #entry.mods < MAX_MOD_NAMES and not (m == "zeroWidth" and entry.zw) then entry.mods[#entry.mods + 1] = m end
    end
    if cls.hue ~= nil then
        for _, w in ipairs(word_tokens) do
            if w:sub(1, 2) == "c!" and #w > 2 then entry.tint = modifiers.tint_text(w) end
        end
    end
    entry.el.tooltip = entry.base .. modifiers.describe(entry.mods, entry.tint)
end

local function emit_text(elems, word, src)
    local init = { type = "text", text = word, color = src.color, style = src.style }
    if src.flags then init.flags = src.flags end
    table.insert(elems, init)
end

-- a held emote's marker (cw.lua); never touches the picture
local function draw_stub(elems, budget, word, emote)
    budget.n = budget.n + 1
    table.insert(elems, cw.stub_init(emote.hidden, word))
end

-- the element for one heatsync emote word; the caller has flushed the pending text run
local function draw_emote(elems, budget, word, set, emote)
    budget.n = budget.n + 1
    local img = {
        type = "scaling-image",
        images = set,
        flags = c2.MessageElementFlag.EmoteImage,
        tooltip = word .. " · heatsync",
        -- left-click any emote WE render → paste it into your input (like
        -- the /hsfind picker + how 7tv/bttv work in-browser). only emotes
        -- the plugin draws get this; chatterino owns clicks on emotes it
        -- renders natively (the plugin API can't override those).
        link = { type = c2.LinkType.InsertText, value = word .. " " },
    }
    -- the law stacks a zero-width emote on the one before it; a plugin element can't
    -- layer, so it draws inline (the law's own alone-on-a-line reading) and says so
    local zw = emote ~= nil and emote.zw == true
    if zw then img.tooltip = img.tooltip .. modifiers.describe({ "zeroWidth" }) end
    table.insert(elems, img)
    return { el = img, base = img.tooltip, mods = {}, zw = zw }
end

-- place every held modifier word given whether the word after them is a drawn emote
-- (modifiers.side: each word's own direction first, the other side as the fallback).
-- returns the held words that change that next emote, for the caller to attach
local function settle(elems, budget, next_is_emote)
    local holds = budget.holds
    if not holds then return nil end
    budget.holds = nil
    local forward
    local function ahead() return next_is_emote end
    for _, h in ipairs(holds) do
        local side = modifiers.side(h.word, budget.last ~= nil, ahead)
        if side == "next" then
            forward = forward or {}
            forward[#forward + 1] = h
        elseif side == "last" then
            attach_mods(budget.last, h.cls, h.cls.words)
        elseif h.set and budget.n < MAX_RENDER_TOKENS then
            budget.last = draw_emote(elems, budget, h.word, h.set, h.emote)
        elseif h.stub and budget.n < MAX_RENDER_TOKENS then
            draw_stub(elems, budget, h.word, h.emote)
            budget.last = nil
        else
            emit_text(elems, h.word, h.src)
            budget.last = nil
        end
    end
    return forward
end

-- a word made only of ticket characters (U+E0000-U+E01EF)
local function is_ticket_word(word)
    if string.byte(word, 1) ~= 0xF3 then return false end
    for _, cp in utf8.codes(word, true) do
        if cp < 0xE0000 or cp > 0xE01EF then return false end
    end
    return true
end

local function rebuild_text_element(elems, el, read, budget, t)
    local run = {}
    local src = {}
    pcall(function()
        src.color = el.color
        src.style = el.style
        src.flags = el.flags
        src.trailing_space = el.trailing_space
    end)
    -- deliberately do NOT copy el.link: a link-less chatterino text element
    -- returns a Link{type=None} (not nil), which is a non-exposed type — re-
    -- applying it to a rebuilt run throws "Invalid link type". real per-word
    -- links (urls, mentions) are their own element types (link/mention), not
    -- text elements, and pass through untouched, so nothing is lost here.
    for _, word in ipairs(el.words) do
        -- the ticket's own word (invisible selectors, maybe the dup-bypass char): a mark, never text
        if budget.ticketed and is_ticket_word(word) then goto next_word end
        local emote, ename = nil, nil
        if read then emote, ename = read(word) end
        -- render a word ONLY if the SENDER's heatsync inventory has it (extension
        -- parity). we deliberately do NOT render words that merely match the
        -- global 7tv/bttv/ffz search cache: common english words are also emote
        -- names (e.g. "lost" is a 7tv cat), so that turned plain sentences into
        -- random emotes. native chatterino already renders the real 7tv/bttv/ffz
        -- emotes a sender actually uses — the plugin's job is the heatsync layer.
        -- for_hs_emote scales the ACTUAL 1x image by height: the stored dims are
        -- the emote's NATIVE size (e.g. 128x128) but the url is the cdn's 1x tier
        -- (served <=32px tall), so both the stored width AND a stored height above
        -- the 1x line height would mis-scale it — a 128-tall record rendered a 32px
        -- image at ~7px, i.e. invisible. renderable() guarantees emote.h > 0.
        local over_budget = budget.n >= MAX_RENDER_TOKENS
        -- is_blocked only when the word is actually a renderable emote — a plain
        -- word (the majority) skips the lookup via short-circuit.
        -- for_hs_emote scales the ACTUAL 1x image by height: the stored dims are
        -- the emote's NATIVE size (e.g. 128x128) but the url is the cdn's 1x tier
        -- (served <=32px tall), so both the stored width AND a stored height above
        -- the 1x line height would mis-scale it — a 128-tall record rendered a 32px
        -- image at ~7px, i.e. invisible. renderable() guarantees emote.h > 0.
        local live = not over_budget and renderable(emote, t) and not store.is_blocked(ename, emote.hash)
        -- a held emote (emote.hidden) never reaches hs_imageset: no picture, no request
        local stub = live and emote.hidden ~= nil
        local set = live and not stub and hs_imageset(emote.url, emote.h) or nil
        local cls = (budget.holds or budget.last or not over_budget) and modifiers.classify(word) or nil
        if cls then
            -- a modifier word (even one that is also an emote name) waits for the word after it
            flush_run(elems, run, src)
            budget.holds = budget.holds or {}
            table.insert(budget.holds, { word = word, cls = cls, src = src, set = set, stub = stub, emote = emote })
        elseif stub then
            settle(elems, budget, false)
            flush_run(elems, run, src)
            draw_stub(elems, budget, word, emote)
            budget.last = nil
        elseif set then
            local forward = settle(elems, budget, true)
            flush_run(elems, run, src)
            local entry = draw_emote(elems, budget, word, set, emote)
            for _, h in ipairs(forward or {}) do attach_mods(entry, h.cls, h.cls.words) end
            budget.last = entry
        else
            local tid = not over_budget and thread_id(word)
            settle(elems, budget, false)
            budget.last = nil
            if tid then
                budget.n = budget.n + 1
                flush_run(elems, run, src)
                table.insert(elems, {
                    type = "text",
                    text = word,
                    color = "link",
                    style = src.style,
                    tooltip = "heatsync thread " .. tid,
                    link = { type = c2.LinkType.Url, value = net.ORIGIN .. "/thread/" .. tid },
                })
            else
                table.insert(run, word)
            end
        end
        ::next_word::
    end
    flush_run(elems, run, src)
    -- preserve the source element's spacing edge on our last emitted element
    if src.trailing_space == false and #elems > 0 then
        local last = elems[#elems]
        if type(last) == "table" and last.type then
            last.trailing_space = false
        end
    end
end

-- defensive field reads for pcall(fn, el) — named + module-level so the rebuild
-- loop doesn't allocate a fresh closure per element/call just to guard a field.
local function read_type(el) return el.type end
local function read_words(el) return el.words end
local function read_username_flag(el)
    return (el.flags & c2.MessageElementFlag.Username) ~= 0
end

-- is this element the username? (bit-test the Username flag defensively)
local function is_username_el(el)
    local ok, has = pcall(read_username_flag, el)
    return ok and has
end

-- the marker row prepended before the username: heatsync sub-flair badge, then the 🔥
-- heatsync marker OR the heat bar (the caller never asks for both — never an emoji beside a score).
local function insert_markers(elems, msg, want_flame, heat_info, want_flair)
    if want_flair then
        local fl = flair.element_for(msg.user_id)
        if fl then table.insert(elems, fl) end
    end
    if want_flame then
        table.insert(elems, { type = "text", text = FLAME, trailing_space = true })
    end
    if heat_info then
        table.insert(elems, {
            type = "text",
            text = heat_info.glyph,
            color = heat_info.color,
            tooltip = heat_info.tip,
            trailing_space = false,
        })
    end
end

-- is this element a text marker we inserted on a prior render — the 🔥 flame or
-- a heat bar glyph? (single word)
local function is_marker_el(el)
    local ok, w = pcall(read_words, el)
    if not ok or type(w) ~= "table" or #w ~= 1 then return false end
    return w[1] == FLAME or heat.GLYPHS[w[1]] == true
end

-- what goes under a line (an inline image, or a link preview's thumbnail + title)
-- sits on its own line: a linebreak needs a real flag or the layout skips it
local function append_under(elems, under)
    table.insert(elems, { type = "linebreak", flags = c2.MessageElementFlag.Text })
    for _, el in ipairs(under) do table.insert(elems, el) end
end

-- did a prior pass already give this message its image / preview? both stamp
-- their elements with a tooltip
local function read_tooltip(el) return el.tooltip end
local function is_under_el(el)
    local ok, tip = pcall(read_tooltip, el)
    return ok and (tip == images.TIP or tip == previews.TIP)
end
local function is_preview_text_el(el)
    local ok, tip = pcall(read_tooltip, el)
    return ok and tip == previews.TIP
end

local rebuilt

local function build_replacement(msg, read, want_flame, t, heat_info, want_flair, under, ticketed)
    local elems = {}
    local markers_done = false
    local budget = { n = 0, ticketed = ticketed } -- emote/thread elements injected across THIS message
    for _, el in ipairs(msg:elements()) do
        local ok, ty = pcall(read_type, el)
        -- BEFORE the username, strip our own markers from a prior render so
        -- re-processing (backpass) is idempotent — no stacked flames/badges.
        -- our flair badges are the only scaling-images that can precede the username
        -- (sender emotes live in the body); our flame/heat bar are lone-glyph
        -- text runs.
        -- native twitch badges are badge-type elements, so they pass through.
        if not markers_done then
            if ty == "scaling-image" or (ty == "text" and is_marker_el(el)) then
                goto continue
            end
            if is_username_el(el) then
                insert_markers(elems, msg, want_flame, heat_info, want_flair)
                markers_done = true
            end
        end
        if ty == "text" and not (markers_done and is_preview_text_el(el)) then
            rebuild_text_element(elems, el, read, budget, t)
        else
            -- a non-text element ends any modifier adjacency (and returns a held prefix token)
            settle(elems, budget, false)
            budget.last = nil
            if markers_done and (ty == "scaling-image" or ty == "text") and is_under_el(el) then budget.has_img = true end
            -- pass the object through; chatterino clones it (twitch emotes,
            -- badges, timestamps, mentions, reply curves stay verbatim)
            table.insert(elems, el)
        end
        ::continue::
    end
    settle(elems, budget, false)
    -- fallback: no username element detected → markers at the very start
    if not markers_done then
        local pre = {}
        insert_markers(pre, msg, want_flame, heat_info, want_flair)
        for i = #pre, 1, -1 do table.insert(elems, 1, pre[i]) end
    end
    if under and not budget.has_img then append_under(elems, under) end
    return rebuilt(msg, elems)
end

-- a copy of `msg`'s fields around a new element list. `quiet` (a collapsed
-- community-muted line) drops the text a search or filter would still see and any
-- highlight, so nothing of the muted body survives anywhere. `add_flags` is OR'd
-- into the flags (strike.lua marks a moderated line disabled).
function rebuilt(msg, elems, quiet, add_flags)
    local highlight = msg.highlight_color
    if highlight == "" or quiet then highlight = nil end
    local flags = msg.flags
    if quiet and type(flags) == "number" then flags = flags & ~(c2.MessageFlag.Highlighted or 0) end
    if add_flags then flags = (type(flags) == "number" and flags or 0) | add_flags end
    return net.new_message({
        flags = flags,
        id = msg.id,
        parse_time = msg.parse_time,
        search_text = quiet and "" or msg.search_text,
        message_text = quiet and "" or msg.message_text,
        login_name = msg.login_name,
        display_name = msg.display_name,
        localized_name = msg.localized_name,
        user_id = msg.user_id,
        channel_name = msg.channel_name,
        username_color = msg.username_color,
        server_received_time = msg.server_received_time,
        highlight_color = highlight,
        elements = elems,
    })
end
M.rebuilt = rebuilt

-- best-effort message time for the gate above. server_received_time is a
-- stable field read directly elsewhere in this file (build_replacement);
-- timestamp is pcall-guarded since it's a newer/alternate field (hedges a
-- possible future rename) that may not exist on every build. nil (unknown,
-- including chatterino's zero-value placeholder) means renderable() never gates.
local function msg_time(msg)
    local t = msg.server_received_time
    if type(t) == "number" and t == t and t ~= math.huge and t > 0 then return t end
    local ok, t2 = pcall(function() return msg.timestamp end)
    if ok and type(t2) == "number" and t2 == t2 and t2 ~= math.huge and t2 > 0 then return t2 end
    return nil
end

-- the per-message body, factored out so `process` can pcall it by reference
-- instead of allocating a fresh closure on every appended message (hot path).
-- what to add under this message, or nil (nothing enabled, no usable link, already
-- has one, or not ready yet — an unseen url starts its size probe / preview fetch
-- here and gets its line on the back-pass). an image link gets the inline image;
-- any other first link gets a link preview. one or the other, never both.
local function under_for(msg, text)
    if images.marked(msg.id) then return nil end
    if images.enabled() then
        local url = images.detect(text)
        if url then
            local el = images.element_for(url)
            return el and { el } or nil
        end
    end
    if previews.enabled() then
        local url = previews.detect(text)
        if url then return previews.elements_for(url) end
    end
    return nil
end

-- is this one of multichat's injected lines? its tag is the first text element
-- after any timestamp. returns the platform ("kick" | "youtube") or nil. only
-- asked of a line that carries an image link or whose sender may be muted.
local function read_words_of(el) return el.words end
local TAG_PLATFORM = { ["[K]"] = "kick", ["[Y]"] = "youtube" }
local function multichat_platform(msg)
    for _, el in ipairs(msg:elements()) do
        local ok, ty = pcall(read_type, el)
        if ok and ty == "text" then
            local okw, w = pcall(read_words_of, el)
            return okw and type(w) == "table" and TAG_PLATFORM[w[1]] or nil
        end
    end
    return nil
end

-- community mutes: a muted chatter's line collapses to timestamp + badges + name
-- and a short placeholder (the site keeps the row and strips the body; a plugin
-- can't delete). already-collapsed lines carry the placeholder's tooltip.
local function is_mute_el(el)
    local ok, tip = pcall(read_tooltip, el)
    return ok and tip == mutes.TIP
end

local function collapse_muted(ch, msg)
    local elems = {}
    for _, el in ipairs(msg:elements()) do
        if is_mute_el(el) then return false end -- already collapsed
    end
    for _, el in ipairs(msg:elements()) do
        local ok, ty = pcall(read_type, el)
        -- everything up to and including the username survives (timestamp, badges,
        -- the name itself); the body after it is what the community muted
        if ty == "scaling-image" and not (ok and is_username_el(el)) then
            goto skip -- our own markers before the name aren't worth keeping
        end
        table.insert(elems, el)
        if is_username_el(el) then
            elems[#elems + 1] = { type = "text", text = mutes.TEXT, color = "system", tooltip = mutes.TIP }
            local repl = rebuilt(msg, elems, true)
            ch:replace_message(msg, repl)
            M.replaced_count = M.replaced_count + 1
            return true
        end
        ::skip::
    end
    -- no username element found: a plain labelled placeholder instead
    local who = type(msg.display_name) == "string" and msg.display_name ~= "" and msg.display_name or msg.login_name
    ch:replace_message(msg, rebuilt(msg, {
        { type = "text", text = tostring(who) .. ":", color = "system" },
        { type = "text", text = mutes.TEXT, color = "system", tooltip = mutes.TIP },
    }, true))
    M.replaced_count = M.replaced_count + 1
    return true
end

local function channel_name_of(ch)
    local ok, name = pcall(function() return ch:get_name() end)
    return ok and type(name) == "string" and name or ""
end

-- kick/youtube lines multichat injected carry no heatsync lookups of their own
-- to rebuild for; the only thing to add is the inline image / link preview, with every existing
-- element passed through untouched.
local function do_line(ch, msg, hint, text)
    if (msg.flags & c2.MessageFlag.System) ~= 0 then return end
    if mutes.enabled() then
        local plat = multichat_platform(msg)
        if plat and mutes.is_muted(channel_name_of(ch), msg.login_name, plat) then
            collapse_muted(ch, msg)
            return
        end
    end
    local under = under_for(msg, text)
    if not under or not multichat_platform(msg) then return end
    local elems = {}
    for _, el in ipairs(msg:elements()) do
        if is_under_el(el) then return end
        table.insert(elems, el)
    end
    append_under(elems, under)
    local repl = rebuilt(msg, elems)
    if hint then ch:replace_message(msg, repl, hint) else ch:replace_message(msg, repl) end
    M.replaced_count = M.replaced_count + 1
end

-- the picks ticket `n` holds, or nil when its answer isn't in yet (the line shows plain and is redrawn
-- when it lands) or there is none. a ticket proves the sender uses heatsync, so it earns
-- the flame the same as a sender we saw post an emote
local function ticket_picks(login, n)
    local id = ticket.id(n)
    local picks = id and ticketpicks.resolve(id)
    if type(picks) ~= "table" then return nil end
    senders.note_hs(login)
    return picks
end

-- the sender's map with a ticket's picks over it, for this one line: a ticket's words are that line's
-- picks, not the sender's inventory, so nothing is stored on the sender
local function with_picks(sender_map, picks)
    if type(sender_map) ~= "table" then return picks end
    return setmetatable({}, { __index = function(_, k) return picks[k] or sender_map[k] end })
end

local function do_process(ch, msg, hint)
    local login = msg.login_name
    if type(login) ~= "string" or login == "" then return end
    -- skip multichat-injected kick/youtube messages: they have an empty
    -- channel_name (native twitch messages always carry it). running them through here would redundantly
    -- rebuild them and, worse, a kick/yt username colliding with a cached
    -- twitch HS login would false-flag them. multichat does its own emote
    -- rendering, so there's nothing to gain here anyway.
    if type(msg.channel_name) ~= "string" or msg.channel_name == "" then
        local line_text = msg.message_text
        if type(line_text) == "string" then return do_line(ch, msg, hint, line_text) end
        return
    end
    if (msg.flags & c2.MessageFlag.System) ~= 0 then return end
    local text = msg.message_text
    if type(text) ~= "string" or text == "" then return end

    -- community-muted chatter: collapse and stop (nothing else is worth looking up)
    if mutes.enabled() and mutes.is_muted(msg.channel_name, login, "twitch") then
        collapse_muted(ch, msg)
        return
    end

    -- learn recently-used emotes from your OWN outgoing messages — the only
    -- usage signal the plugin can observe (click-to-insert has no callback).
    -- feeds the recents row at the top of the /hsemotes menu.
    if login == senders.own_login then recents.note(text) end

    -- twitch login_name is already canonical-lowercase; no string.lower alloc
    local sender_map = senders.resolve(login, msg.user_id)
    if sender_map == false then sender_map = nil end
    -- a line sent by someone signed out of heatsync ends in an invisible ticket (the picks they filed):
    -- take it off every line we rebuild, the way every client does, and draw what it holds
    local ticketed = false
    if string.find(text, "\243\160", 1, true) and login ~= senders.own_login then
        local n = select(2, ticket.strip(text))
        if n then
            ticketed = true
            local picks = ticket_picks(login, n)
            if picks and next(picks) ~= nil then sender_map = with_picks(sender_map, picks) end
        end
    end
    -- the room's set answers first (emote law: a typed word is the room's emote);
    -- the sender's own set answers what the room doesn't hold
    local room_map = room.map(msg.channel_name)
    local read = nil
    if room_map or sender_map then read = lawdata.reader(room_map or nil, sender_map) end

    -- rebuild if the message has renderable HS content, OR the sender is a
    -- known HS user with the flame on, OR the sender has a chatterino badge,
    -- a heat bar, or a sub flair (each resolved from a batched, cached lookup —
    -- an unseen chatter queues one and renders plain until it lands).
    -- the flame tags OTHER heatsync users so you can spot them — it's pointless
    -- on your own messages, and skipping them avoids a needless rebuild that
    -- would drop your native channel badges (e.g. your sub badge).
    local want_flame = store.flame_enabled() and login ~= senders.own_login
        and senders.is_known_hs(login)
    local t = msg_time(msg)
    net.note_wall(t) -- a live message's server time anchors the wall clock (net.lua)
    local heat_info = heat.info(login)
    -- a line wears the flame OR the heat bar, never both side by side (the
    -- extension's hsMarksWear): a score earns the bar and the bar replaces the 🔥
    if heat_info then want_flame = false end
    local want_flair = flair.has(msg.user_id, login)
    local under = under_for(msg, text)
    -- O(1) checks first; only pay the O(words) has_hits scan when neither the
    -- flame, a heat bar nor a flair already forces the rebuild (Lua
    -- `or` short-circuits).
    if not (want_flame or heat_info or want_flair or under or has_hits(text, read, t) or ticketed) then return end

    local repl = build_replacement(msg, read, want_flame, t, heat_info, want_flair, under, ticketed)
    if hint then
        ch:replace_message(msg, repl, hint)
    else
        ch:replace_message(msg, repl)
    end
    M.replaced_count = M.replaced_count + 1
    if under then images.mark(msg.id) end
end

-- shared by the live hook and the back-pass. hint is the 1-based index when
-- known (live: the just-appended message is last).
local function process(ch, msg, hint)
    if processing then return end
    processing = true
    local ok, err = pcall(do_process, ch, msg, hint)
    processing = false
    if not ok then
        -- a systemic failure (api drift) would fire per-message; log the
        -- first few, then go quiet instead of flooding the log
        ok_streak = 0
        fail_count = fail_count + 1
        if fail_count <= 3 then
            net.log_warn("render failed: " .. tostring(err))
            if fail_count == 3 then
                net.log_warn("render errors continue; suppressing further logs")
            end
        end
    elseif fail_count > 0 then
        -- re-arm logging only after a SUSTAINED clean run (see RESET_STREAK) —
        -- a single clean miss can't unmute a flapping fault mid-episode, but a
        -- resolved fault eventually clears so a future, unrelated fault logs again.
        ok_streak = ok_streak + 1
        if ok_streak >= RESET_STREAK then
            fail_count = 0
            ok_streak = 0
        end
    end
end

local function hook(ch, name)
    local handle = ch:on_message_appended(function(msg, _)
        -- count_messages() is evaluated as an argument, BEFORE process()'s inner
        -- pcall — guard it so a torn-down channel mid-tick can't escape raw into
        -- chatterino's native dispatch. nil hint just makes replace_message
        -- resolve the index itself.
        local ok, n = pcall(function() return ch:count_messages() end)
        process(ch, msg, ok and n or nil)
    end)
    hooked[name] = { handle = handle, ch = ch }
    net.log_info("rendering hooked for #" .. name)
    if not is_real_channel(name) then return end
    -- one-time presence line in the first real hooked channel (discoverability)
    if M.boot_fn and not M.boot_done then
        M.boot_done = true
        local ok, line = pcall(M.boot_fn)
        if ok and type(line) == "string" and line ~= "" then
            pcall(function() ch:add_system_message(line) end)
        end
    end
    if M.on_channel_found then
        pcall(M.on_channel_found, "twitch", name)
    end
    -- a channel just got hooked → heatsync should archive it. name is already
    -- twitch's canonical-lowercase login (same fact do_process relies on).
    signal_relay(name)
end

-- walk all windows → tabs → splits and hook any twitch channel we haven't
-- seen; unhook channels whose objects expired (tab closed). a close+reopen
-- yields a fresh channel object, picked up on the next sweep.
function M.discover()
    if not M.started then return end
    -- prune first so a reopened channel can rehook under the same name
    for name, h in pairs(hooked) do
        local ok, valid = pcall(function() return h.ch:is_valid() end)
        if not ok or not valid then
            pcall(function() h.handle:disconnect() end)
            hooked[name] = nil
            -- drop from ws desired-state too, else reconnect rejoins a room
            -- for a channel that's no longer open (joined{} would grow forever)
            if M.on_channel_gone then pcall(M.on_channel_gone, "twitch", name) end
            net.log_info("rendering unhooked for #" .. name)
            room.forget(name)
            relay_sent[name] = nil -- keep the throttle map bounded to open tabs
        end
    end
    local ok, err = pcall(function()
        for _, win in ipairs(c2.windows:all()) do
            local nb = win.notebook
            if nb then
                for i = 0, nb.page_count - 1 do
                    local page = nb:page_at(i)
                    if page then
                        for _, split in ipairs(page:splits()) do
                            local ch = split.channel
                            -- is_twitch_channel() is the robust predicate;
                            -- get_type() == c2.ChannelType.Twitch is NOT — the
                            -- ChannelType enum values aren't exposed as the
                            -- typings imply (c2.ChannelType.Twitch reads nil at
                            -- runtime), so that comparison never matched.
                            local is_tw = false
                            if ch and ch:is_valid() then
                                pcall(function() is_tw = ch:is_twitch_channel() end)
                            end
                            if is_tw then
                                -- hooks missing → skip THIS channel, not the whole
                                -- sweep (a bare `return` aborted every other open
                                -- tab too). the verdict is build-wide + memoized,
                                -- so this just cleanly no-ops each split.
                                if caps.confirm_msg_hooks(ch) then
                                    local name = ch:get_name()
                                    if name ~= "" and not hooked[name] then
                                        hook(ch, name)
                                    end
                                end
                            end
                        end
                    end
                end
            end
        end
    end)
    if not ok then
        net.log_warn("channel discovery failed: " .. tostring(err))
    end
    -- re-signal every hooked channel; signal_relay's own 5-min throttle means
    -- this 5s sweep is a no-op for a channel until its window is actually up —
    -- piggybacking here avoids a second timer just for the relay.
    for name in pairs(hooked) do
        signal_relay(name)
    end
end

-- a sender's emote set just arrived: re-render their recent messages in
-- every hooked channel (messages are frozen, so this is replace, not mutate)
local BACKPASS_DEPTH = 50
local function run_backpass(login)
    if not M.started then return end
    for _, h in pairs(hooked) do
        -- isolate per channel: one channel throwing (e.g. it went stale between
        -- the is_valid check and use) must not skip the backpass for the others.
        pcall(function()
            if not h.ch:is_valid() then return end
            for _, msg in ipairs(h.ch:message_snapshot(BACKPASS_DEPTH)) do
                if string.lower(msg.login_name or "") == login then
                    process(h.ch, msg, nil)
                end
            end
        end)
    end
end

-- an image's size just landed: rebuild the recent lines carrying that url (any
-- sender, twitch or merged kick/youtube) in every hooked channel
function M.backpass_url(url)
    if not M.started then return end
    for _, h in pairs(hooked) do
        pcall(function()
            if not h.ch:is_valid() then return end
            for _, msg in ipairs(h.ch:message_snapshot(BACKPASS_DEPTH)) do
                if images.detect(msg.message_text) == url then process(h.ch, msg, nil) end
            end
        end)
    end
end

-- a link preview's data (and thumbnail size) just landed: rebuild the recent lines
-- whose first link it is, in every hooked channel
function M.backpass_preview(url)
    if not M.started then return end
    for _, h in pairs(hooked) do
        pcall(function()
            if not h.ch:is_valid() then return end
            for _, msg in ipairs(h.ch:message_snapshot(BACKPASS_DEPTH)) do
                if previews.detect(msg.message_text) == url then process(h.ch, msg, nil) end
            end
        end)
    end
end

-- a ticket's picks just landed: rebuild the recent lines that carry it, in every hooked channel
function M.backpass_ticket(id)
    if not M.started then return end
    for _, h in pairs(hooked) do
        pcall(function()
            if not h.ch:is_valid() then return end
            for _, msg in ipairs(h.ch:message_snapshot(BACKPASS_DEPTH)) do
                local text = msg.message_text
                if type(text) == "string" and string.find(text, "\243\160", 1, true) then
                    local n = select(2, ticket.strip(text))
                    if n and ticket.id(n) == id then process(h.ch, msg, nil) end
                end
            end
        end)
    end
end

-- an account-mute change: re-run every hooked channel's recent lines
function M.backpass_all()
    if not M.started then return end
    for name in pairs(hooked) do M.backpass_channel(name) end
end

-- does the line say a word this set draws? (no threadlinks: those were drawn already)
local function says_a_word_of(text, map)
    for word in string.gmatch(text, "%S+") do
        local rec = map[word]
        if not rec and #word > 1 and string.byte(word, -1) == 48 then rec = map[string.sub(word, 1, -2)] end -- `name0`
        if renderable(rec) and not store.is_blocked(word, rec.hash) then return true end
    end
    return false
end

-- the channel's room set just landed: rebuild its recent lines that say one of
-- its words (nothing else is worth a replace)
function M.backpass_room(name, map)
    if not M.started or type(map) ~= "table" then return end
    local h = hooked[name]
    if not h then return end
    pcall(function()
        if not h.ch:is_valid() then return end
        for _, msg in ipairs(h.ch:message_snapshot(BACKPASS_DEPTH)) do
            local text = msg.message_text
            if type(text) == "string" and says_a_word_of(text, map) then process(h.ch, msg, nil) end
        end
    end)
end

-- a channel's community-mute list just landed: collapse its muted chatters' recent lines
function M.backpass_channel(name)
    if not M.started then return end
    local h = hooked[name]
    if not h then return end
    pcall(function()
        if not h.ch:is_valid() then return end
        for _, msg in ipairs(h.ch:message_snapshot(BACKPASS_DEPTH)) do process(h.ch, msg, nil) end
    end)
end

-- coalesce backpasses: senders.on_loaded fires once per resolved sender, and a
-- senderKeys invalidate (up to 50 targets) or a batch flush (up to 15) can land
-- several in one tick — without this each would run the O(channels × 50-msg
-- snapshot) scan back-to-back. collect the distinct logins touched in a tick
-- and run each once, ~1 frame later. no timers (t0/t1) → run immediately, unchanged.
local backpass_pending = {}
local backpass_pending_n = 0
local backpass_armed = false
local BACKPASS_COALESCE_MS = 120
-- cap distinct logins queued in one coalesce window: the ws has no incoming rate
-- limit, so a hostile server could otherwise flood many broadcast/invalidate
-- frames in 120ms and grow this set (and the drain's O(channels×snapshot) work)
-- unbounded. a legit batch touches few distinct senders, so 256 is generous headroom.
local BACKPASS_PENDING_MAX = 256
function M.backpass(login)
    if not M.started or type(login) ~= "string" or login == "" then return end
    if not caps.later then return run_backpass(login) end
    if backpass_pending[login] == nil then
        if backpass_pending_n >= BACKPASS_PENDING_MAX then return end -- drop overflow
        backpass_pending_n = backpass_pending_n + 1
    end
    backpass_pending[login] = true
    if backpass_armed then return end
    backpass_armed = true
    local ok = pcall(c2.later, function()
        backpass_armed = false
        local todo = backpass_pending
        backpass_pending = {}
        backpass_pending_n = 0
        for lg in pairs(todo) do run_backpass(lg) end
    end, BACKPASS_COALESCE_MS)
    if not ok then -- timer refused: drain immediately so nothing is lost
        backpass_armed = false
        local todo = backpass_pending
        backpass_pending = {}
        backpass_pending_n = 0
        for lg in pairs(todo) do run_backpass(lg) end
    end
end

function M.start()
    if M.started then return end
    M.started = true
    senders.on_loaded = function(login) M.backpass(login) end
    room.on_loaded = function(channel, map) M.backpass_room(channel, map) end
    heat.set_on_loaded(function(login) M.backpass(login) end)
    flair.set_on_loaded(function(login) M.backpass(login) end)
    images.on_loaded = function(url) M.backpass_url(url) end
    mutes.set_on_loaded(function(channel) M.backpass_channel(channel) end)
    ticketpicks.set_on_loaded(function(id) M.backpass_ticket(id) end)
    previews.on_ready = function(url) M.backpass_preview(url) end
    images.on_settled = function(url) previews.thumb_settled(url) end
    inventory.on_change = function()
        pcall(function() require("blockkey").migrate() end)
        if inventory.login then M.backpass(inventory.login) end
    end
    M.discover()
end

-- reload safety: chatterino tears down the lua state on reload, but
-- connection handles don't gc-disconnect — drop them explicitly
function M.stop()
    for name, h in pairs(hooked) do
        pcall(function() h.handle:disconnect() end)
        hooked[name] = nil
    end
    relay_sent = {}
    M.started = false
end

function M.stats()
    local n = 0
    for _ in pairs(hooked) do n = n + 1 end
    return n, M.replaced_count
end

return M
