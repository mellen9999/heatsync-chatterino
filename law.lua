-- the emote law: the one answer to "which emote is this word". a port of the site's
-- shared/emote-law.ts (version 8), proven by its vectors (test/fixtures/emote-law.vectors.json,
-- run by test/vectors.lua). the prose is docs/emote-law.md on the site.
--
--   READ    what a word draws on a line          read_word / read_line
--   OFFER   what tab, `:` and picker search list  offer / extend_offer / browse
--   SEND    what a typed word would ship          send_word (the tile mark reads it; see mark.lua)
--
-- not here: sendLine / editLine (what a send ships: refs, tokens, per-leg wire text). chatterino's
-- plugin api has no hook on the line you send (docs/api-limits.md), so the plugin never sees or
-- rewrites an outgoing line and the `session` vector cases are n/a.
--
-- an emote is its PICTURE (`provider:id`); a name is only a label. an Emote is a table
-- { key, name, provider, id, zeroWidth?, pop?, pic?, hash?, season? } (plugin rows carry url/w/h too).
-- a NameIndex is a plain table name -> Emote. a Room is { platform, channel, loaded, names }.
-- OwnSets is { inventory, personal, native = { platform -> NameIndex } }.
--
-- pure: no c2, no clock, no I/O, no module state. every tie ends in code point order (byte order of
-- utf-8 is code point order), never in table order or the host's locale.
--
-- lowercasing is ascii (lua has no unicode case tables). emote names pass net.is_safe_name, and the
-- case setting does not exist in chatterino, so this only ever narrows a fold, never widens it.
local seasons = require("seasons")

local M = { VERSION = 8 }

local BUCKET_EXACT, BUCKET_PREFIX, BUCKET_BOUNDARY, BUCKET_SUBSTRING, BUCKET_NONE = 0, 1, 2, 3, 4
M.BUCKET_NONE = BUCKET_NONE

-- ----- order -----

