-- "have I drawn this already?": a bounded memory of signatures, oldest forgotten first. a frame that can
-- arrive twice (a rejoin replays the room, a webhook is retried) is drawn once.
local M = {}

-- returns first(sig) -> true the first time a signature is offered, false while it is remembered
function M.new(max)
    local seen, ring, pos = {}, {}, 0
    return function(sig)
        if seen[sig] then return false end
        pos = pos % max + 1
        local old = ring[pos]
        if old ~= nil then seen[old] = nil end
        ring[pos] = sig
        seen[sig] = true
        return true
    end
end

return M
