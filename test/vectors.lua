-- the site's contract vectors, run against the plugin's own code. every file in test/fixtures/*.vectors.json
-- is vendored byte for byte by scripts/sync-vectors.sh and pinned in test/fixtures/vectors.sha256.
--
--   lua5.4 test/vectors.lua           standalone
--   test/harness.lua                  runs it as its last block
--
-- rules this runner keeps:
--   * a case the plugin cannot apply is marked N/A below with the exact reason, and printed. it is never
--     counted as a pass and never skipped silently.
--   * a case kind or a field this runner does not know FAILS. a vector file that grew a rule must not pass
--     by being ignored.
--   * law and mark cases run under several shuffles of every list in their world: an answer that depends
--     on what loaded first fails.
-- (emote-mods and emote-notice are run by the harness itself; they are pinned here with the rest.)
local here = (arg and arg[0] and arg[0]:match("^(.*)[/\\]")) or "."
local PLUGIN = here .. "/.."

local function run(check, plugin, host_os)
    plugin = plugin or PLUGIN
    host_os = host_os or os
    local json = dofile(plugin .. "/test/json.lua")
    local law = require("law")
    local mark = require("mark")
    local ticket = require("ticket")
    local wordmatch = require("wordmatch")

    local function slurp(path)
        local f = io.open(path, "rb")
        if not f then return nil end
        local raw = f:read("a")
        f:close()
        return raw
    end
    local function load(name)
        local raw = slurp(plugin .. "/test/fixtures/" .. name .. ".vectors.json")
        check(raw ~= nil, "vectors: " .. name .. " is vendored")
        return raw and json.decode(raw) or nil, raw
    end

    -- ===== the pin: every vendored file is the file the manifest names, and the site's when reachable =====
    local pinned = {}
    do
        local m = slurp(plugin .. "/test/fixtures/vectors.sha256") or ""
        for sha, file in m:gmatch("(%x+)  ([%w%.%-]+)\n") do pinned[file] = sha end
        local n = 0
        for _ in pairs(pinned) do n = n + 1 end
        check(n == 8, "vectors: the manifest pins all eight files (" .. n .. ")")
        local site_dir
        for _, d in pairs({ host_os.getenv("HS_SITE_DIR"), plugin .. "/../../../heatsync", plugin .. "/../../heatsync", plugin .. "/../heatsync" }) do
            if d and io.open(d .. "/shared/emote-law.vectors.json", "r") then site_dir = d; break end
        end
        local can_hash = pcall(function() local p = io.popen("true"); p:close() end)
        local drift, hashed = 0, 0
        for file, sha in pairs(pinned) do
            local raw = slurp(plugin .. "/test/fixtures/" .. file)
            if raw and can_hash then
                local p = io.popen("sha256sum '" .. plugin .. "/test/fixtures/" .. file .. "'")
                local got = p and p:read("a"):match("^(%x+)")
                if p then p:close() end
                hashed = hashed + 1
                if got ~= sha then drift = drift + 1; print("  vectors: " .. file .. " is not the pinned file (sha256 " .. tostring(got) .. ")") end
            elseif not raw then
                drift = drift + 1
                print("  vectors: " .. file .. " is missing")
            end
            if raw and site_dir then
                local site = slurp(site_dir .. "/shared/" .. file)
                if site ~= raw then drift = drift + 1; print("  vectors: " .. file .. " differs from the site's (run scripts/sync-vectors.sh)") end
            end
        end
        check(drift == 0, "vectors: every vendored file is the pinned file" .. (site_dir and ", and the site's byte for byte" or ""))
        if not can_hash then print("SKIP vectors: no io.popen, sha256 pin NOT checked") end
        if not site_dir then print("SKIP vectors: site shared/ not found (set HS_SITE_DIR) - drift against the site NOT checked") end
    end

    local NA = {} -- label -> count, printed at the end
    local function na(label, name, reason)
        NA[#NA + 1] = { label = label, name = name, reason = reason }
    end

    -- ----- helpers -----
    local NULL = json.null
    local function nul(v) if v == NULL then return nil end return v end
    local function keys_sorted(t)
        local ks = {}
        for k in pairs(t) do ks[#ks + 1] = k end
        table.sort(ks, function(a, b) return tostring(a) < tostring(b) end)
        return ks
    end
    local function show(v)
        if v == nil or v == NULL then return "null" end
        if type(v) == "string" then return string.format("%q", v) end
        if type(v) ~= "table" then return tostring(v) end
        local out = {}
        if #v > 0 then
            for _, x in ipairs(v) do out[#out + 1] = show(x) end
            return "[" .. table.concat(out, ",") .. "]"
        end
        for _, k in ipairs(keys_sorted(v)) do out[#out + 1] = tostring(k) .. ":" .. show(v[k]) end
        return "{" .. table.concat(out, ",") .. "}"
    end
    local function eq(a, b)
        a, b = nul(a), nul(b)
        if type(a) ~= type(b) then return false end
        if type(a) ~= "table" then return a == b end
        for k, v in pairs(a) do if not eq(v, b[k]) then return false end end
        for k in pairs(b) do if a[k] == nil and nul(b[k]) ~= nil then return false end end
        return true
    end
    local function known(obj, allowed, where)
        local ok = {}
        for _, k in ipairs(allowed) do ok[k] = true end
        for k in pairs(obj) do
            if not ok[k] then error(where .. ': field "' .. k .. '" is not one this runner understands', 0) end
        end
    end

    -- seeded shuffle (mulberry32): the law must not care what order a list loaded in
    local function rng(seed)
        local a = seed & 0xFFFFFFFF
        return function()
            a = (a + 0x6D2B79F5) & 0xFFFFFFFF
            local t = a
            t = ((t ~ (t >> 15)) * (t | 1)) & 0xFFFFFFFF
            t = (t ~ ((t + (((t ~ (t >> 7)) * (t | 61)) & 0xFFFFFFFF)) & 0xFFFFFFFF)) & 0xFFFFFFFF
            return ((t ~ (t >> 14)) & 0xFFFFFFFF) / 4294967296
        end
    end
    local function shuffled(list, rand)
        local out = {}
        for i, v in ipairs(list or {}) do out[i] = v end
        for i = #out, 2, -1 do
            local j = math.floor(rand() * i) + 1
            out[i], out[j] = out[j], out[i]
        end
        return out
    end
    local SHUFFLES = { 1, 7, 1337, 90210, 424242 }

    local function build_world(emotes, raw, rand)
        local by_alias, by_key = {}, {}
        for _, alias in ipairs(keys_sorted(emotes)) do
            local r = emotes[alias]
            local e = { key = r.p .. ":" .. r.id, name = r.name, provider = r.p, id = r.id }
            if r.zw then e.zeroWidth = true end
            if r.pop ~= nil then e.pop = r.pop end
            if r.pic ~= nil then e.pic = r.pic end
            if r.hash ~= nil then e.hash = r.hash end
            if r.season ~= nil then e.season = r.season end
            assert(by_key[e.key] == nil, "two aliases for one picture: " .. alias)
            by_alias[alias] = e
            by_key[e.key] = alias
        end
        local function emote(alias) return assert(by_alias[alias], "unknown emote alias: " .. tostring(alias)) end
        local function list(aliases)
            local out = {}
            for _, a in ipairs(shuffled(aliases, rand)) do out[#out + 1] = emote(a) end
            return out
        end
        local rooms, people = {}, {}
        for _, id in ipairs(shuffled(keys_sorted(raw.rooms), rand)) do
            local r = raw.rooms[id]
            local cut = id:find(":", 1, true)
            rooms[id] = law.build_room(id:sub(1, cut - 1), id:sub(cut + 1),
                { owner = list(r.owner), third = list(r.third), native = list(r.native) }, r.loaded ~= false)
        end
        for _, who in ipairs(shuffled(keys_sorted(raw.people), rand)) do
            local p = raw.people[who]
            local native = {}
            for _, plat in ipairs(shuffled(keys_sorted(p.native or {}), rand)) do native[plat] = list(p.native[plat]) end
            people[who] = law.build_own({ inventory = list(p.inventory), personal = list(p.personal), native = native })
        end
        return {
            emote = emote,
            alias = function(e) if not e then return nil end return by_key[e.key] or ("?" .. e.key) end,
            room = function(id)
                id = nul(id)
                if id == nil then return nil end
                return assert(rooms[id], "unknown room: " .. id)
            end,
            person = function(who)
                who = nul(who)
                if who == nil then return nil end
                return assert(people[who], "unknown person: " .. who)
            end,
            globals = law.build_globals(list(raw.globals)),
        }
    end

    local function cp_to_byte(text, cp)
        return utf8.offset(text, cp + 1) - 1
    end

    -- ===== emote law v7 =====
    do
        local file = load("emote-law")
        local KNOWN = {
            read = { "kind", "name", "world", "room", "sender", "text", "tokens", "refs", "fold", "expect" },
            session = { "kind", "name", "world", "who", "steps" },
            offer = { "kind", "name", "world", "room", "who", "typed", "catalog", "emoji", "usage", "pop", "blocked", "suggestOwn", "favorites", "emojiFirst", "emojiOnly", "emojiExact", "season", "variants", "limit", "expect" },
            extend = { "kind", "name", "world", "who", "typed", "cursor", "prev", "next", "limit", "expect" },
            browse = { "kind", "name", "world", "room", "who", "recents", "usage", "blocked", "suggestOwn", "favorites", "season", "variants", "expect" },
        }
        local OFFER_PART = { "room", "catalog", "emoji", "usage", "pop", "blocked", "suggestOwn", "favorites", "emojiFirst", "emojiOnly", "emojiExact", "season", "variants" }
        local SESSION_NA = "chatterino's plugin api has no hook on the line you send (its one event is tab-complete), so the plugin never sees or rewrites an outgoing line: there is no sendLine / editLine to run"

        local function offer_ctx(w, who, part)
            local person = w.person(who)
            assert(person, "an offer needs a person")
            local usage = part.usage or {}
            local blocked = {}
            for _, a in ipairs(part.blocked or {}) do blocked[w.emote(a).key] = true end
            local function emotes(l) if not l then return nil end local o = {} for _, a in ipairs(l) do o[#o + 1] = w.emote(a) end return o end
            return {
                room = w.room(part.room), own = person, globals = w.globals,
                catalog = emotes(part.catalog), emoji = emotes(part.emoji),
                usage = function(name) return usage[name] or 0 end,
                pop = part.pop and function(lower) return part.pop[lower] end or nil,
                blocked = function(key) return blocked[key] == true end,
                suggest_own = part.suggestOwn, favorites = emotes(part.favorites),
                emoji_first = part.emojiFirst, emoji_only = part.emojiOnly, emoji_exact = part.emojiExact, season = part.season,
                variants = part.variants and function(name)
                    local a = part.variants[name]
                    return a and w.emote(a) or nil
                end or nil,
            }
        end
        local function offered(w, list)
            local out = {}
            for _, c in ipairs(list) do
                local o = { emote = w.alias(c.emote), tier = c.tier, match = c.match }
                if c.shadowed then o.shadowed = true end
                out[#out + 1] = o
            end
            return out
        end
        local function refs_in(w, raw)
            if not raw then return nil end
            local out = {}
            for k, v in pairs(raw) do out[k] = v == "gone" and { gone = true } or w.emote(v) end
            return out
        end

        local function run_case(c, seed)
            local raw = assert(file.worlds[c.world], "unknown world: " .. tostring(c.world))
            local w = build_world(file.emotes, raw, rng(seed))
            assert(KNOWN[c.kind], 'case kind "' .. tostring(c.kind) .. '" is not one this runner understands')
            known(c, KNOWN[c.kind], c.name)
            if c.kind == "read" then
                local tokens = {}
                for _, t in ipairs(c.tokens or {}) do
                    tokens[#tokens + 1] = { start = cp_to_byte(c.text, t.cp[1]), stop = cp_to_byte(c.text, t.cp[2]), emote = w.emote(t.emote) }
                end
                local drawn = law.read_line(c.text, tokens, { room = w.room(c.room), refs = refs_in(w, c.refs), sender = w.person(c.sender), globals = w.globals, fold = c.fold == true })
                local out = {}
                for _, d in ipairs(drawn) do out[#out + 1] = { word = d.word, emote = w.alias(d.emote), from = d.from, overlay = d.overlay } end
                return out
            elseif c.kind == "offer" then
                return offered(w, law.offer(c.typed, offer_ctx(w, c.who, c), c.limit))
            elseif c.kind == "extend" then
                known(c.prev, OFFER_PART, c.name .. " prev")
                known(c.next, OFFER_PART, c.name .. " next")
                local prev = law.offer(c.typed, offer_ctx(w, c.who, c.prev))
                return offered(w, law.extend_offer(prev, c.cursor, c.typed, offer_ctx(w, c.who, c.next), c.limit))
            elseif c.kind == "browse" then
                local keys = {}
                for _, a in ipairs(c.recents) do keys[#keys + 1] = w.emote(a).key end
                local b = law.browse(offer_ctx(w, c.who, c), keys)
                local function names(l) local o = {} for _, x in ipairs(l) do o[#o + 1] = w.alias(x.emote) end return o end
                local fav = {}
                for _, x in ipairs(b.favorite) do fav[#fav + 1] = { emote = w.alias(x.emote), tier = x.tier } end
                return { favorite = fav, recent = names(b.recent), room = names(b.room), own = names(b.own), global = names(b.global) }
            end
        end

        check(file.version == law.VERSION, "law vectors: the file is the version this code implements (v" .. tostring(file.version) .. ")")
        local seen_names, dupe = {}, 0
        local kinds = {}
        for _, c in ipairs(file.cases) do
            if seen_names[c.name] then dupe = dupe + 1 end
            seen_names[c.name] = true
            kinds[c.kind] = (kinds[c.kind] or 0) + 1
        end
        check(dupe == 0, "law vectors: every case has its own name")
        local ran, bad = 0, 0
        for _, c in ipairs(file.cases) do
            if c.kind == "session" then
                known(c, KNOWN.session, c.name)
                na("law session", c.name, SESSION_NA)
            else
                ran = ran + 1
                for _, seed in ipairs(SHUFFLES) do
                    local ok, got = pcall(run_case, c, seed)
                    if not ok or not eq(got, c.expect) then
                        bad = bad + 1
                        print("  law vector fails (" .. c.kind .. ", shuffle " .. seed .. "): " .. c.name)
                        print("    want " .. show(c.expect))
                        print("    got  " .. show(got))
                        break
                    end
                end
            end
        end
        check(bad == 0 and ran >= 100, "law vectors: " .. ran .. " read / offer / extend / browse cases hold under " .. #SHUFFLES .. " shuffles each")
        -- an unknown kind or field must fail, not skip
        check(not pcall(run_case, { kind = "rank", name = "x", world = "main" }, 1), "law vectors: an unknown case kind fails")
        check(not pcall(run_case, { kind = "offer", name = "x", world = "main", room = NULL, who = "me", typed = "a", seasn = "christmas", expect = {} }, 1), "law vectors: an unknown field fails")
        check(not pcall(run_case, { kind = "read", name = "x", world = "main", room = NULL, sender = NULL, text = "a", viewer = "me", expect = {} }, 1), "law vectors: an unknown read field fails")
    end

    -- ===== tile marks v2 =====
    do
        local file = load("emote-mark")
        local CASE = { "kind", "name", "world", "room", "legs", "who", "tile", "tier", "fold", "season", "expect" }
        local EXPECT = { "offered", "mark", "kind", "as", "tier" }
        check(file.version == mark.VERSION, "mark vectors: the file is the version this code implements (v" .. tostring(file.version) .. ")")
        local function run_case(c, seed)
            assert(c.kind == "tile", 'case kind "' .. tostring(c.kind) .. '" is not one this runner understands')
            known(c, CASE, c.name)
            known(c.expect, EXPECT, c.name .. " expect")
            local w = build_world(file.emotes, assert(file.worlds[c.world], "unknown world"), rng(seed))
            local own = assert(w.person(c.who), "a tile is read for a person")
            local legs
            if c.legs then legs = {} for _, id in ipairs(c.legs) do legs[#legs + 1] = w.room(id) end end
            local ctx = { room = w.room(c.room), legs = legs, own = own, globals = w.globals, picks = nil, fold = c.fold == true, season = nul(c.season) }
            local got = mark.tile_says(ctx, w.emote(c.tile), c.tier)
            return { offered = got.offered, mark = got.mark, kind = got.kind, as = got.as, tier = got.tier }
        end
        local bad = 0
        for _, c in ipairs(file.cases) do
            for _, seed in ipairs(SHUFFLES) do
                local ok, got = pcall(run_case, c, seed)
                if not ok or not eq(got, c.expect) then
                    bad = bad + 1
                    print("  mark vector fails (shuffle " .. seed .. "): " .. c.name)
                    print("    want " .. show(c.expect))
                    print("    got  " .. show(got))
                    break
                end
            end
        end
        check(bad == 0 and #file.cases >= 40, "mark vectors: " .. #file.cases .. " tile cases hold under " .. #SHUFFLES .. " shuffles each")
        check(not pcall(run_case, { kind = "pin", name = "x", world = "mark" }, 1), "mark vectors: an unknown case kind fails")
        check(mark.audience("7tv", "room").mark == "7" and mark.audience("constructor", "room").mark == "", "mark vectors: a provider named like a table key is an unknown provider")
        check(law.same_picture({ key = "a", hash = "" }, { key = "b", hash = "" }) == false, "mark vectors: an empty hash is no hash")
    end

    -- ===== emote ticket: strip =====
    do
        local file = load("emote-ticket")
        known(file, { "about", "space", "strip", "put" }, "emote-ticket")
        check(ticket.SPACE == file.space, "ticket vectors: the ticket space is the file's")
        local bad = 0
        for _, c in ipairs(file.strip) do
            local text, n = ticket.strip(c.wire)
            if text ~= c.text or n ~= nul(c.ticket) then
                bad = bad + 1
                print("  ticket vector fails: " .. c.name .. " (got ticket " .. tostring(n) .. ")")
            end
        end
        check(bad == 0 and #file.strip >= 10, "ticket vectors: " .. #file.strip .. " strip cases hold")
        for _, c in ipairs(file.put) do
            na("ticket put", c.name, "chatterino's plugin api has no hook on the line you send, so the plugin can't put a ticket on it (only the sender can: nobody can attach pictures to another's line)")
        end
    end

    -- ===== mention match =====
    do
        local file = load("mention-match")
        known(file, { "version", "about", "cases" }, "mention-match")
        check(file.version == 1, "mention vectors: the file is the version this code implements (v1)")
        local bad = 0
        for _, c in ipairs(file.cases) do
            known(c, { "text", "needle", "expected", "note" }, "mention case")
            if wordmatch.matches(c.text, c.needle) ~= c.expected then
                bad = bad + 1
                print("  mention vector fails: " .. tostring(c.note))
            end
        end
        check(bad == 0 and #file.cases >= 40, "mention vectors: " .. #file.cases .. " cases hold")
    end

    -- ===== kick leg =====
    do
        local file = load("kick-leg")
        known(file, { "about", "cases" }, "kick-leg")
        for _, c in ipairs(file.cases) do
            known(c, { "name", "entry", "streamer", "adopt", "want" }, "kick-leg case")
            na("kick leg", c.name, "the plugin never guesses a kick leg from a twitch name: a kick source is typed (/hsmulti kick:<slug>) or linked on the streamer's public profile, and the rule never judges either")
        end
    end

    -- ===== kick refusal: what kick's answer to a refused line means (kickrefusal.lua, used by /hskick's own-login send) =====
    do
        local file = load("kick-refusal")
        known(file, { "unproven", "unproven_note", "about", "cases" }, "kick-refusal")
        local refusal = require("kickrefusal")
        local bad = 0
        for _, c in ipairs(file.cases) do
            known(c, { "raw", "status", "reason", "note" }, "kick-refusal case")
            -- `reason` is what the words say; the status (a 401, 429 or 5xx) answering first is kickrefusal.words's job
            local got = refusal.reason(c.raw)
            if got ~= nul(c.reason) then
                bad = bad + 1
                print("  kick-refusal vector fails: " .. tostring(c.note) .. " (" .. tostring(got) .. " for " .. tostring(c.reason) .. ")")
            end
        end
        check(bad == 0 and #file.cases >= 70, "kick-refusal vectors: " .. #file.cases .. " cases hold")
    end

    -- every n/a is said out loud, grouped by reason
    local counts, order = {}, {}
    for _, n in ipairs(NA) do
        local k = n.label .. "\1" .. n.reason
        if not counts[k] then counts[k] = 0; order[#order + 1] = k end
        counts[k] = counts[k] + 1
    end
    for _, k in ipairs(order) do
        local label, reason = k:match("^(.-)\1(.*)$")
        print("N/A  " .. label .. " x" .. counts[k] .. ": " .. reason)
    end
end

-- standalone: lua5.4 test/vectors.lua
if arg and arg[0] and arg[0]:match("vectors%.lua$") then
    package.path = PLUGIN .. "/?.lua;" .. package.path
    -- kickrefusal.lua reads kick's answer with chatterino's json: read-only here, from the vendored decoder
    package.preload["chatterino.json"] = function()
        local j = dofile(PLUGIN .. "/test/json.lua")
        return { parse = j.decode, stringify = function() error("not used by the vectors", 0) end }
    end
    local failures = 0
    run(function(cond, label)
        if cond then print("PASS " .. label) else failures = failures + 1; print("FAIL " .. label) end
    end, PLUGIN, os)
    print(failures == 0 and "\nALL PASS" or ("\n" .. failures .. " FAILURES"))
    os.exit(failures == 0 and 0 or 1)
end

return run