-- code point order: utf-8 bytes sort the way code points do. NOT `<` on strings (strcoll: the
-- host may have set a locale) and never a locale compare.
local function cmp_cp(a, b)
    if a == b then return 0 end
    local n = math.min(#a, #b)
    for i = 1, n do
        local x, y = string.byte(a, i), string.byte(b, i)
        if x ~= y then return x < y and -1 or 1 end
    end
    return #a < #b and -1 or 1
end
M.cmp_cp = cmp_cp

-- length in utf-16 units, the way the site counts a name (an astral char is two)
local function units(s)
    local n = utf8.len(s, 1, -1, true)
    if not n then return #s end
    local extra = 0
    for _ in s:gmatch("[\240-\247]") do extra = extra + 1 end
    return n + extra
end

local function b2n(b) return b and 1 or 0 end

local CHANNEL_ORDER = { ffz = 1, ["7tv"] = 2, bttv = 3 }
local GLOBAL_ORDER = { ["7tv"] = 1, bttv = 2, ffz = 3, twitch = 4, hs = 5 }

local function rank_in(order, p)
    return order[p] or 99
end

local function sorted_names(idx)
    local out = {}
    for name in pairs(idx) do out[#out + 1] = name end
    table.sort(out, function(a, b) return cmp_cp(a, b) < 0 end)
    return out
end
M.sorted_names = sorted_names

-- one emote per exact name. two of one name in the same list: the lower id wins, whatever order
-- they arrived in. `order` ranks providers first (channel / global order).
function M.build_index(list, order)
    local out = {}
    if type(list) ~= "table" or #list == 0 then return out end
    local sorted = {}
    for _, e in ipairs(list) do
        if type(e) == "table" and type(e.name) == "string" and e.name ~= "" then sorted[#sorted + 1] = e end
    end
    table.sort(sorted, function(a, b)
        if order then
            local ra, rb = rank_in(order, a.provider), rank_in(order, b.provider)
            if ra ~= rb then return ra < rb end
            if ra == 99 then
                local c = cmp_cp(a.provider or "", b.provider or "")
                if c ~= 0 then return c < 0 end
            end
        end
        local c = cmp_cp(a.name, b.name)
        if c ~= 0 then return c < 0 end
        return cmp_cp(a.id or "", b.id or "") < 0
    end)
    for _, e in ipairs(sorted) do
        if out[e.name] == nil then out[e.name] = e end
    end
    return out
end

-- lists = { owner, third, native } -> Room. the owner's heatsync set first, then ffz / 7tv / bttv,
-- then the platform's own channel emotes; one emote per name
function M.build_room(platform, channel, lists, loaded)
    local names = {}
    local owner = M.build_index(lists.owner)
    local third = M.build_index(lists.third, CHANNEL_ORDER)
    local native = M.build_index(lists.native)
    for _, idx in ipairs({ owner, third, native }) do
        for n, e in pairs(idx) do
            if names[n] == nil then names[n] = e end
        end
    end
    return { platform = platform, channel = channel, loaded = loaded ~= false, names = names }
end

function M.build_globals(list) return M.build_index(list, GLOBAL_ORDER) end

-- lists = { inventory, personal, native = { platform -> list } } -> OwnSets
function M.build_own(lists)
    lists = lists or {}
    local native = {}
    for _, p in ipairs({ "twitch", "kick", "youtube" }) do
        local l = lists.native and lists.native[p]
        if l and #l > 0 then native[p] = M.build_index(l) end
    end
    return { inventory = M.build_index(lists.inventory), personal = M.build_index(lists.personal), native = native }
end

-- one picture: the same `pic` (default key), or the same upload by its hash
local function same_picture(a, b)
    if (a.pic or a.key) == (b.pic or b.key) then return true end
    return a.hash ~= nil and a.hash ~= "" and a.hash == b.hash
end
M.same_picture = same_picture

-- ----- lookup -----

-- lowercase name -> the twin whose spelling sorts first. only consulted after an exact-case miss
-- in every tier. cached per index (weak keys), so a fold costs one pass per set, not per word
local folded = setmetatable({}, { __mode = "k" })
local function fold_index(idx)
    local f = folded[idx]
    if f then return f end
    f = {}
    for _, name in ipairs(sorted_names(idx)) do
        local l = name:lower()
        if f[l] == nil then f[l] = idx[name] end
    end
    folded[idx] = f
    return f
end

local function pick(idx, word, fold)
    if idx == nil then return nil end
    if fold then return fold_index(idx)[word:lower()] end
    return idx[word]
end

-- a ref is an object; anything else in a stored map (an array, a string) is junk and reads as no ref
local function is_ref(r) return type(r) == "table" and #r == 0 end

local function ref_for(refs, word, fold)
    if type(refs) ~= "table" then return nil end
    if not fold then
        local r = refs[word]
        if r ~= nil and is_ref(r) then return r end
        return nil
    end
    local l = word:lower()
    local best
    for k, r in pairs(refs) do
        if type(k) == "string" and k:lower() == l and is_ref(r) and (best == nil or cmp_cp(k, best) < 0) then best = k end
    end
    return best ~= nil and refs[best] or nil
end

-- exact literal, then the overlay reading (strip one trailing 0), then (case setting on) both
-- again folded. chain(word, folded, stripped) -> hit | nil
local function passes(word, fold, chain)
    local base = (#word > 1 and word:sub(-1) == "0") and word:sub(1, -2) or nil
    local rounds = fold and { false, true } or { false }
    for _, f in ipairs(rounds) do
        local a = chain(word, f, false)
        if a then return { hit = a, stripped = false, base = word } end
        if base then
            local b = chain(base, f, true)
            if b then return { hit = b, stripped = true, base = base } end
        end
    end
    return nil
end

-- ----- READ -----

-- ctx = { room, refs, sender, globals, fold }
-- a hit: { emote (nil = a withdrawn pick: draw the word as text), from, overlay }
function M.read_word(word, ctx)
    local r = passes(word, ctx.fold, function(w, f)
        local ref = ref_for(ctx.refs, w, f)
        if ref then
            if ref.gone then return { from = "pick" } end
            return { emote = ref, from = "pick" }
        end
        local sender = ctx.sender
        local e = sender and pick(sender.personal, w, f)
        if e then return { emote = e, from = "personal" } end
        e = ctx.room and pick(ctx.room.names, w, f)
        if e then return { emote = e, from = "room" } end
        e = sender and pick(sender.inventory, w, f)
        if e then return { emote = e, from = "sender" } end
        e = pick(ctx.globals, w, f)
        if e then return { emote = e, from = "global" } end
        return nil
    end)
    if not r then return nil end
    local emote = r.hit.emote
    return { emote = emote, from = r.hit.from, overlay = emote ~= nil and (r.stripped or emote.zeroWidth == true) }
end

-- every emote on a line, in order. a platform token ({start, stop, emote}, 0-based byte offsets,
-- stop exclusive) owns its span: nothing with the same name replaces it and its text is never read
-- again. an overlay only stacks on an emote directly before it; alone it draws inline.
-- -> list of { start, stop, word, emote, from, overlay }
function M.read_line(text, tokens, ctx)
    local out = {}
    local spans = {}
    for _, t in ipairs(tokens or {}) do
        if type(t) == "table" and t.emote and t.start >= 0 and t.stop > t.start and t.stop <= #text then spans[#spans + 1] = t end
    end
    table.sort(spans, function(a, b)
        if a.start ~= b.start then return a.start < b.start end
        return a.stop < b.stop
    end)
    local at, prev_end, prev_emote = 0, -1, false
    local function push(d)
        if d.overlay then
            local gap = text:sub(prev_end + 1, d.start)
            if not (prev_emote and gap:match("^%s*$")) then d.overlay = false end
        end
        out[#out + 1] = d
        prev_end = d.stop
        prev_emote = d.emote ~= nil
    end
    local function words(from, to)
        local seg = text:sub(from + 1, to)
        local pos = 1
        while true do
            local s, e = seg:find("%S+", pos)
            if not s then break end
            local w = seg:sub(s, e)
            local hit = M.read_word(w, ctx)
            local start = from + s - 1
            if hit then
                push({ start = start, stop = start + #w, word = w, emote = hit.emote, from = hit.from, overlay = hit.overlay })
            else
                prev_emote = false
                prev_end = start + #w
            end
            pos = e + 1
        end
    end
    for _, t in ipairs(spans) do
        if t.start >= at then
            words(at, t.start)
            push({ start = t.start, stop = t.stop, word = text:sub(t.start + 1, t.stop), emote = t.emote, from = "token", overlay = false })
            at = t.stop
        end
    end
    words(at, #text)
    return out
end

-- ----- SEND (one word) -----

-- a platform's own emote: only the platform can show it, and only to someone it lets use it
local PLATFORM_PROVIDERS = { twitch = true, kick = true, youtube = true }

-- the platform will mark this one itself (it needs no ref): the tile mark reads this
-- ctx = { room, own, globals, picks, fold }; a hit { emote, from, overlay, key }
function M.send_word(word, ctx)
    local room = ctx.room
    local auto = room ~= nil and room.platform ~= "kick"
    local r = passes(word, ctx.fold, function(w, f, stripped)
        -- a platform marks its emote on the exact word only (never folded) and never on `name0`
        local nat = room and not stripped and ctx.own.native[room.platform] and ctx.own.native[room.platform][w] or nil
        if nat and auto then return { emote = nat, from = "native" } end
        local e = pick(ctx.picks, w, f)
        -- a platform's emote you cannot use is no pick, whatever put it in the draft (a click on someone
        -- else's twitch emote): the platform sends that word as text, and so does your own line
        if e and PLATFORM_PROVIDERS[e.provider] and not (nat and same_picture(e, nat)) then e = nil end
        if e then return { emote = e, from = "pick" } end
        if nat then return { emote = nat, from = "native" } end
        e = pick(ctx.own.personal, w, f)
        if e then return { emote = e, from = "personal" } end
        e = room and pick(room.names, w, f)
        if e then return { emote = e, from = "room" } end
        e = pick(ctx.own.inventory, w, f)
        if e then return { emote = e, from = "own" } end
        e = pick(ctx.globals, w, f)
        if e then return { emote = e, from = "global" } end
        return nil
    end)
    if not r then return nil end
    return { emote = r.hit.emote, from = r.hit.from, overlay = r.stripped or r.hit.emote.zeroWidth == true, key = r.base }
end

-- ----- OFFER -----

local TIER_RANK = { room = 0, own = 1, global = 2, catalog = 3, emoji = 4 }
-- the tiers a hand-typed word can send: an exact name leads the offer only from these
local LOCAL = { room = true, own = true, global = true, catalog = false, emoji = false }

local function is_upper(c) return c ~= nil and c >= "A" and c <= "Z" end
local function is_lower(c) return c ~= nil and c >= "a" and c <= "z" end
local function is_alpha(c) return is_upper(c) or is_lower(c) end

-- how a name matches what was typed (q already lowercase): 0 exact, 1 starts-with, 2 word-start
-- (previous char not a letter, a camel hump, or the match runs to the end), 3 inside, 4 none
local function match_bucket(name, q)
    local n = name:lower()
    if n == q then return BUCKET_EXACT end
    if n:sub(1, #q) == q then return BUCKET_PREFIX end
    local pos = n:find(q, 1, true)
    if not pos then return BUCKET_NONE end
    while pos do
        local prev = pos > 1 and name:sub(pos - 1, pos - 1) or nil
        if not is_alpha(prev) or (is_upper(name:sub(pos, pos)) and is_lower(prev)) or pos + #q - 1 == #n then
            return BUCKET_BOUNDARY
        end
        pos = n:find(q, pos + 1, true)
    end
    return BUCKET_SUBSTRING
end
M.match_bucket = match_bucket

-- a copy of the season in force: by its 7tv tag or by its name
local function seasonal_copy(e, season)
    return season ~= nil and (e.season == season or seasons.is_seasonal(e.name, season))
end
M.seasonal_copy = seasonal_copy

local NOT_PINNED = 1e9

-- ctx fields: room, own, globals, catalog, emoji, usage(name), pop(nameLower), blocked(key),
-- suggest_own (false = off), favorites, emoji_first, emoji_only, emoji_exact, season, variants(name).
-- blocked(key, emote): the second argument is the plugin's (the site's takes the key alone)
local function gather(ctx)
    local seen, names, out, pins, hits = {}, {}, {}, {}, {}
    local favorites = ctx.favorites or {}
    for i, e in ipairs(favorites) do
        if e and e.name and pins[e.key] == nil then pins[e.key] = i - 1 end
    end
    -- the emotes of one source, in whatever order it holds them: the final sort ends in the key, so
    -- no answer may lean on this order (the vectors shuffle every list to prove it)
    local function values(src)
        if type(src) ~= "table" then return {} end
        local l = {}
        if #src > 0 then
            for _, e in ipairs(src) do if type(e) == "table" and e.name then l[#l + 1] = e end end
        else
            for _, e in pairs(src) do if type(e) == "table" and e.name then l[#l + 1] = e end end
        end
        return l
    end
    local function add(src, tier, copy, is_local)
        for _, e in ipairs(values(src)) do
            if not seen[e.key] then
                seen[e.key] = true
                -- a name you can reach here is held even when its emote is blocked: blocking hides,
                -- it never lets a search look-alike in
                if is_local then names[e.name] = true end
                if not (ctx.blocked and ctx.blocked(e.key, e)) then
                    local alt = seasonal_copy(e, ctx.season)
                    out[#out + 1] = {
                        emote = e, tier = tier, match = BUCKET_NONE, copy = copy, use = 0, pop = 0,
                        pin = pins[e.key] or -1, hit = is_local or hits[e.name] == true,
                        sea = alt and 0 or 1, twin = false, alt = alt, rank = TIER_RANK[tier], variant = false,
                    }
                end
            end
        end
    end
    -- copy order = send order, so the copy a hand-typed word would ship is the one a name keeps first
    local room = ctx.room
    add(room and ctx.own.native[room.platform] or nil, "own", 0, true)
    add(ctx.own.personal, "own", 1, true)
    add(room and room.names or nil, "room", 2, true)
    if ctx.suggest_own ~= false then add(ctx.own.inventory, "own", 3, true)
    -- not suggested is not gone: typing the name still sends yours, so no search look-alike may take it
    else for _, e in pairs(ctx.own.inventory) do if e.name then names[e.name] = true end end end
    add(ctx.globals, "global", 4, true)
    -- one catalog copy per name (the most carried); a name already held locally keeps its local copy
    local best = {}
    for _, e in ipairs(ctx.catalog or {}) do
        if e and e.name and not names[e.name] and not (ctx.blocked and ctx.blocked(e.key, e)) then
            hits[e.name] = true
            local p = best[e.name]
            if not p or (e.pop or 0) > (p.pop or 0) or ((e.pop or 0) == (p.pop or 0) and cmp_cp(e.id, p.id) < 0) then best[e.name] = e end
        end
    end
    -- a favorite nothing here holds is offered like a search answer, and is the copy its name gets
    -- (the first pinned, when two share a name). a name held here keeps its own: no look-alike
    local pinned_name = {}
    for _, e in ipairs(favorites) do
        if e and e.name and not seen[e.key] and not names[e.name] and not pinned_name[e.name]
            and not (ctx.blocked and ctx.blocked(e.key, e)) then
            pinned_name[e.name] = true
            best[e.name] = e
        end
    end
    add(best, "catalog", 5, false)
    -- the season's picture of a name sits beside the name's other copies, never in place of one: a
    -- name already showing that picture (the room's own 7tv copy) needs none
    if ctx.season and ctx.variants then
        local by_name, order = {}, {}
        for _, c in ipairs(out) do
            local l = by_name[c.emote.name]
            if l then l[#l + 1] = c else by_name[c.emote.name] = { c }; order[#order + 1] = c.emote.name end
        end
        for _, name in ipairs(order) do
            local copies = by_name[name]
            local v = ctx.variants(name)
            local same = false
            if v and v.name == name and not seen[v.key] and not (ctx.blocked and ctx.blocked(v.key, v)) then
                for _, c in ipairs(copies) do if same_picture(c.emote, v) then same = true; break end end
                if not same then
                    seen[v.key] = true
                    local rk = 99
                    for _, c in ipairs(copies) do rk = math.min(rk, c.rank) end
                    out[#out + 1] = {
                        emote = v, tier = "catalog", match = BUCKET_NONE, copy = 5, use = 0, pop = 0, pin = -1,
                        hit = false, sea = 0, twin = false, alt = true, rank = rk, variant = true,
                    }
                end
            end
        end
    end
    add(ctx.emoji, "emoji", 6, false)
    return out
end

local function cand_out(c)
    if c.shadowed then return { emote = c.emote, tier = c.tier, match = c.match, shadowed = true } end
    return { emote = c.emote, tier = c.tier, match = c.match }
end

-- tab, the `:` list and picker search: one ranked list.
--   the season's twin of the typed word (pepeXmas for pepe), when ctx.season is set
--   the exact name, held here: what typing it sends
--   your favorites, in your order, then names you use: only when the name starts with what you typed
--   the room, yours, globals, not loaded yet, emoji
-- inside a tier: starts-with, word-start, inside; then the season's emotes; then ones you use, more
-- carried, shorter, a-z. copies of one name sit in send order wherever they land; copies that show
-- one picture are one candidate.
-- -> list of { emote, tier, match, shadowed? }, exact (count of exact-name slots), room (count of
-- exact + names-you-use + room slots: where a client may set non-emotes such as the room's people)
function M.offer_seams(typed, ctx, limit)
    local q = typed:lower()
    if q == "" then return { list = {}, exact = 0, room = 0 } end
    local pool = {}
    for _, c in ipairs(gather(ctx)) do
        c.match = match_bucket(c.emote.name, q)
        -- the season's twin of the typed word: pepeXmas for pepe, or the season's own copy of that
        -- very name (a fetched KEKW in a santa hat)
        c.twin = ctx.season ~= nil and c.tier ~= "emoji" and c.match ~= BUCKET_NONE
            and (seasons.is_season_twin(c.emote.name, typed, ctx.season) or (c.alt and c.emote.name:lower() == q))
        -- a search may answer by tag, so its copy needs no name match; a favorite no search asked for does
        if not (c.match == BUCKET_NONE and not (c.tier == "catalog" and c.hit)) then
            c.use = math.max(0, ctx.usage and ctx.usage(c.emote.name) or 0)
            local pp = ctx.pop and ctx.pop(c.emote.name:lower())
            if pp == nil then pp = c.emote.pop or 0 end
            c.pop = math.max(0, math.floor(pp))
            pool[#pool + 1] = c
        end
    end
    local best_copy = {}
    for _, c in ipairs(pool) do
        best_copy[c.emote.name] = math.min(best_copy[c.emote.name] or 99, c.copy)
    end
    -- the exact name leads only where typing it sends it: a copy held here. a search answer or an
    -- emoji of that exact name leads its own tier unless the `:` list asks for the exact emoji
    local function group(c)
        if c.twin then return 0 end
        if c.match == BUCKET_EXACT and (LOCAL[c.tier] or (ctx.emoji_exact and c.tier == "emoji")) then return 0 end
        if c.match == BUCKET_NONE then return 9 end
        if (c.use > 0 or c.pin >= 0) and c.match <= BUCKET_PREFIX then return 1 end
        return 2 + c.rank
    end
    for _, c in ipairs(pool) do c.group = group(c) end
    local function tail(a, b)
        local x = units(a.emote.name) - units(b.emote.name)
        if x ~= 0 then return x end
        x = cmp_cp(a.emote.name, b.emote.name)
        if x ~= 0 then return x end
        x = b2n(not a.variant) - b2n(not b.variant)
        if x ~= 0 then return x end
        x = a.copy - b.copy
        if x ~= 0 then return x end
        return cmp_cp(a.emote.key, b.emote.key)
    end
    local function compare(a, b)
        local ga, gb = a.group, b.group
        if ga ~= gb then return ga - gb end
        local x
        if ga == 0 then
            x = b2n(not a.twin) - b2n(not b.twin)
            if x ~= 0 then return x end
            if a.twin then
                x = b2n(not LOCAL[a.tier]) - b2n(not LOCAL[b.tier])
                if x ~= 0 then return x end
            end
            x = b2n(a.emote.name ~= typed) - b2n(b.emote.name ~= typed)
            if x ~= 0 then return x end
            x = best_copy[a.emote.name] - best_copy[b.emote.name]
            if x ~= 0 then return x end
            x = cmp_cp(a.emote.name, b.emote.name)
            if x ~= 0 then return x end
            x = a.copy - b.copy
            if x ~= 0 then return x end
            return cmp_cp(a.emote.key, b.emote.key)
        end
        if ga == 1 then
            x = (a.pin < 0 and NOT_PINNED or a.pin) - (b.pin < 0 and NOT_PINNED or b.pin)
            if x ~= 0 then return x end
            x = b.use - a.use
            if x ~= 0 then return x end
            x = a.rank - b.rank
            if x ~= 0 then return x end
            x = b.pop - a.pop
            if x ~= 0 then return x end
            return tail(a, b)
        end
        if ga == 9 then
            x = b.pop - a.pop
            if x ~= 0 then return x end
            return tail(a, b)
        end
        -- the spelling typed leads its case twin in every tier, the way it does as the exact name
        x = a.match - b.match
        if x ~= 0 then return x end
        x = a.sea - b.sea
        if x ~= 0 then return x end
        x = b2n(a.emote.name ~= typed) - b2n(b.emote.name ~= typed)
        if x ~= 0 then return x end
        x = b.use - a.use
        if x ~= 0 then return x end
        x = b.pop - a.pop
        if x ~= 0 then return x end
        return tail(a, b)
    end
    table.sort(pool, function(a, b) return compare(a, b) < 0 end)
    -- counted by slot, before copies trade places inside the slots their name earned
    local exact, room = 0, 0
    for _, c in ipairs(pool) do
        if c.group == 0 then exact = exact + 1 end
        if c.group <= 2 then room = room + 1 end
    end
    -- copies of one name keep the slots they earned, but stand in send order within them
    local slots, slot_order = {}, {}
    for i, c in ipairs(pool) do
        local l = slots[c.emote.name]
        if l then l[#l + 1] = i else slots[c.emote.name] = { i }; slot_order[#slot_order + 1] = c.emote.name end
    end
    -- one name, one picture, one candidate: a copy that shows the picture an earlier copy of its name
    -- does is no second offer. the copy that stays is the one a typed word ships, in the first slot
    -- its name earned
    local drop = {}
    for _, name in ipairs(slot_order) do
        local idx = slots[name]
        if #idx >= 2 then
            -- the season's copies of a name keep the slots they earned: they lead the plain copies
            local free, copies = {}, {}
            for _, i in ipairs(idx) do
                if not pool[i].alt then free[#free + 1] = i; copies[#copies + 1] = pool[i] end
            end
            table.sort(copies, function(a, b)
                if a.copy ~= b.copy then return a.copy < b.copy end
                return cmp_cp(a.emote.key, b.emote.key) < 0
            end)
            local native = copies[1] ~= nil and copies[1].copy == 0 and not (ctx.room and ctx.room.platform == "kick")
            for n, i in ipairs(free) do
                pool[i] = copies[n]
                if native and n > 1 then pool[i].shadowed = true end
            end
            for n, i in ipairs(idx) do
                for m = 1, n - 1 do
                    if same_picture(pool[idx[m]].emote, pool[i].emote) then drop[i] = true; break end
                end
            end
        end
    end
    if next(drop) then
        -- the groups end where their slots do: a slot taken out shortens whatever it stood in
        local fewer_exact, fewer_room = 0, 0
        for i in pairs(drop) do
            if i <= exact then fewer_exact = fewer_exact + 1 end
            if i <= room then fewer_room = fewer_room + 1 end
        end
        exact, room = exact - fewer_exact, room - fewer_room
        local kept = {}
        for i, c in ipairs(pool) do if not drop[i] then kept[#kept + 1] = c end end
        pool = kept
    end
    -- "emoji first" (the `:` list only): every emoji leads, then the emotes, each part in the order above.
    -- "emoji only" is the same list with no emotes after the emoji
    if ctx.emoji_first or ctx.emoji_only then
        local emoji, rest = {}, {}
        for _, c in ipairs(pool) do
            if c.tier == "emoji" then emoji[#emoji + 1] = c elseif not ctx.emoji_only then rest[#rest + 1] = c end
        end
        pool = {}
        for _, c in ipairs(emoji) do pool[#pool + 1] = c end
        for _, c in ipairs(rest) do pool[#pool + 1] = c end
        exact, room = #emoji, #emoji
        for _, c in ipairs(rest) do
            local g = group(c)
            if g == 0 then exact = exact + 1 end
            if g <= 2 then room = room + 1 end
        end
    end
    local list = {}
    local cap = (limit and limit > 0) and math.min(limit, #pool) or #pool
    for i = 1, cap do list[i] = cand_out(pool[i]) end
    return { list = list, exact = math.min(exact, #list), room = math.min(room, #list) }
end

function M.offer(typed, ctx, limit) return M.offer_seams(typed, ctx, limit).list end

-- something arrived mid-cycle (a room set, a catalog answer): everything up to the cursor stays where
-- it is; the rest is the fresh ranking minus it. cursor -1 = nothing chosen yet
function M.extend_offer(prev, cursor, typed, ctx, limit)
    local head, have, passed = {}, {}, {}
    for i = 1, math.max(0, cursor + 1) do
        local c = prev[i]
        if not c then break end
        head[#head + 1] = c
        have[c.emote.key] = true
        local l = passed[c.emote.name]
        if l then l[#l + 1] = c.emote else passed[c.emote.name] = { c.emote } end
    end
    local out = {}
    for _, c in ipairs(head) do out[#out + 1] = c end
    for _, c in ipairs(M.offer(typed, ctx)) do
        local dup = false
        for _, e in ipairs(passed[c.emote.name] or {}) do if same_picture(e, c.emote) then dup = true; break end end
        if not have[c.emote.key] and not dup then out[#out + 1] = c end
    end
    if limit and limit > 0 and #out > limit then
        local cut = {}
        for i = 1, limit do cut[i] = out[i] end
        return cut
    end
    return out
end

-- the picker with nothing typed. recents are pictures, not names: one you can no longer reach here
-- is simply absent. a favorite is never absent: one nothing here holds is a `catalog` copy. a
-- blocked one is hidden. -> { favorite, recent, room, own, global } of { emote, tier, match }
function M.browse(ctx, recents)
    local sub = {}
    for k, v in pairs(ctx) do sub[k] = v end
    sub.catalog, sub.emoji, sub.favorites = nil, nil, nil
    local all = gather(sub)
    local by_key = {}
    for _, c in ipairs(all) do by_key[c.emote.key] = c end
    local function order(a, b)
        local x = a.sea - b.sea
        if x ~= 0 then return x end
        local ua = ctx.usage and ctx.usage(a.emote.name) or 0
        local ub = ctx.usage and ctx.usage(b.emote.name) or 0
        x = ub - ua
        if x ~= 0 then return x end
        x = cmp_cp(a.emote.name:lower(), b.emote.name:lower())
        if x ~= 0 then return x end
        x = cmp_cp(a.emote.name, b.emote.name)
        if x ~= 0 then return x end
        return cmp_cp(a.emote.key, b.emote.key)
    end
    local function plain(c) return { emote = c.emote, tier = c.tier, match = BUCKET_NONE } end
    local function of(t)
        local l = {}
        for _, c in ipairs(all) do if c.tier == t then l[#l + 1] = c end end
        table.sort(l, function(a, b) return order(a, b) < 0 end)
        local out = {}
        for i, c in ipairs(l) do out[i] = plain(c) end
        return out
    end
    local room, own, global = of("room"), of("own"), of("global")
    -- the season's picture of a name (the only catalog copies in here) stands right before the first
    -- plain copy of its name
    local vs = {}
    for _, c in ipairs(all) do if c.tier == "catalog" then vs[#vs + 1] = c end end
    table.sort(vs, function(a, b) return order(a, b) < 0 end)
    for _, v in ipairs(vs) do
        for _, section in ipairs({ room, own, global }) do
            local at
            for i, c in ipairs(section) do if c.emote.name == v.emote.name then at = i; break end end
            if at then table.insert(section, at, plain(v)); break end
        end
    end
    local seen, recent = {}, {}
    for _, k in ipairs(recents or {}) do
        local c = by_key[k]
        if c and not seen[k] then seen[k] = true; recent[#recent + 1] = plain(c) end
    end
    local favorite, pinned = {}, {}
    for _, e in ipairs(ctx.favorites or {}) do
        if e and e.name and not pinned[e.key] and not (ctx.blocked and ctx.blocked(e.key, e)) then
            pinned[e.key] = true
            local c = by_key[e.key]
            favorite[#favorite + 1] = c and plain(c) or { emote = e, tier = "catalog", match = BUCKET_NONE }
        end
    end
    return { favorite = favorite, recent = recent, room = room, own = own, global = global }
end

return M
