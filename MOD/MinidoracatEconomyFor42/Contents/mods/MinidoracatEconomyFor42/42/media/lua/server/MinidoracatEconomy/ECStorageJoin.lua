-- The files of one server cut in two: releases before 42.23 support read what was left in the 42.22
-- folder and wrote only to the new one, so there each file holds just the rows added since. This decides
-- whether two such halves belong together, and what each whole file is. It writes nothing; any doubt
-- leaves both folders alone and Economy off. Same rules as companion/src/merge-roots.ts.
require "MinidoracatEconomy/ECCore"
local EC = MinidoracatEconomy
local J = {}
EC.StorageJoin = J

local ROOT = "MinidoracatEconomy/"
local EPOCHS, HEARTBEAT, BINDINGS = ROOT .. "epochs.json", ROOT .. "heartbeat.json", ROOT .. "identity/bindings.json"
local TRIM_KEEP = 30                    -- half of S.EPOCHS_KEEP: what a start leaves of a full epochs.json
local BINDINGS_MAX, ENTITLEMENTS_MAX = 100000, 10000    -- ECIdentity LIMIT, ECEntitlements JOURNAL_MAX_LINES
-- Where the new folder names an account it wrote files for. A player's start in the ledger and an event
-- come along with every one of them, but a server that dies can have written either without the other.
local WHO = {
    { "^events%-%d+%.json$", { "username", "seller", "buyer", "bidder", "previous", "owner", "from", "target", "alias", "into" } },
    { "^audit/%d+%.json$", { "target" } }, { "^recovery/ledger/%d+%.json$", { "l", "o" } },
    { "^entitlements%-journal%.json$", { "acct" } }, { "^wanted%-memos%.json$", { "f" } },
}

local function object(line)
    local row = string.find(line, "^%s*{") and EC.jsonDecode(line)
    if type(row) == "table" then return row end
end

local function int(v, low)
    return type(v) == "number" and v == math.floor(v) and v >= low and v < 1e15
end

local function named(v)
    return type(v) == "string" and #v <= 64 and string.find(v, "%S") ~= nil and not string.find(v, "%c")
end

local function same(a, b)
    if #a ~= #b then return false end
    for i, line in ipairs(a) do if b[i] ~= line then return false end end
    return true
end
J.same = same

-- The rows as one number, by Java's own rule for a list of strings: the same at every start.
function J.hash(lines)
    local list = ArrayList.new()
    for _, line in ipairs(lines) do list:add(line) end
    return list:hashCode()
end

-- Each start once, later than the one before it and numbered one higher. Rows without a number can only
-- lead, and only a file long enough to have been trimmed starts above 1. Returns nil or what is wrong.
local function chainProblem(rows)
    local prev
    for _, h in ipairs(rows) do
        if prev and not (tonumber(h.epoch) > tonumber(prev.epoch)) then return "start " .. h.epoch .. " does not follow " .. prev.epoch end
        if h.n == nil then
            if prev and prev.n then return "start " .. h.epoch .. " has no number" end
        elseif prev and h.n ~= (prev.n or 0) + 1 or not prev and h.n ~= 1 and #rows <= TRIM_KEEP then
            return "start " .. h.epoch .. " has number " .. string.format("%.0f", h.n)
        end
        prev = h
    end
end

