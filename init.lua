-- heatsync chatterino plugin (version tracked in info.json)
--
-- what it does, by what your build supports (see caps.lua):
--   t2 (nightly)  inline rendering: your + other chatters' heatsync emotes
--                 as real images, >>id threadlinks clickable; plus all of t1
--   t1 (2.5.5+)   live inventory sync over websocket, tab-complete from
--                 your inventory + 7tv global, /hsmoments, /hslogs
--   t0 (older)    tab-complete only, refresh piggybacks on completions
--
-- the websocket is always anonymous and nearly every endpoint is public. the one
-- exception is the opt-in heatsync login (/hslogin, account.lua): its token is sent
-- only as a Bearer header to https://heatsync.org/api/cli/*, nowhere else. with no
-- login the plugin behaves exactly as it always has.
local caps = require("caps")
local net = require("net")
local inventory = require("inventory")
local seventv = require("seventv")
local law = require("law")
local lawctx = require("lawctx")
local senders = require("senders")
local ticketpicks = require("ticketpicks")
local ws = require("ws")
local render = require("render")
local commands = require("commands")
local menu = require("menu")
local store = require("store")
local multichat = require("multichat")
local recents = require("recents")
local live = require("live")
local events = require("events")
local strike = require("strike")
local pin = require("pin")
local spike = require("spike")
local heat = require("heat")
local flair = require("flair")
local submark = require("submark")
local namecolor = require("namecolor")
local mutes = require("mutes")
local account = require("account")
local account_sync = require("account_sync")

-- tab-complete popup size (shared ceiling: own inventory fills first, then the
-- 7tv/bttv/ffz catalog appends into whatever room is left). raised 25→40 so a
-- heavy inventory surfaces more of YOUR own matching emotes before the cap
-- truncates them (the watchlist concern). it does NOT reserve catalog budget —
-- inventory-first is intended; catalog stays the secondary suggestion.
local COMPLETION_CAP = 40

-- ----- account access -----
-- every access in the chain pcall-guarded once here: the api can throw and
-- the selected account can go invalid mid-session (removed in settings).
local function current_login_safe()
    local ok_acc, acc = pcall(c2.current_account)
    if not ok_acc or not acc then return nil end
    local ok_valid, valid = pcall(function() return acc:is_valid() end)
    if not ok_valid or not valid then return nil end
    local ok_anon, anon = pcall(function() return acc:is_anon() end)
    if not ok_anon or anon then return nil end
    local ok_login, login = pcall(function() return acc:login() end)
    if not ok_login or type(login) ~= "string" or login == "" then return nil end
    return string.lower(login)
end

local last_login = nil

local function adopt_login(login)
    last_login = login
    senders.own_login = login
    inventory.refresh(login)
    if caps.tier >= 1 then ws.watch(login) end
end

-- ----- t0 fallback: completion-piggybacked refresh -----
-- pre-2.5.5 builds have neither timers nor a clock: without c2.later, net.now()
-- is frozen at 0 (see net.lua), so every elapsed-seconds throttle is dead. the
-- t0 path therefore COUNTS completion callbacks (the only thing that recurs
-- during normal use) and reconciles on a count cadence instead of wall-clock.
-- when the user never types nothing refreshes — no clock exists to drive it and
-- a busy-loop is not acceptable; /hsrefresh is the manual escape hatch.
local FULL_REFRESH_INTERVAL_S = 15 * 60
local BOOT_RETRY_BACKOFF_S = 10
local last_full_refresh_ts = 0

-- t1/t2 elapsed-seconds reconcile, armed by net.every (net.now() advances).
local function login_and_refresh_tick()
    -- one-shot boot retry after a transport failure before first load
    if inventory.boot_failed_at and not inventory.boot_retry_used
        and (net.now() - inventory.boot_failed_at) >= BOOT_RETRY_BACKOFF_S then
        inventory.boot_retry_used = true
        inventory.boot_failed_at = nil
        if last_login then
            net.log_info("retrying boot inventory fetch after backoff")
            inventory.refresh(last_login)
        end
    end

    local login = current_login_safe()
    if not login then return end
    if login ~= last_login then
        net.log_info("account switched to " .. login .. "; refreshing inventory")
        last_full_refresh_ts = net.now()
        adopt_login(login)
        return
    end
    if (net.now() - last_full_refresh_ts) >= FULL_REFRESH_INTERVAL_S then
        last_full_refresh_ts = net.now()
        inventory.refresh(login)
    end
