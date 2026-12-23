-- the readme can't drift from the plugin. run by test/harness.lua after the plugin is loaded.
--   * the copy sweep: no retired wording (inventory, slots, 5,000, bring your emotes) in the readme,
--     docs/*.md, the /hshelp lines or info.json. an allowlisted hit needs a reason
--   * every /hs… command the readme names is registered
--   * no version-like string or date outside a fenced code block (a readme with a version in it is
--     stale on the next release; the changelog is where versions live)
--   * every relative link points at a file that exists
local function run(check, plugin, _, commands)
    local f = assert(io.open(plugin .. "/README.md", "r"))
    local text = f:read("a")
    f:close()

    -- prose = the readme with fenced code blocks cut out
    local prose, fenced = {}, false
    for line in (text .. "\n"):gmatch("(.-)\n") do
        if line:match("^```") then
            fenced = not fenced
        elseif not fenced then
            prose[#prose + 1] = line
        end
    end
    prose = table.concat(prose, "\n")

    -- commands: /hsname, anywhere in the readme (a bare "/hs<name>" placeholder has no letters, so it is skipped)
    local seen, missing = {}, {}
    for name in text:gmatch("/hs%l+") do
        if not seen[name] then
            seen[name] = true
            if not commands[name] then missing[#missing + 1] = name end
        end
    end
    table.sort(missing)
    check(next(seen) ~= nil, "readme: names at least one /hs command (the scan is alive)")
    check(#missing == 0, "readme: every /hs command it names is registered" ..
        (#missing > 0 and (" — missing: " .. table.concat(missing, " ")) or ""))

    -- volatile facts
    local bad = {}
    for tok in prose:gmatch("%f[%w]v?%d+%.%d+[%w%.]*") do bad[#bad + 1] = tok end
    for tok in prose:gmatch("%f[%w]v%d+%f[%W]") do bad[#bad + 1] = tok end
    for tok in prose:gmatch("%d%d%d%d%-%d%d%-%d%d") do bad[#bad + 1] = tok end
    check(#bad == 0, "readme: no version number or date outside a code block" ..
        (#bad > 0 and (" — found: " .. table.concat(bad, " ")) or ""))

    -- relative links
    local dead = {}
    for target in text:gmatch("%]%(([^)]+)%)") do
        if not target:match("^%a[%w+.-]*:") and not target:match("^#") then
            local path = target:gsub("#.*$", "")
            local h = io.open(plugin .. "/" .. path, "r")
            if h then h:close() else dead[#dead + 1] = target end
        end
    end
    check(#dead == 0, "readme: every relative link points at a file that exists" ..
        (#dead > 0 and (" — dead: " .. table.concat(dead, " ")) or ""))
end

-- ===== copy sweep: retired wording stays out of user-facing text =====
-- the emote copy moved to device-first + "no slots, no count". code identifiers, routes and
-- CHANGELOG history keep their old words and are not scanned.
local BANNED = {
  { "inventor", "inventory" },
  { "%f[%w]slots?%f[%W]", "slot" },
  { "%f[%d]5,?000%f[%D]", "5,000" },
  { "bring your emotes", "bring your emotes" },
}
-- file -> { word = reason }: a listed hit is allowed there. none yet.
local ALLOW = {}

local function scan(where, text, hits)
  local lower = text:lower()
  for _, b in ipairs(BANNED) do
    local a = ALLOW[where]
    if not (a and a[b[2]]) and lower:find(b[1]) then hits[#hits + 1] = where .. " (" .. b[2] .. ")" end
  end
end

local function read(path)
  local h = io.open(path, "r")
  if not h then return nil end
  local s = h:read("a"); h:close(); return s
end

local function copy_sweep(check, plugin, commands)
  local hits = {}
  scan("README.md", read(plugin .. "/README.md") or "", hits)
  scan("info.json", read(plugin .. "/info.json") or "", hits)
  local p = io.popen('ls "' .. plugin .. '"/docs/*.md 2>/dev/null')
  local docs = p and p:read("a") or ""
  if p then p:close() end
  local n = 0
  for path in docs:gmatch("[^\n]+") do
    n = n + 1
    local rel = path:match("docs/[^/]+$") or path
    scan(rel, read(path) or "", hits)
  end
  scan("SECURITY.md", read(plugin .. "/SECURITY.md") or "", hits)
  scan("CONTRIBUTING.md", read(plugin .. "/CONTRIBUTING.md") or "", hits)
  check(n > 0, "copy: finds the docs/*.md files (the scan is alive)")
  local ctx_lines = {}
  local sys = { words = { "/hshelp" }, channel = { add_system_message = function(_, m) ctx_lines[#ctx_lines + 1] = m end, add_message = function() end, get_name = function() return "x" end } }
  commands["/hshelp"](sys)
  scan("/hshelp", table.concat(ctx_lines, "\n"), hits)
  check(#hits == 0, "copy: no retired wording in the readme, docs, info.json or /hshelp" ..
    (#hits > 0 and (" — found: " .. table.concat(hits, " ")) or ""))
end

return function(check, plugin, host, commands)
  run(check, plugin, host, commands)
  copy_sweep(check, plugin, commands)
end
