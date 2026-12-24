-- emote commands: your inventory, search, browsing others, local blocks.
local net = require("net")
local inventory = require("inventory")
local seventv = require("seventv")
local picker = require("picker")
local recents = require("recents")
local store = require("store")
local blockkey = require("blockkey")
local law = require("law")
local lawctx = require("lawctx")
local u = require("cmdutil")
local source = require("source")

local M = {}

-- browse anyone's heatsync inventory (whois, for emotes): resolve the login
-- to its heatsync id, fetch that user's emote set, show it as a click-to-
-- insert grid. uses the same public endpoints the sender-emote path already
-- reads (see senders.lua) — nothing private, and it never feeds the render
-- path (privacy invariant: only the SENDER's own inventory renders inline).
-- shared by /hsinv and the right-click "emotes" menu action.
local INV_PER_PAGE = 50
function M.inv(channel, user, page)
    local ctx = { channel = channel }
    if not u.is_valid_name(user) then
        u.sysmsg(ctx, "usage: /hsinv <user> [page] — shows a user's heatsync emotes; click to insert")
        return
    end
    if not (page and page >= 1 and math.floor(page) == page) then page = 1 else page = math.floor(page) end
    local luser = string.lower(user)
    net.get_json(net.ORIGIN .. "/api/profile/" .. net.percent_encode(luser), 8000, function(payload, err)
        local p = type(payload) == "table" and type(payload.profile) == "table" and payload.profile or nil
        local uid = p and p.id
        local ok_id = (type(uid) == "number" and uid > 0)
            or (type(uid) == "string" and string.match(uid, "^%d+$") ~= nil)
        if not p or not ok_id then
            u.sysmsg(ctx, "no heatsync profile for '" .. user .. "'" .. (err and (" (" .. tostring(err) .. ")") or ""))
            return
        end
        local who = tostring(p.display_name or p.username or luser)
        net.get_json(net.ORIGIN .. "/api/users/" .. tostring(uid) .. "/emotes", 10000, function(pl, err2)
            local rows = pl and (pl.emotes or pl.data or pl.items)
            if type(rows) ~= "table" then
                u.sysmsg(ctx, "couldn't load " .. who .. "'s emotes" .. (err2 and (" (" .. tostring(err2) .. ")") or ""))
                return
            end
            local items = {}
            for _, e in ipairs(rows) do
                local rec = net.parse_emote_row(e)
                if rec then
                    items[#items + 1] = { name = rec.name, url = rec.url, w = rec.w, h = rec.h,
                        hs = true, label = rec.name .. " · " .. who }
                end
            end
            if #items == 0 then
                u.sysmsg(ctx, who .. " has no heatsync emotes")
                return
            end
            -- paginate like /hsemotes so a 200-emote inventory doesn't dump
            -- one oversized message
            local total = #items
            local pages, from, to
            pages, page, from, to = u.paginate(total, page, INV_PER_PAGE)
            local slice = {}
            for i = from, to do slice[#slice + 1] = items[i] end
            local nav = pages > 1 and (" · page " .. page .. "/" .. pages ..
                " · /hsinv " .. luser .. " " .. (page < pages and page + 1 or 1) .. " for more") or ""
            local header = "[heatsync] " .. who .. "'s emotes (" .. total .. ")" .. nav .. " — click to insert:"
            if not picker.render(channel, header, slice) then u.sysmsg(ctx, "emote menu render failed") end
        end)
    end)
end

-- local emote block/unblock: hides ONE exact emote (keyed by its content hash,
-- never its name) from rendering + tab-complete. a right-click passes the owner's
-- login; a typed name must resolve to a single emote or nothing is blocked.
-- logged in (opt-in) it also blocks/unblocks the same emote on your heatsync
-- account (cmd_account.sync_block). legacy by-name entries are honoured until
-- migrated to a hash or dropped by /hsunblock.
function M.block(channel, name, login)
    local ctx = { channel = channel }
    if not name or name == "" then
        u.sysmsg(ctx, "usage: /hsblock <emote name> — hides that exact emote locally in chatterino")
        return
    end
    local hash, why = blockkey.resolve(name, login)
    if not hash then
        if why == "ambiguous" then
            u.sysmsg(ctx, "'" .. name .. "' is more than one emote here — right-click the one you mean, nothing blocked")
        else
            u.sysmsg(ctx, "don't know which emote '" .. name .. "' is yet — right-click it instead, nothing blocked")
        end
        return
    end
    M.block_hash(channel, name, hash)
end

-- block an already-known exact emote (a merged [K]/[Y] line remembers its hash)
function M.block_hash(channel, name, hash)
    local ctx = { channel = channel }
    if store.block_hash(hash, name) then
        u.sysmsg(ctx, "blocked '" .. name .. "' locally, that exact emote (won't render or tab-complete) · /hsunblock " .. name .. " to undo")
    else
        u.sysmsg(ctx, "that '" .. name .. "' is already blocked")
    end
    require("cmd_account").sync_block(channel, name, hash)
end

function M.unblock(channel, name, login, known_hash)
    local ctx = { channel = channel }
    if not name or name == "" then
        u.sysmsg(ctx, "usage: /hsunblock <emote name> — removes a local block")
        return
    end
    local hash = known_hash or blockkey.resolve(name, login)
    -- by hash when we can name the emote; else any local hash entry carrying this
    -- name; plus a legacy by-name entry (dropped here)
    local was = false
    if hash and store.unblock_hash(hash) then was = true end
    if not hash then
        for h, n in pairs(store.local_hash_set()) do
            if n == name then store.unblock_hash(h); was = true; break end
        end
    end
    if store.unblock(name) then was = true end
    local acct = hash and require("cmd_account").sync_unblock(channel, name, was, hash) or false
    if was then
        u.sysmsg(ctx, "unblocked '" .. name .. "'")
    elseif not acct then
        u.sysmsg(ctx, "'" .. name .. "' wasn't blocked")
    end
end

-- a picker tile from one of the law's candidates, or nil when the tile is not offered here: a room
-- answers a typed word with ONE picture, so another picture under that word is no tile (emote-mark).
-- the tooltip says who sees it if you send the word from this room.
local function tile(c, ctx, recent)
    local e = c.emote
    local says, words = lawctx.tile_words(ctx, e, c.tier)
    if not says.offered then return nil end
    local rec = e.rec
    -- the room's own set says "channel"; any other tile says what its picture really is (a saved copy of a 7tv
    -- emote is 7tv's), and nothing at all when no address or provider says
    local where = c.tier == "room" and "channel" or source.of(rec and rec.url, e.provider)
    local label = where and (e.name .. " · " .. where) or e.name
    if recent then label = label .. " · recent" end
    if words then label = label .. " · " .. words end
    if rec then
        return { name = e.name, url = rec.url, w = rec.w, h = rec.h, hs = true, label = label }
    end
    local url, h = seventv.resolve_render(e.name)
    return { name = e.name, url = url, h = h, hs = false, label = label }
end

local function channel_name(ctx)
    local ok, n = pcall(function() return ctx.channel:get_name() end)
    return ok and type(n) == "string" and n or nil
end

function M.register()
    -- your emote menu: a clickable grid of YOUR inventory, recents-first then
    -- usage-ordered, paginated. `/hsemotes` page 1 · `/hsemotes 2` next page ·
    -- `/hsemotes <query>` filter to matching names. click any emote to insert.
    local HSEMOTES_PER_PAGE = 50
    c2.register_command("/hsemotes", function(ctx)
        local own = inventory.count()
        if own == 0 then
            u.sysmsg(ctx, "no emotes loaded — sign in at heatsync.org once, then /hsrefresh")
            return
        end
        local arg = ctx.words[2]
        local page, query = 1, nil
        if arg and arg ~= "" then
            local p = tonumber(arg)
            if p and p >= 1 and math.floor(p) == p then page = p else query = string.lower(arg) end
        end

        -- the law's picker: your recents, then this room's set, then yours (usage, a-z; the season's
        -- emotes first when holiday emotes are on). a query is the law's offer over the same sets
        local lctx = lawctx.ctx(channel_name(ctx), nil)
        local entries = {}
        local recent_set = {}
        for _, n in ipairs(recents.names()) do recent_set[n] = true end
        if query then
            for _, c in ipairs(law.offer(query, lctx)) do entries[#entries + 1] = c end
            if #entries == 0 then u.sysmsg(ctx, "no emotes matching '" .. arg .. "'"); return end
        else
            local b = law.browse(lctx, lawctx.recent_keys())
            for _, section in ipairs({ b.recent, b.room, b.own }) do
                for _, c in ipairs(section) do entries[#entries + 1] = c end
            end
        end
        -- one tile per picture: the same emote can sit in recents and again in its own section
        local shown, tiles = {}, {}
        for _, c in ipairs(entries) do
            if not shown[c.emote.key] then
                shown[c.emote.key] = true
                local t = tile(c, lctx, recent_set[c.emote.name])
                if t then tiles[#tiles + 1] = t end
            end
        end
        local total = #tiles
        local pages, from, to
        pages, page, from, to = u.paginate(total, page, HSEMOTES_PER_PAGE)
        local items = {}
        for i = from, to do items[#items + 1] = tiles[i] end

        local header
        if query then
            header = "[heatsync] " .. total .. " of your emotes matching '" .. arg .. "' — click to insert:"
        else
            local nav = pages > 1 and (" · page " .. page .. "/" .. pages ..
                " · /hsemotes " .. (page < pages and page + 1 or 1) .. " for more") or ""
            header = "[heatsync] your emotes (" .. own .. ")" .. nav ..
                " · /hsemotes <query> to filter — click to insert:"
        end
        if not picker.render(ctx.channel, header, items) then u.sysmsg(ctx, "emote menu render failed") end
    end)

    -- visual emote picker: searches your emotes + 7tv/bttv/ffz, shows the
    -- matches as clickable images — clicking inserts the name into your input.
    local FIND_CAP = 40
    c2.register_command("/hsfind", function(ctx)
        local q = ctx.words[2]
        if not q or string.len(q) < 2 then
            u.sysmsg(ctx, "usage: /hsfind <query> — searches your emotes + 7tv/bttv/ffz; click an emote to insert it")
            return
        end
        local ch = ctx.channel
        local ql = string.lower(q)
        local cname = channel_name(ctx)
        -- search with the lowercased query — search_all's sanity gate requires
        -- lowercase, and the server matches case-insensitively (returns proper-
        -- case names). passing raw `q` silently returned 0 for any capital.
        seventv.search_all(ql, function(list, _, err)
            -- a catalog request that failed is not an empty catalog: say so,
            -- then still show whatever the local inventory matched
            if err then u.sysmsg(ctx, "catalog search failed: " .. tostring(err)) end
            -- the law's offer: your set and the room's first, then the search answers, ranked
            local lctx = lawctx.ctx(cname, lawctx.catalog(list))
            local items = {}
            for _, c in ipairs(law.offer(ql, lctx)) do
                if #items >= FIND_CAP then break end
                local t = tile(c, lctx, false)
                if t then items[#items + 1] = t end
            end
            if #items == 0 then
                if not err then u.sysmsg(ctx, "no emotes found for '" .. q .. "'") end
                return
            end
            if not picker.render(ch, "[heatsync] " .. #items ..
                " emotes for '" .. q .. "' — click to insert:", items) then
                u.sysmsg(ctx, "picker render failed")
            end
        end)
    end)

    -- browse anyone's heatsync inventory (whois, for emotes) — click-to-insert
    -- grid; see M.inv above for the privacy note.
    c2.register_command("/hsinv", function(ctx)
        M.inv(ctx.channel, ctx.words[2], tonumber(ctx.words[3]))
    end)

    -- local emote block/unblock — see M.block/M.unblock above.
    c2.register_command("/hsblock", function(ctx)
        M.block(ctx.channel, ctx.words[2])
    end)

    c2.register_command("/hsunblock", function(ctx)
        M.unblock(ctx.channel, ctx.words[2])
    end)

    c2.register_command("/hsblocklist", function(ctx)
        blockkey.migrate()
        local names = store.blocklist()
        if #names == 0 then
            u.sysmsg(ctx, "no locally-blocked emotes")
            return
        end
        u.sysmsg(ctx, #names .. " blocked: " .. table.concat(names, " "))
    end)
end

return M