end

-- t0 count-based reconcile: rides the completion callback since no clock ticks.
local COMPLETIONS_PER_CHECK = 20     -- account-switch cadence
local COMPLETIONS_PER_REFRESH = 400  -- periodic re-fetch (t0 has no ws deltas)
local piggyback_ticks = 0

local function piggyback_tick()
    piggyback_ticks = piggyback_ticks + 1
    -- recover a failed first load quickly, without waiting a full check cycle
    if inventory.boot_failed_at and not inventory.boot_retry_used
        and (piggyback_ticks % 3) == 0 then
        inventory.boot_retry_used = true
        inventory.boot_failed_at = nil
        if last_login then
            net.log_info("retrying boot inventory fetch after backoff")
            inventory.refresh(last_login)
        end
    end
    if (piggyback_ticks % COMPLETIONS_PER_CHECK) ~= 0 then return end
    local login = current_login_safe()
    if not login then return end
    if login ~= last_login then
        net.log_info("account switched to " .. login .. "; refreshing inventory")
        adopt_login(login)
        return
    end
    if piggyback_ticks >= COMPLETIONS_PER_REFRESH then
        piggyback_ticks = 0
        inventory.refresh(login)
    end
end

-- ----- completion hook -----
local function strip_leading_colon(query)
    if string.sub(query, 1, 1) == ":" then
        return string.sub(query, 2)
    end
    return query
end

