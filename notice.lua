-- what the plugin says when you block or unblock an emote: the words are the contract in
-- the site's shared/emote-notice.vectors.json (vendored whole: test/fixtures/emote-notice.vectors.json).
-- the harness fails if this table and that file ever differ. the plugin only has the
-- block / unblock doors (no add, remove, rename or swap), but carries the whole table
-- so a vector change is one copy, never a hand edit.
local M = {}

M.words = {
    ["add.ok"] = "added {name} to slot {slot}",
    ["add.login"] = "log in to add emotes",
    ["add.dupe"] = "already have an emote named {name}",
    ["add.full"] = "emote slots full — remove some first",
    ["add.busy"] = "moderation busy, try again",
    ["add.failed"] = "couldn't add {name}",
    ["remove.ok"] = "removed {name}",
    ["remove.failed"] = "remove failed: {name}",
    ["manage.login"] = "log in to manage inventory",
    ["rename.ok"] = "renamed to {name}",
    ["rename.failed"] = "rename failed — try again",
    ["swap.ok"] = "{name} swapped to your pick",
    ["swap.kept"] = "{name} is your upload — kept it",
    ["swap.failed"] = "couldn't swap {name} — kept yours",
    ["block.ok"] = "blocked {name}",
    ["block.failed"] = "couldn't block {name} — try again",
    ["unblock.ok"] = "unblocked {name}",
    ["unblock.failed"] = "couldn't unblock {name} — try again",
}

-- op → http status → the line id (0 = no answer at all)
M.answers = {
    add = {
        [200] = "add.ok",
        [401] = "add.login",
        [403] = "add.full",
        [409] = "add.dupe",
        [503] = "add.busy",
        [400] = "add.failed",
        [429] = "add.failed",
        [500] = "add.failed",
        [0] = "add.failed",
    },
    remove = {
        [200] = "remove.ok",
        [404] = "remove.ok",
        [401] = "manage.login",
        [403] = "remove.failed",
        [500] = "remove.failed",
        [0] = "remove.failed",
    },
    rename = {
        [200] = "rename.ok",
        [401] = "manage.login",
        [409] = "add.dupe",
        [400] = "rename.failed",
        [404] = "rename.failed",
        [500] = "rename.failed",
        [0] = "rename.failed",
    },
    swap = {
        [200] = "swap.ok",
        [409] = "swap.kept",
        [401] = "swap.failed",
        [403] = "swap.failed",
        [500] = "swap.failed",
        [0] = "swap.failed",
    },
    block = {
        [200] = "block.ok",
        [401] = "block.failed",
        [500] = "block.failed",
        [0] = "block.failed",
    },
    unblock = {
        [200] = "unblock.ok",
        [404] = "unblock.ok",
        [401] = "unblock.failed",
        [500] = "unblock.failed",
        [0] = "unblock.failed",
    },
}

-- the line for an answer. an answer the table does not list is the op's failed line;
-- a name is the emote's name as typed. nil only for an op this table has no failed line for.
function M.say(op, status, name, slot)
    local by = M.answers[op]
    if not by then return nil end
    local id = by[status or 0] or (M.words[op .. ".failed"] and (op .. ".failed")) or nil
    if not id then return nil end
    local line = M.words[id]
    line = string.gsub(line, "{name}", function() return tostring(name or "") end)
    line = string.gsub(line, "{slot}", function() return tostring(slot or "") end)
    return line
end

return M
