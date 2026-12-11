-- tiny json decoder for the vendored vector files (the harness has no other)
local M = {}
local function fail(s, i) error("json: bad input at " .. i .. ": " .. s:sub(i, i + 20), 0) end
local function ws(s, i) return s:find("%S", i) or #s + 1 end
local value
local ESC = { b = "\b", f = "\f", n = "\n", r = "\r", t = "\t", ['"'] = '"', ["\\"] = "\\", ["/"] = "/" }
local function str(s, i)
    local out, j = {}, i + 1
    while true do
        local c = s:sub(j, j)
        if c == "" then fail(s, i) end
        if c == '"' then return table.concat(out), j + 1 end
        if c == "\\" then
            local e = s:sub(j + 1, j + 1)
            if e == "u" then
                local cp = tonumber(s:sub(j + 2, j + 5), 16)
                j = j + 6
                -- a surrogate pair is one astral character: join it, never encode the halves
                if cp >= 0xD800 and cp <= 0xDBFF and s:sub(j, j + 1) == "\\u" then
                    local lo = tonumber(s:sub(j + 2, j + 5), 16)
                    if lo and lo >= 0xDC00 and lo <= 0xDFFF then
                        cp = 0x10000 + (cp - 0xD800) * 0x400 + (lo - 0xDC00)
                        j = j + 6
                    end
                end
                out[#out + 1] = utf8.char(cp)
            else out[#out + 1] = ESC[e] or fail(s, j); j = j + 2 end
        else out[#out + 1] = c; j = j + 1 end
    end
end
function value(s, i)
    i = ws(s, i)
    local c = s:sub(i, i)
    if c == "{" then
        local t = {}
        i = ws(s, i + 1)
        if s:sub(i, i) == "}" then return t, i + 1 end
        while true do
            local k; k, i = str(s, ws(s, i))
            i = ws(s, i); if s:sub(i, i) ~= ":" then fail(s, i) end
            t[k], i = value(s, i + 1)
            i = ws(s, i)
            local d = s:sub(i, i); i = i + 1
            if d == "}" then return t, i elseif d ~= "," then fail(s, i) end
        end
    elseif c == "[" then
        local t = {}
        i = ws(s, i + 1)
        if s:sub(i, i) == "]" then return t, i + 1 end
        while true do
            t[#t + 1], i = value(s, i)
            i = ws(s, i)
            local d = s:sub(i, i); i = i + 1
            if d == "]" then return t, i elseif d ~= "," then fail(s, i) end
        end
    elseif c == '"' then return str(s, i)
    elseif s:sub(i, i + 3) == "true" then return true, i + 4
    elseif s:sub(i, i + 4) == "false" then return false, i + 5
    elseif s:sub(i, i + 3) == "null" then return M.null, i + 4
    else
        local n = s:match("^-?%d+%.?%d*[eE]?[+-]?%d*", i)
        if not n or n == "" then fail(s, i) end
        return tonumber(n), i + #n
    end
end
M.null = setmetatable({}, { __tostring = function() return "null" end })
function M.decode(s) local v, i = value(s, 1); if ws(s, i) <= #s then fail(s, i) end; return v end
return M