local function build_completions(event)
    -- best-effort; must never take down completions
    if not caps.later then
        pcall(piggyback_tick)
    end

    local query = event.query or ""
    if query == "" then return {} end
    local raw = strip_leading_colon(query)
    local q = string.lower(raw)
    if q == "" then return {} end
    q = string.sub(q, 1, seventv.MAX_CHARS)

    -- the emote law's offer (docs/emote-law.md "offer"): the exact name you typed first, then the
    -- names you use, then your set and the search answers, each ranked starts-with / word-start /
    -- inside; blocked emotes never. a leading `:` is optional and never part of the name
    local typed = string.sub(raw, 1, seventv.MAX_CHARS)
    local ok1, hits = pcall(function()
        local catalog = lawctx.catalog(seventv.matches(q))
        return law.offer(typed, lawctx.ctx(nil, catalog), COMPLETION_CAP * 2)
    end)
    local values, seen = {}, {}
    if ok1 then
        for _, c in ipairs(hits) do
            -- one name once: two copies of a name are two pictures to the law, one word to the box
            if not seen[c.emote.name] and #values < COMPLETION_CAP then
                seen[c.emote.name] = true
                values[#values + 1] = c.emote.name
            end
        end
    else
        net.log_warn("completion offer failed: " .. tostring(hits))
    end
    -- chatterino inserts a plugin completion value VERBATIM — unlike its native
    -- channel-emote/user completions, which carry a trailing space. so a picked
    -- emote butts against the next word, and a :frieren popup shows a mix (native
    -- entries spaced, ours not). append the space ourselves so every entry spaces
    -- consistently. safe: names are already space-free + no leading /|. (net.
    -- is_safe_name), so a trailing space can't fuse a command.
    for i = 1, #values do
        values[i] = values[i] .. " "
    end
    return values
end

c2.register_callback(
    c2.EventType.CompletionRequested,
    function(event)
        -- whole body guarded so a bug here can never take down completions
        local ok, values = pcall(build_completions, event)
        if not ok then
            net.log_warn("completion handler failed: " .. tostring(values))
            values = {}
        end
        return { hide_others = false, values = values }
    end
)

-- own-inventory delta iff `_ch` is our emote:watch room ("emotes/<id>").
-- emitInventoryEvent (server) always dual-emits to `user:<id>` (auth-only,
-- never reaches this anonymous socket) AND `emotes/<id>` (what emote:watch
-- joins) — server/services/ws-connections.ts:emitInventoryEvent, verified
-- against the running server 2026-09-24. `emotes:refresh` goes through the
-- exact same helper, so it ALWAYS carries this _ch too; there's no bare
-- (unmarked) form to hedge for. everything else with these types is the
-- global viewer-push broadcast (ws-connections.ts:broadcast, no _ch at all)
-- for some OTHER user's inventory change.
local function is_own_inventory_ch(ch)
    return type(ch) == "string" and string.sub(ch, 1, 7) == "emotes/"
end

-- ----- websocket event dispatch -----
local function on_ws_event(msg)
    -- multichat (kick/yt live chat injection) claims its own message types
    if multichat.dispatch(msg) then return end
    -- a deleted / banned kick or youtube line is struck
    if strike.handle(msg) then return end
    -- opt-in go-live / went-offline lines for linked kick/yt sources
    if live.handle(msg) then return end
    -- redeems, raids out, hype trains, polls, predictions: a row each, one switch each
    if events.handle(msg) then return end
    -- the channel's heatsync pinned message (view-only)
    if pin.handle(msg) then return end
    -- opt-in moment spikes for channels open here
    if spike.handle(msg) then return end
    -- global heat refresh for chatters we already hold (heat bars)
    if heat.handle(msg) then return end
    local t = msg.type
    if t == "emote:added" or t == "emote:removed" or t == "emotes:refresh" then
        if is_own_inventory_ch(msg._ch) then
            -- own-inventory delta: one debounced re-fetch covers add/remove/
            -- rename/undo/set-swap identically. _seq doubles as the cache-bust
            -- query param since GET /api/users/<id>/emotes is edge-cached 60s.
            inventory.refresh_soon(msg._seq)
        else
            -- another user's change, fanned out to every anonymous socket. we
            -- never cache the pushed emoteData directly (it isn't filtered per
            -- viewer server-side) — senderKeys below drives an authoritative
            -- refetch through the same parse_emote_row gate as everything else.
            if t == "emote:removed" and type(msg.username) == "string" and type(msg.emoteName) == "string" then
                senders.forget(msg.username, msg.emoteName)
            end
            if type(msg.senderKeys) == "table" then
                senders.invalidate(msg.senderKeys, msg.ver)
            end
        end
    elseif t == "emote:broadcast" then
        senders.feed_broadcast(msg.username, msg.emoteName, msg.emoteData)
    end
    -- everything else on joined rooms (typing, per-post heat) is ignored
end

-- ----- boot -----
caps.detect()
net.log_info("boot: " .. caps.name() ..
    " (timers=" .. tostring(caps.later) ..
    " ws=" .. tostring(caps.websocket) ..
    " images=" .. tostring(caps.images) ..
    " windows=" .. tostring(caps.windows) ..
    " menus=" .. tostring(caps.menus) .. ")")

commands.register(current_login_safe)
-- opt-in login: restore a saved session (if any) and let a mute change re-collapse
-- open channels. inert without a token or a build that can do it.
if caps.account then
    account_sync.on_mutes_changed = function() pcall(render.backpass_all) end
    account.load()
    require("kickdevice").load() -- a kick login kept on this device (no heatsync account), if there is one
end
menu.register() -- no-op unless caps.menus (context menus, chatterino #6961)
senders.own_map_fn = function() return inventory.map end
recents.load() -- restore recently-used emotes for the /hsemotes menu

if caps.tier >= 1 then
    ws.on_event = on_ws_event
    -- multichat needs only stable APIs (add_message + by_name), so it rides
    -- tier>=1 alongside ws. re-subscribe its sources whenever the ws (re)connects.
    multichat.load()
    -- the first connect also fetches pins for persisted kick links (twitch tabs
    -- fetch on open); later reconnects only re-subscribe
    local pins_booted = false
    ws.on_reconnect = function()
        multichat.on_ws_up()
        if not pins_booted then
            pins_booted = true
            pcall(pin.refetch, true)
        end
    end
    multichat.on_kick_linked = function(slug) pcall(pin.fetch, "kick", slug) end
    -- youtube has no stream:online/offline of its own — feed live.lua's
    -- go-live/offline line off youtube:status changes instead (see live.lua).
    multichat.on_youtube_status = live.youtube_status
    -- a reconnect after a long rx gap may have missed invalidations — mark
    -- every cached sender stale so the next message from them refetches.
    -- ...and may have missed a pin:set, so re-fetch every joined room's pin too,
    -- and an emote added or removed on your own inventory (site, another device)
    -- went to nobody: read it again now, not at the 15-minute reconcile. the
    -- profile read is edge-cached, so a counter busts it.
    ws.on_resync = function()
        senders.expire_all()
        pcall(pin.refetch, false)
        pcall(inventory.refresh_soon, math.floor(net.now()))
    end
    ws.start()
end

-- auto-multichat: when a twitch channel is hooked, look up its heatsync
-- profile and link the streamer's kick/youtube chat if they're publicly known
-- (the profile endpoint only reveals cross-platform links for opted-in or
-- shadow streamers to anonymous callers).
local function try_auto_multichat(channel)
    if not store.auto_multichat_enabled() then return end
    net.get_json(net.ORIGIN .. "/api/profile/" .. net.percent_encode(channel) .. "?platform=twitch", 8000, function(payload)
        local p = payload and payload.profile
        if not p then return end
        -- the twitch tab may have been closed while this fetch was in flight
        -- (channel-hopping): linking now would create a kick join / yt subscription
        -- for a gone tab that unlink_auto (tab-close) already ran past — an orphan
        -- pinned for the process lifetime. skip if the tab isn't open anymore.
        local tab = c2.Channel.by_name(channel)
        if not (tab and tab:is_valid()) then return end
        if type(p.kick_username) == "string" and p.kick_username ~= "" then
            if multichat.link(channel, "kick", p.kick_username, true) then
                net.log_info("auto-multichat: linked kick:" .. p.kick_username .. " → #" .. channel)
            end
        end
        if type(p.youtube_username) == "string" and p.youtube_username ~= "" then
            multichat.link(channel, "yt", p.youtube_username, true, p.youtube_channel_id)
        end
    end)
end

if caps.tier == 2 then
    render.on_channel_found = function(platform, channel)
        ws.join(platform, channel)
        if platform == "twitch" then
            try_auto_multichat(channel)
            pcall(pin.fetch, "twitch", channel)
        end
    end
    render.on_channel_gone = function(platform, channel)
        ws.leave(platform, channel)
        -- twitch tab closed → drop its ephemeral auto-multichat subscriptions
        if platform == "twitch" then multichat.unlink_auto(channel) end
    end
    render.boot_fn = function()
        local n = inventory.count()
        local who = inventory.login and (" as " .. inventory.login) or ""
        local arch = store.archive_enabled() and " · telling heatsync which channels you watch so it archives them (/hsarchive off to opt out)" or ""
        local am = store.auto_multichat_enabled() and " · auto-merging linked kick/yt chat (/hsmulti auto off)" or ""
        -- the first tab usually hooks before the inventory fetch lands; a bare
        -- "0 emotes" there reads as broken, so only show a real count
        local count = n > 0 and (" · " .. tostring(n) .. " emotes") or ""
        return "🔥 heatsync active" .. who .. count ..
            " · /hsemotes menu · :name tab-complete · /hssearch the archive · /hshelp for all commands" .. arch .. am
    end
    render.start()
end

do
    local login = current_login_safe()
    if login then
        last_full_refresh_ts = net.now()
        adopt_login(login)
    else
        net.log_warn("no signed-in twitch account at boot; will pick it up when you sign in")
    end
end

if caps.later then
    -- account switch + boot retry (60s), full-refresh reconcile vs missed ws
    -- events (15min via the same tick), queued-refresh drain (5s),
    -- sender batch flush (2s), ws heartbeat (25s) + stale watchdog (30s),
    -- channel discovery sweep (5s, t2)
    net.every(60 * 1000, login_and_refresh_tick)
    net.every(5 * 1000, function()
        inventory.drain_queued()
        -- boot retry shouldn't wait for the 60s tick
        if inventory.boot_failed_at then login_and_refresh_tick() end
    end)
    net.every(2 * 1000, senders.flush)
    net.every(2 * 1000, ticketpicks.flush)
    -- account: renew a token near its end + re-pull mutes/blocks/rules (no-op logged out)
    if caps.account then net.every(5 * 60 * 1000, account_sync.tick) end
    -- cosmetic lookup batches (heat bars, sub flair, name colors, community mutes): one request
    -- per handful of new chatters on a slower beat than senders (never urgent).
    -- each flush is isolated so one failing can't starve the others.
    net.every(4 * 1000, function()
        for _, flush in ipairs({ heat.flush, flair.flush, submark.flush, namecolor.flush, mutes.flush }) do
            local ok, err = pcall(flush)
            if not ok then net.log_warn("lookup flush failed: " .. tostring(err)) end
        end
    end)
    if caps.tier >= 1 then
        net.every(25 * 1000, ws.heartbeat)
        net.every(30 * 1000, ws.watchdog)
        -- reuses the same 60s cadence as the reconcile tick above rather than a
        -- bespoke interval; multichat.retry_yt_tick halves it to ~120s itself
        -- (server limit is 5 yt subs/60s/socket).
        net.every(60 * 1000, multichat.retry_yt_tick)
    end
    if caps.tier == 2 then
        net.every(5 * 1000, render.discover)
    end
end
