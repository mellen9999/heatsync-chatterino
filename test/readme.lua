-- the readme can't drift from the plugin. run by test/harness.lua after the plugin is loaded.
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

return run