-- `old`, `new`: the decoded rows of both epochs.json. Returns the rows of the whole file, the first
-- start that wrote to the new folder, and whether the new file is the whole one already. Whatever wrote to
-- the new folder numbered its starts; only the 42.22 file can have rows from before that.
local function starts(old, new)
    for _, rows in ipairs({ old, new }) do
        for _, h in ipairs(rows) do
            if not tonumber(h.epoch) then return nil, "a start in epochs.json is no number" end
        end
    end
    local known, k = {}, 0
    for _, h in ipairs(old) do known[h.epoch] = true end
    while new[k + 1] and known[new[k + 1].epoch] do k = k + 1 end
    if #old == 0 or not new[k + 1] then return nil, "epochs.json: one of the folders has no start of its own" end
    local whole = {}
    for _, h in ipairs(old) do whole[#whole + 1] = h end
    for i = k + 1, #new do
        if new[i].n == nil then return nil, "epochs.json: start " .. new[i].epoch .. " of the new folder has no number" end
        whole[#whole + 1] = new[i]
    end
    local why = chainProblem(whole)
    if why then return nil, "epochs.json: " .. why end
    local first = tonumber(new[k + 1].epoch)
    if k == 0 then return whole, first, false end
    if k ~= TRIM_KEEP or #old < 2 * TRIM_KEEP then
        return nil, "epochs.json: the new file repeats " .. k .. " rows of the old one"
    end
    for i = 1, k do
        if EC.jsonEncode(new[i]) ~= EC.jsonEncode(old[#old - k + i]) then
            return nil, "epochs.json: the new file does not start with the last rows of the old one"
        end
    end
    return new, first, true
end

-- A start whose row in epochs.json was lost, or one of another copy of this server, is still named by its
-- own files, its first event or the save. What it handed out would be handed out again if it went unnoticed.
local function strayStart(facts, epoch)
    local at = tonumber(epoch)
    return at and at >= facts.oldest and not facts.known[at]
end

-- What `rows` list, for strayStart, and the first start the world's save remembers that they do not.
local function listing(root, rows)
    local facts = { oldest = tonumber(rows[1].epoch), known = {} }
    for _, h in ipairs(rows) do facts.known[tonumber(h.epoch)] = true end
    for _, h in ipairs(type(root.meta) == "table" and type(root.meta.history) == "table" and root.meta.history or {}) do
        if strayStart(facts, h.epoch) then return facts, h.epoch end
    end
    return facts
end
function J.forgotten(root, rows)
    local _, epoch = listing(root, rows)
    return epoch
end

-- heartbeat.json as ECAuction reads it: one row, of this world.
local function beat(lines, realm)
    local row = lines and #lines == 1 and object(lines[1])
    return row and row.realmId == realm and type(row.ts) == "number" and row.ts
end

-- The private login journal is replayed as ECIdentity does. `split`: how many rows are the old half.
local function journalProblem(lines, split, first)
    if #lines > BINDINGS_MAX then return "too many rows" end
    local reserved, disabled, last, began = {}, {}, 0, false
    for i, line in ipairs(lines) do
        local r, bad = object(line), "row " .. i .. " is malformed or of an unknown kind"
        if not r or r.v ~= 1 then return bad end
        if r.k ~= "transfer" then
            if not int(r.at, 1) then return bad end
            if r.at < last then return "row " .. i .. " goes back in time" end
            last = r.at
            if split and i > split and not began then
                if r.at < first then return "the new rows are older than the first start in the new folder" end
                began = true
            end
            local k = r.k
            if k ~= "import" and k ~= "primary" and k ~= "canon" and k ~= "conflict" then
                if not named(r.name) then return bad end
                local decided = named(r.by) and type(r.reason) == "string" and string.find(r.reason, "%S")
                if k == "reserve" then reserved[r.name] = true
                elseif k == "bind" then
                    if r.ticket == nil and r.src ~= "TRANSFER" then
                        if type(r.sid) ~= "string" or #r.sid > 19 or not string.find(r.sid, "^%d+$") or not string.find(r.sid, "[1-9]") then return bad end
                        -- written without seeing the reservation: joined, it would quietly lift it
                        if split and i > split and reserved[r.name] then return "row " .. i .. " binds a reserved name" end
                        reserved[r.name] = nil
                    end
                elseif k == "release" then
                    if not reserved[r.name] or not decided then return bad end
                    reserved[r.name] = nil
                elseif k == "disable" then
                    if not named(r.into) or r.into == r.name or not decided
                        or type(r.mergeId) ~= "string" or not string.find(r.mergeId, "^%d+:[1-9]%d*$") then return bad end
                    local key = r.into .. "/" .. r.mergeId
                    if disabled[r.name] and disabled[r.name] ~= key then return "row " .. i .. " contradicts an earlier decision" end
                    disabled[r.name] = key
                else return bad end
            end
        end
    end
    if split and not began then return "the new half has no row that can be dated" end
end

local function entitlement(r)
    return type(r.realm) == "string" and type(r.src) == "string" and type(r.acct) == "string" and type(r.prod) == "string"
        and (r.k == "act" and type(r.o) == "string" and int(r.at, -1e15) or r.k == "off" and int(r.gen, -1e15))
end

local function memo(r)
    return type(r.o) == "string" and type(r.f) == "string"
        and (r.k == "del" or r.k == "set" and type(r.m) == "string" and type(r.at) == "number")
end

-- Files every start only appends to; anything else both folders hold differently has its own rule below.
local ROWS = { "^events%-%d%d%d%d%d%d%d%d%.json$", "^audit/%d%d%d%d%d%d%.json$", "^market/[^/]+/%d%d%d%d%d%d%.json$",
    "^receipts/[^/]+/%d%d%d%d%d%d%.json$", "^recovery/[^/]+/%d%d%d%d%d%d%.json$" }
function J.appended(name)
    for _, pattern in ipairs(ROWS) do if string.find(name, pattern) then return true end end
    return false
end

-- Both halves of a file of rows: "old rows, then new rows", or nil and why not.
local function joined(name, old, new, facts)
    local seen, check = {}, name == "entitlements-journal.json" and entitlement or name == "wanted-memos.json" and memo
    for part, lines in ipairs({ old, new }) do
        for i, line in ipairs(lines) do
            local where = name .. " row " .. i .. " of the " .. (part == 1 and "old" or "new") .. " folder"
            if line ~= "" or check ~= entitlement then      -- its reader skips a blank row
                local r = object(line)
                if not r or check and not check(r) then return nil, where .. " is damaged" end
                local realm = r.realmId or r.realm
                if part == 2 and realm ~= nil and realm ~= facts.realm then return nil, where .. " belongs to another world" end
                if part == 1 and (tonumber(r.epoch) or 0) >= facts.first then return nil, where .. " is newer than the split" end
                if not check then
                    if part == 2 and seen[line] then return nil, where .. " is in the old folder too" end
                    if part == 1 then seen[line] = true end
                end
            end
        end
    end
    if check == entitlement and #old + #new > ENTITLEMENTS_MAX then return nil, name .. " has too many rows" end
    return "join"
end

-- What becomes of a file both folders hold differently: "join", "old", "new", or nil and why not.
local function decide(name, old, new, facts)
    if ROOT .. name == EPOCHS then return facts.trimmed and "new" or "join" end
    if ROOT .. name == BINDINGS then return "join" end      -- judged before anything else, with the names
    if J.appended(name) or name == "entitlements-journal.json" or name == "wanted-memos.json" then return joined(name, old, new, facts) end
    if ROOT .. name == HEARTBEAT then
        -- the new one was looked at before; an old one that was cut short while it was written says nothing
        if beat(new, facts.realm) >= (beat(old, facts.realm) or 0) then return "new" end
        return nil, name .. " of the new folder is not the later one"
    end
    if name == "catalog.json" or name == "whitelist.json" then
        -- Written without seeing the old file: Economy's own defaults are nobody's settings, unless an
        -- admin has changed them to just that.
        local default = name == "catalog.json" and EC.Shop.defaultLines() or name == "whitelist.json" and EC.Codec.defaultLines()
        local pick = not facts.edited[name] and same(new, default) and "old" or "new"
        facts.notes[#facts.notes + 1] = name .. " of the " .. (pick == "old" and "42.22 folder is used: the new one is Economy's own default" or "new folder stays in use, not the 42.22 one")
        return pick
    end
    if name == "source-caps.json" then
        facts.notes[#facts.notes + 1] = name .. " of the new folder stays in use, not the 42.22 one"
        return "new"
    end
    if name == "identity/merge-plan.json" then return "new" end     -- nothing reads it any more
    return nil, name .. " differs between the folders"
end

-- What the paid slots, the memos and the logins of a server hang on: kept by content, not by size.
local JOURNALS = { [BINDINGS] = true, [ROOT .. "entitlements-journal.json"] = true, [ROOT .. "wanted-memos.json"] = true }
-- And what has to be unchanged when a later start goes on with the joining, although nothing is built from it. A
-- settings file is not among it: the host may change one meanwhile.
local KEPT = { [EPOCHS] = true, [HEARTBEAT] = true }
for path in pairs(JOURNALS) do KEPT[path] = true end

-- disk: read(path) and older(path) give the rows of the new and of the 42.22 file or nil, inNew(path) and
-- inOld(path) say whether it exists (nil: unknown), paths(names) lists every path of both folders (false:
-- all but the account folders). `current(paths, epochs)`: do these files belong to the world being loaded?
-- Returns the files to build, { p = path } from the old folder (w: instead of the new one) and { p, n, g }
-- from its old rows and n new ones of hash g, both with o old rows of hash h where they were read, and
-- { p, k = true, n, g } for new files that stay; then the rows the whole epochs.json has. Or nil and why
-- not (no reason: `current` gave its own).
function J.plan(root, disk, current)
    local halves = {}
    for i, read in ipairs({ disk.older, disk.read }) do
        local lines = read(EPOCHS)
        halves[i] = lines and EC.Server.epochRows(lines)
        if i == 1 and disk.inOld(EPOCHS) == false then
            return nil, "epochs.json is not in the old folder, but other files or folders are; if you emptied it, move all of it to a backup"
        end
        if not halves[i] then return nil, "epochs.json of the " .. (i == 1 and "old" or "new") .. " folder cannot be read whole" end
    end
    local whole, first, trimmed = starts(halves[1], halves[2])
    if not whole then return nil, first end
    if not current({}, whole) then return nil end
    local facts, lost = listing(root, whole)
    if lost then return nil, "epochs.json: this world's save remembers a start neither folder lists: " .. lost end
    facts.first, facts.trimmed, facts.notes, facts.edited = first, trimmed, {}, {}
    facts.realm = type(root.meta) == "table" and root.meta.realmId

    -- Names of every account the new folder can have written for: files are looked up by name only.
    local names, oldLines, newLines = {}, nil, nil
    if disk.inOld(BINDINGS) ~= false then
        oldLines = disk.older(BINDINGS)
        if not oldLines or #oldLines == 0 then return nil, "identity/bindings.json of the old folder cannot be read whole" end
    end
    if disk.inNew(BINDINGS) ~= false then
        newLines = disk.read(BINDINGS)
        if not newLines or #newLines == 0 then return nil, "identity/bindings.json of the new folder cannot be read whole" end
    end
    local journal, split = {}, oldLines and newLines and not same(oldLines, newLines) and #oldLines or nil
    for _, lines in ipairs({ oldLines or {}, (split or not oldLines) and newLines or {} }) do
        for _, line in ipairs(lines) do journal[#journal + 1] = line end
    end
    local why = journalProblem(journal, split, first)
    if why then return nil, "identity/bindings.json: " .. why end
    for _, line in ipairs(journal) do
        local r = object(line)
        if type(r.name) == "string" then names[r.name] = true end
        if type(r.into) == "string" then names[r.into] = true end
    end

    local days, before, paths = {}, {}, nil
    paths, why = disk.paths(false)
    if not paths then return nil, why end
    local listed = paths
    for _, path in ipairs(paths) do
        before[path] = true
        for i, where in ipairs(WHO) do
            if string.find(string.sub(path, #ROOT + 1), where[1]) then
                local there = i > 1 and disk.inNew(path)
                local lines = there == false and {} or disk.read(path)
                if there == nil or not lines then return nil, path .. " cannot be read whole" end
                if i == 1 then days[#days + 1] = path end       -- every row of these is looked at below
                for _, line in ipairs(lines) do
                    local r = object(line) or {}
                    for _, key in ipairs(where[2]) do if type(r[key]) == "string" then names[r[key]] = true end end
                end
            end
        end
    end
    EC.sortSafe(days, function(a, b) return a < b end)
    local routes, targets, here = {}, {}, false
    for _, path in ipairs(days) do
        local there = disk.inNew(path)
        local lines = there == false and {} or disk.read(path)
        if there == nil or not lines then return nil, path .. " cannot be read whole" end
        for i, line in ipairs(lines) do
            local r = object(line)
            if not r then return nil, path .. " row " .. i .. " is damaged" end
            if r.realmId ~= nil then
                if r.realmId ~= facts.realm then return nil, path .. " row " .. i .. " belongs to another world" end
                here = true
            end
            if r.type == "server.started" and strayStart(facts, r.epoch) then
                return nil, path .. " row " .. i .. " is a start that epochs.json does not list: " .. r.epoch
            end
            -- a reload only reads the file again
            if r.field ~= "reload" then
                if r.type == "admin.catalog" then facts.edited["catalog.json"] = true end
                if r.type == "admin.whitelist" then facts.edited["whitelist.json"] = true end
            end
            for _, key in ipairs(WHO[1][2]) do if type(r[key]) == "string" then names[r[key]] = true end end
            for _, posting in ipairs(type(r.postings) == "table" and r.postings or {}) do
                if type(posting) == "table" and type(posting.account) == "string" then names[posting.account] = true end
            end
            if r.type == "identity.merged" then
                -- the same two once more: the first time was lost with a world that was never saved
                local twice = routes[r.alias]
                if not named(r.alias) or not named(r.into) or r.alias == r.into or targets[r.alias] or twice and twice ~= r.into or routes[r.into]
                    or type(r.mergeId) ~= "string" or not string.find(r.mergeId, "^%d+:[1-9]%d*$") then
                    return nil, path .. " row " .. i .. " contradicts another combined account"
                end
                routes[r.alias], targets[r.into] = r.into, true
            end
        end
    end
    if not here then return nil, "no event of the new folder names its world" end
    -- the old folder's world: its heartbeat, else its last event
    local was
    for _, side in ipairs({ { "old", disk.inOld, disk.older }, { "new", disk.inNew, disk.read } }) do
        if side[2](HEARTBEAT) ~= false then
            local lines = side[3](HEARTBEAT)
            if not lines then return nil, "heartbeat.json of the " .. side[1] .. " folder cannot be read whole" end
            local realm = (object(lines[1] or "") or {}).realmId
            if side[1] == "old" then was = realm end
            -- auctions are extended by the time since this; the old one only counts where there is no new one
            if (side[1] == "new" or disk.inNew(HEARTBEAT) ~= true) and not beat(lines, facts.realm) then
                return nil, "heartbeat.json of the " .. side[1] .. " folder is damaged or belongs to another world"
            end
        end
    end
    for d = #days, 1, -1 do
        if was ~= nil then break end
        local lines = {}
        if disk.inOld(days[d]) ~= false then lines = disk.older(days[d]) end
        if not lines then return nil, days[d] .. " of the old folder cannot be read whole" end
        for i = #lines, 1, -1 do
            was = (object(lines[i]) or {}).realmId
            if was ~= nil then break end
        end
    end
    if was ~= facts.realm then return nil, "the old folder does not name this world" end

    paths, why = disk.paths(names)
    if not paths then return nil, why end
    local again = {}
    for _, path in ipairs(paths) do again[path] = true end
    for _, path in ipairs(listed) do if not again[path] then return nil, path .. " was there a moment ago; the folders do not list the same way twice" end end
    local items, joins = {}, {}
    for _, path in ipairs(paths) do
        local name = string.sub(path, #ROOT + 1)
        local inOld, inNew = disk.inOld(path), disk.inNew(path)
        if inOld == nil or inNew == nil or not inOld and not inNew then return nil, path .. " cannot be looked up" end
        for _, where in ipairs(before[path] and {} or WHO) do
            if string.find(name, where[1]) then return nil, path .. " was not there a moment ago; the folders do not list the same way twice" end
        end
        if inNew and string.find(name, "^icons/") then return nil, name .. " is in the new folder; put it aside first" end
        local epoch = tonumber(string.match(name, "^recovery/ledger/(%d+)%.json$") or string.match(name, "^recovery/parts/(%d+)%.json$"))
        epoch = epoch and epoch > 999999 and epoch or nil       -- a shorter one is a month of an account called that
        if inOld and epoch and epoch >= first then return nil, name .. " of the old folder is newer than the split" end
        if strayStart(facts, epoch) then return nil, name .. " is of a start that epochs.json does not list" end
        if inOld and not inNew and string.find(name, "^events%-%d+%.json$") and name >= "events-" .. EC.dayKey(first - 86400000) then
            for _, line in ipairs(disk.older(path) or { "" }) do
                if (tonumber((object(line) or { epoch = first }).epoch) or 0) >= first then return nil, name .. " of the old folder is damaged or newer than the split" end
            end
        end
        local pending, stays = string.find(name, "%.pending%.json$"), nil      -- the rows of a new file nothing is built for
        if inOld and (inNew or pending) then
            local old, new = disk.older(path), {}
            if inNew then new = disk.read(path) end
            if not old or not new then return nil, name .. " cannot be read whole" end
            if pending and #old + #new > 0 then return nil, name .. " holds an unfinished write" end
            if inNew and not same(old, new) then
                local pick
                pick, why = decide(name, old, new, facts)
                if not pick then return nil, why end
                if pick == "old" then items[#items + 1] = { p = path, w = true, o = #old, h = J.hash(old) }
                elseif pick == "join" then joins[#joins + 1] = { p = path, o = #old, h = J.hash(old), n = #new, g = J.hash(new) }
                else stays = new end
            elseif inNew then stays = new
            else items[#items + 1] = { p = path } end
        elseif inOld and name ~= "identity/merge-plan.json" then
            local item = { p = path }
            if JOURNALS[path] then
                local old = disk.older(path)
                if not old then return nil, name .. " cannot be read whole" end
                item.o, item.h = #old, J.hash(old)
            end
            items[#items + 1] = item
        elseif pending and #(disk.read(path) or { "" }) > 0 then
            return nil, name .. " holds an unfinished write"
        elseif inNew and KEPT[path] then
            stays = disk.read(path)
            if not stays then return nil, name .. " cannot be read whole" end
        end
        if stays and KEPT[path] then
            -- the reader of the first empties one of another world
            if name == "entitlements-journal.json" or name == "wanted-memos.json" then
                local fine
                fine, why = joined(name, {}, stays, facts)
                if not fine then return nil, why end
            end
            items[#items + 1] = { p = path, k = true, n = #stays, g = J.hash(stays) }
        end
    end
    for _, item in ipairs(joins) do items[#items + 1] = item end
    for _, note in ipairs(facts.notes) do EC.log("both folders hold settings: " .. note) end
    return items, whole
end

return J
