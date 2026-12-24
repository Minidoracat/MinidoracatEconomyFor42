-- Where Economy's files live. 42.23 reads a missing file from the 42.22 tree but writes only to the
-- new one, so a history left behind would be cut in two at its first append. The first start on 42.23
-- therefore copies the old tree over (F.migrate). Where an earlier release has already cut it in two, the
-- same start joins the halves, if ECStorageJoin finds that they belong together.
require "MinidoracatEconomy/ECCore"
require "MinidoracatEconomy/ECStorageJoin"
local EC = MinidoracatEconomy
local F = {}
EC.Storage = F

-- The 42.22 tree stays where it is and is never written or deleted. Economy only starts on a complete
-- copy: DONE is written last, and the engine then finds the new copy of each name first.
local OLD, NEW = "/Lua/", "/mod_storage/minidoracateconomyfor42/"
local NAME = "MinidoracatEconomy"
local EPOCHS = NAME .. "/epochs.json"
local PLAN = NAME .. "/migration-plan.json"     -- every path about to be copied; gone once DONE stands
local DONE = NAME .. "/migration.json"          -- {"v":1,"state":"done","at":ms,"files":n,"bytes":n,"history":bool}
local LATE = NAME .. "/migration-late.json"     -- the one file F.adopt is copying right now
-- Joining two halves: the new half of each file is set aside first, then JOIN names every file to build.
-- Until JOIN ends with "end" nothing else has changed; from then on both halves of each file exist apart
-- from the file itself, so an interrupted start can build all of them again.
local CAPS = NAME .. "/source-caps.json"
-- Files looked up by name as well: a folder that cannot be listed answers like an empty one.
local FIXED = { EPOCHS, NAME .. "/heartbeat.json", NAME .. "/identity/bindings.json", NAME .. "/entitlements-journal.json",
    NAME .. "/wanted-memos.json", NAME .. "/catalog.json", NAME .. "/whitelist.json", NAME .. "/buyback-seed.txt", CAPS }
local FRAMEWORK = "/mod_storage/minidoracatuifor42/"
-- {v=1,realm=,rows=the whole epochs.json,old=trace()}, then rows of {p=path, o=rows and h=hash of the old file or
-- b=its bytes}, with {i=half,s=its bytes,n=its rows,g=their hash} where two are joined, or {p=path,k=true,n=,g=} for
-- a file of the new folder that stays; then "end"
local JOIN = NAME .. "/migration-merge.json"
local HALVES = NAME .. "/migration-merge"
local MANY = 1000000
local mark                              -- none / copying / joining / done / bad, read once per process
local moved = false                     -- it said "done" and nothing spoke against it
local history = false                   -- and that a world with Economy's records in its save took part
local alone = false                     -- the old folder is there but holds nothing of Economy's
local stuck = false                     -- LATE could not be cleared: see F.adopt
local lateFailed = {}                   -- path -> ms of its last late copy that failed; its next one waits a while

local function at(root, path)
    local base = getMyDocumentFolder()
    if type(base) ~= "string" or base == "" then return nil end
    local ok, there = pcall(fileExists, base .. root .. path)
    if ok then return there end
end

-- The same, asked twice: the engine answers "not there" for whatever it fails to look up, too. nil: no telling.
local function sure(root, path)
    local there = at(root, path)
    if at(root, path) == there then return there end
end

-- One of the notes above. "Not there" lets things be deleted or built on, so opening it has to fail as well.
local function noted(path)
    local there = sure(NEW, path)
    if there == false and sure(OLD, path) == false then
        local ok, reader = pcall(getFileReader, path, false)
        if ok and not reader then return false end
        if reader then pcall(function() reader:close() end) end
        return nil
    end
    return there
end

local function drop(path)
    if sure(NEW, path) == false then return true end
    pcall(function() getModStorage():delete(path) end)
    return sure(NEW, path) == false
end

-- true, and "unknown" when the disk does not say
local function paused()
    local ok, there = pcall(function() return fileExists(getMyDocumentFolder() .. "/MinidoracatEconomy.switch") end)
    return not ok or there ~= false, ok and there == true and "switch" or "unknown"
end

-- The engine hides an old file behind its new half. The UI framework's reader works in that mod's own
-- folder: a name it does not have there is read from the 42.22 tree. nil: missing, or not read whole.
local function older(path)
    if at(OLD, path) ~= true or at(FRAMEWORK, NAME) ~= false then return nil end
    local ok, rows = pcall(function()
        local Files = require "MinidoracatUI/IniFiles"
        local lines = Files.read(path)
        return lines ~= Files.MISSING and lines or nil
    end)
    if ok and type(rows) == "table" then return rows end
end

-- A late copy that was cut short is taken back: all it holds is the beginning of the old file. One that
-- was finished stays, with whatever was added since. Anything else is not for a start to decide.
local function undoLate()
    local there = noted(LATE)
    if not there then return there == false end
    local note = F.read(LATE, 2)
    if not note then return false end
    -- without its "end" the note itself was cut short, before the copy began
    local path = note[2] == "end" and note[1]
    local copied = path and sure(NEW, path)
    if copied then
        local got, was, n = F.read(path, MANY), older(path), 0
        if not got or not was then return false end
        while n < #got and got[n + 1] == was[n + 1] do n = n + 1 end
        local cut = n == #got - 1 and n < #was and string.sub(was[n + 1], 1, #got[n + 1]) == got[n + 1]
        if n == #got or cut then
            if not drop(path) then return false end
        elseif n < #was then return false end
    elseif copied == nil then return false end
    return drop(LATE)
end

-- Listed twice: the engine leaves out a folder it fails to list, and says nothing.
local function filesIn(dir, out)
    local first, again = getModStorage():list(dir), getModStorage():list(dir)
    local seen, n = {}, first:size()
    for i = 0, n - 1 do seen[first:get(i)] = true; out[#out + 1] = dir .. "/" .. first:get(i) end
    if again:size() ~= n then error(dir .. " does not list the same way twice") end
    for i = 0, n - 1 do if not seen[again:get(i)] then error(dir .. " does not list the same way twice") end end
    return out
end

-- The list of halves, then the halves. `done`: DONE stands, so every file is built and nobody needs them;
-- before that a list with its "end" and its halves are all there is of some files, and stay (false).
-- Anything else in that folder is not ours. Halves without a list are only in a new try's way.
local function clean(done)
    local there = noted(JOIN)
    if there and not done then
        local rows = F.read(JOIN, MANY)
        if not rows or rows[#rows] == "end" then return false end
    end
    if there == nil or not drop(JOIN) then return false end
    for _, path in ipairs(filesIn(HALVES, {})) do
        if string.find(path, "/half%-%d+%.json$") and sure(NEW, path) ~= false and not drop(path) and not done then return false end
    end
    pcall(function() getModStorage():delete(HALVES) end)        -- the empty folder is in nobody's way
    return true
end

-- nil: the disk does not say
local function marker()
    local done = sure(NEW, DONE)
    if done then
        local rows = F.read(DONE, 1)
        local row = rows and rows[1] and EC.jsonDecode(rows[1])
        -- The plan must go before Economy runs: beside a lost DONE it would have the copy made again.
        if type(row) == "table" and row.v == 1 and row.state == "done" and drop(PLAN) and undoLate() and clean(true) then
            history = row.history == true
            return "done"
        end
    end
    local plan = noted(PLAN)
    if plan then return "copying" end           -- Economy never ran here, whatever DONE looks like
    local join = noted(JOIN)
    if done == nil or plan == nil or join == nil then return nil end
    if join then
        local rows = F.read(JOIN, MANY)
        if not rows then return "bad" end
        if rows[#rows] == "end" then return "joining" end       -- else it was cut short: as if never written
    end
    return done and "bad" or "none"
end

-- An old companion keeps writing orders to the 42.22 tree and never reads the new one.
local TRACES = { NAME .. "/durable.json", NAME .. "/identity/whitelist.json", NAME .. "/companion-state" }
local function companion(root)
    for _, trace in ipairs(TRACES) do
        if at(root, trace) ~= false then return true end
    end
    for _, path in ipairs(filesIn(NAME .. "/inbox", {})) do
        -- in the new folder Economy itself keeps one file there to see whether it can list it
        if at(root, path) ~= false and (root == OLD or path ~= NAME .. "/inbox/ec-listing.txt") then return true end
    end
    return false
end

-- An old folder without one record or setting: emptied by hand, or only a client's icon cache.
local function hollow()
    for _, name in ipairs({ "/epochs.json", "/receipts", "/market", "/recovery", "/audit", "/identity", "/icons" }) do
        if sure(OLD, NAME .. name) ~= false then return false end
    end
    for _, path in ipairs(filesIn(NAME, {})) do if sure(OLD, path) ~= false then return false end end
    return true
end

-- Nor has anything of Economy's or the companion's come into it since; asked at every look.
local function stillHollow()
    for _, path in ipairs(TRACES) do if at(OLD, path) ~= false then return false end end
    return at(OLD, EPOCHS) == false and at(OLD, NAME .. "/inbox") == false
end

-- "ready", "old" (the 42.22 tree is to be carried over), "both" (each tree holds records: F.migrate may
-- run for either, "both" remains when the halves cannot be joined safely) or why Economy stays off
-- (the reasons are the keys of OFF_HELP in ECServer and of the client's IGUI_..._Off_* texts).
function F.state()
    local base = getMyDocumentFolder()
    if stuck or type(base) ~= "string" or base == "" then return "unknown" end
    local stop, why = paused()
    if stop then return why end
    local old = at(OLD, NAME)
    -- until the records are known to be in the new folder, "there is no old one" lets Economy write there
    if old == nil or old == false and not moved and at(OLD, NAME) ~= false then return "unknown" end
    if moved then
        local there = at(NEW, DONE) or sure(NEW, DONE)
        if there == false then EC.log("migration.json is gone from the new folder") end
        return there and "ready" or there == nil and "unknown" or "files"
    end
    if alone and stillHollow() then return "ready" end
    mark = mark or marker()
    if not mark then return "unknown" end
    if mark == "bad" then
        EC.log("migration.json is damaged or cannot be cleaned up after")
        return "files"
    end
    -- An unfinished copy is only ever finished from its source.
    if old == false and (mark == "copying" or mark == "joining") then return "unfinished" end
    if old == true and companion(OLD) then return "companion" end
    if mark == "done" then moved = true; return "ready" end
    if old == false then return "ready" end
    local both = mark == "none" and sure(NEW, EPOCHS)
    if both == nil then return "unknown" end
    if both and hollow() then alone = true; return "ready" end
    if companion(NEW) then return "companion" end
    return both and "both" or "old"
end

function F.ready()
    return F.state() == "ready"
end

-- May files be written? What has begun when the pause marker goes up is finished (S.nextWork), but only in
-- this start's own folder: its owner may have put another one there, or none.
function F.writable()
    local state = F.state()
    return state == "ready" or state == "switch" and not EC.Server.off and EC.Server.ownFolder()
end

-- For a world Economy was never saved in: did files come over from the 42.22 tree, or are they
-- (`paths`) about to, that another world wrote? "fresh", "unknown" when the disk does not say, or nil.
-- What an owner prepares for a new world is no history.
local PREPARED = { ["catalog.json"] = true, ["whitelist.json"] = true, ["buyback-seed.txt"] = true, ["source-caps.json"] = true }
function F.foreign(paths, epochs)
    if not paths and not moved then return nil end          -- nothing of 42.22 here
    if history then return "fresh" end
    -- looked up by folder: an account folder can have a name no list knows
    local unsure
    for _, name in ipairs({ "/epochs.json", "/receipts", "/market", "/recovery", "/audit" }) do
        local there = at(OLD, NAME .. name)
        if there then return "fresh" end
        if there == nil then unsure = "unknown" end
    end
    for _, path in ipairs(paths or {}) do
        local name = string.sub(path, #NAME + 2)
        if not PREPARED[name] and not string.find(name, "^icons/") then return "fresh" end
    end
    -- settings came along for a world that has since been saved, and this is not that world
    for _, row in ipairs(epochs) do
        if (row.loadedSeq or 0) > 0 then return "fresh" end
    end
    return unsure
end

local function bytesOf(path)
    local input
    local ok, n = pcall(function() input = getFileInput(path); return input:available() end)
    if input then pcall(function() input:close() end) end
    if ok then return n end
end

-- Writes a file that is not in the new tree yet: the bytes of `source`, then those of `more` if given;
-- where rows follow, now or at the next append, each closed with a LF so that none runs into the next.
-- The inputs are opened first, while only the old file has this name. `size`: what `source` has to measure, if
-- known. Returns the bytes written, or nil, why, and whether the file was begun.
local function copy(path, source, more, size)
    if at(NEW, path) ~= false then return nil, "the new folder has this name already, or cannot tell" end
    local inputs, sizes, open, output, begun = {}, {}, {}, nil, false
    local ok, result = pcall(function()
        for i, from in ipairs({ source, more }) do
            inputs[i] = getFileInput(from)
            sizes[i] = inputs[i]:available()
            if size and i == 1 and sizes[1] ~= size then error("the old file is not the one the joining began with") end
            if (more or EC.StorageJoin.appended(string.sub(path, #NAME + 2))) and sizes[i] > 0 then
                local whole = F.terminatedSize(from)
                if whole == nil then error("its last byte cannot be read") end
                open[i] = not whole
            end
        end
        begun = true
        output = getFileOutput(path)
        local n = 0
        for i, input in ipairs(inputs) do
            if input:transferTo(output) ~= sizes[i] then error("short copy") end
            n = n + sizes[i]
            if open[i] then output:writeByte(10); n = n + 1 end
        end
        return n
    end)
    for _, input in ipairs(inputs) do pcall(function() input:close() end) end
    if output and not pcall(function() output:close() end) and ok then ok, result = false, "close failed" end
    if ok then
        local got = bytesOf(path)
        if got == result and at(NEW, path) == true then return result end
        result = "wrote " .. result .. " bytes, read back " .. tostring(got)
    end
    -- a stump would hide the old file
    if begun then pcall(function() getModStorage():delete(path) end) end
    return nil, result, begun
end

-- Will the storage open this name (ModStorage.validName)? It has none for "a..b.png" or "con.png".
local function nameable(path)
    if string.find(path, "..", 1, true) then return false end
    for part in string.gmatch(path, "[^/]+") do
        if string.find(EC.safeName(string.match(part, "^[^.]*")), "^acct%.") then return false end
    end
    return true
end

-- Every path once, or nil and why the tree cannot be carried over by name. list() names files only,
-- so account folders are looked up by every name the world and the identity journal still hold (or
-- `names`, collected by a caller that has read the journals itself; false: leave those folders out).
local function known(root, names)
    local all, own, accounts = {}, names == nil, names ~= false
    names = names or {}
    for _, dir in ipairs({ "", "/audit", "/identity", "/icons", "/recovery/ledger", "/recovery/parts" }) do
        filesIn(NAME .. dir, all)
    end
    for _, path in ipairs(FIXED) do if at(OLD, path) ~= false or at(NEW, path) ~= false then all[#all + 1] = path end end
    for _, key in ipairs({ "firstSeen", "wallets", "claims", "receipts", "frozen" }) do
        for name in pairs(type(root[key]) == "table" and root[key] or {}) do names[name] = true end
    end
    local merged = type(root.identity) == "table" and root.identity.merged
    for alias, rec in pairs(type(merged) == "table" and merged or {}) do
        names[alias] = true
        if type(rec) == "table" and rec.into then names[rec.into] = true end
    end
    local rows = own and F.read(NAME .. "/identity/bindings.json", MANY) or not own and {}
    if not rows then return nil, "identity/bindings.json is unreadable" end
    for _, line in ipairs(rows) do
        local row = EC.jsonDecode(line)
        if type(row) == "table" and type(row.name) == "string" then names[row.name] = true end
    end
    for name in pairs(accounts and names or {}) do
        local safe = EC.safeName(name)
        for _, dir in ipairs({ "/receipts/", "/market/", "/recovery/" }) do
            local was = string.match(safe, "^acct%.(.+)$")      -- 42.22 used the bare reserved name; 42.23 cannot open it
            if was and sure(OLD, NAME .. dir .. was) ~= false then return nil, NAME .. dir .. was .. " is a name this game version cannot open; see the README" end
            filesIn(NAME .. dir .. safe, all)
        end
    end
    local out, seen = {}, {}
    for _, path in ipairs(all) do
        -- Economy writes nothing else, and one name the storage refuses (.bat, .lnk) would stop the copy
        -- nor one it lists but will not open
        local ours = string.match(path, "%.json$") or string.match(path, "%.txt$") or string.match(path, "%.png$")
        if not ours or not nameable(path) then EC.log("migration leaves " .. path .. " in the old folder")
        elseif not seen[path] and path ~= DONE and path ~= PLAN and path ~= JOIN then seen[path] = true; out[#out + 1] = path end
    end
    return out
end

local function put(path, lines)
    local ok = pcall(function()
        local w = getFileWriter(path, true, false)
        for _, line in ipairs(lines) do w:writeln(line) end
        w:close()
    end)
    local rows = ok and F.read(path, #lines)
    if not rows or #rows ~= #lines then return false end
    for i, line in ipairs(lines) do if rows[i] ~= line then return false end end
    return true
end

-- Are these the rows a list of files to build was made for?
local function matches(rows, n, hash)
    return rows ~= nil and #rows == n and EC.StorageJoin.hash(rows) == hash
end

-- Does the file hold the rows of `a`, then those of `b`, and nothing else?
local function rowsAre(path, a, b)
    local got, n = F.read(path, MANY), #a
    if not got or #got ~= n + #b then return false end
    for i, line in ipairs(a) do if got[i] ~= line then return false end end
    for i, line in ipairs(b) do if got[n + i] ~= line then return false end end
    return true
end

-- What one more start of 42.22 would leave different in the old tree; nil: cannot be read.
local function trace()
    local days, epochs, beat = 0, older(EPOCHS), {}
    for _, path in ipairs(filesIn(NAME .. "/recovery/ledger", filesIn(NAME, {}))) do
        if (string.find(path, "/events%-%d+%.json$") or string.find(path, "/ledger/")) and at(OLD, path) ~= false then days = days + 1 end
    end
    if at(OLD, NAME .. "/heartbeat.json") ~= false then beat = older(NAME .. "/heartbeat.json") end
    return epochs and beat and days .. " " .. #epochs .. " " .. EC.StorageJoin.hash(epochs) .. " " .. table.concat(beat, " ")
end

-- Judges the two halves without a write, sets the new half of each file to join aside, then commits
-- the list of files to build. False leaves every file where it was; `stop` has said why.
local function split(root, current, fail)
    local function stop(text) clean(false); return fail(text) end
    if not clean(false) then return stop(HALVES .. " of an earlier start cannot be cleared") end
    local before = trace()
    local items, whole = EC.StorageJoin.plan(root, {
        older = older, read = function(path) return F.read(path, MANY) end,
        inOld = function(path) return sure(OLD, path) end, inNew = function(path) return sure(NEW, path) end,
        paths = function(names) return known(root, names) end,
    }, current)
    if not items then return whole and stop(whole) end
    local lines = { EC.jsonEncode({ v = 1, realm = root.meta.realmId, rows = whole, old = before }) }
    for i, item in ipairs(items) do
        if item.k then      -- stays as it is
        elseif item.n then
            if paused() then return false end
            local half = HALVES .. "/half-" .. i .. ".json"
            local rows = F.read(item.p, MANY)
            local size, err = copy(half, item.p, nil, nil)
            if not size or not matches(rows, item.n, item.g) or not rowsAre(half, rows, {}) then
                return stop(item.p .. " cannot be set aside: " .. tostring(err or "its rows do not read back"))
            end
            item.i, item.s = i, size
        elseif not item.w then
            -- about to be made from the old file alone
            if sure(NEW, item.p) ~= false then return stop(item.p .. " is in the new folder after all") end
            item.b = bytesOf(item.p)
            if not item.b then return stop(item.p .. " cannot be read") end
        end
        lines[i + 1] = EC.jsonEncode(item)
    end
    lines[#lines + 1] = "end"
    if not before or trace() ~= before then return stop("the old folder cannot be read whole, or something is changing it") end
    if paused() then return false end
    if not put(JOIN, lines) then return stop("the list cannot be written") end
    mark = "joining"
    return true
end

-- The files a committed list names, once this world and both halves are found to be the ones it was made for.
local function listed(root, current, stop)
    local rows, items = F.read(JOIN, MANY), {}
    local head = rows and rows[#rows] == "end" and EC.jsonDecode(rows[1])
    if type(head) ~= "table" or head.v ~= 1 or type(head.rows) ~= "table" then return stop(JOIN .. " is unreadable") end
    if type(root.meta) ~= "table" or root.meta.realmId ~= head.realm then return stop(JOIN .. " was made for another world") end
    if not current({}, head.rows) then return nil end
    local lost = EC.StorageJoin.forgotten(root, head.rows)
    if lost then return stop("this world's save remembers a start the joining did not know: " .. lost) end
    if trace() ~= head.old then return stop("the old folder is not as it was when the joining began, 42.22 may have run since; put that folder back as it was") end
    for i = 1, #rows - 2 do
        local item = EC.jsonDecode(rows[i + 1])
        if type(item) ~= "table" or type(item.p) ~= "string" then return stop(JOIN .. " row " .. (i + 1) .. " is damaged") end
        if item.k then
            -- an engine that does not find it in the new folder reads the 42.22 one
            if sure(NEW, item.p) ~= true or not matches(F.read(item.p, MANY), item.n, item.g) then return stop(item.p .. " of the new folder is not the file the joining began with") end
        else
            if at(OLD, item.p) ~= true then return stop(item.p .. " is gone from the old folder") end
            if item.i then
                item.half = HALVES .. "/half-" .. string.format("%.0f", item.i) .. ".json"
                if at(NEW, item.half) ~= true or bytesOf(item.half) ~= item.s or not matches(F.read(item.half, MANY), item.n, item.g) then
                    return stop(item.half .. " is not whole")
                end
            end
            if item.h and not matches(older(item.p), item.o, item.h) then
                return stop(item.p .. " of the old folder is not the file the joining began with; put that folder back as it was")
            end
            items[#items + 1] = item
        end
    end
    return items
end

-- Builds every file of `items` in the new tree, then says so in DONE.
local function carry(items, root, t0, resumed, stop)
    local count, bytes, joined, t1 = 0, 0, 0, EC.now()
    for _, item in ipairs(items) do
        if paused() then return false end
        -- Joining makes each file again from its two sources, whatever an earlier start left of it.
        if mark == "joining" and not drop(item.p) then return stop("cannot start over: " .. item.p) end
        -- where case is ignored two names can be one folder: copied already
        if mark == "joining" or at(NEW, item.p) ~= true then
            local size, err = copy(item.p, item.p, item.half, item.b)
            if not size then return stop(item.p .. ": " .. tostring(err)) end
            if item.h then
                local a, b = older(item.p), {}
                if item.half then b, joined = F.read(item.half, MANY), joined + 1 end
                if not matches(a, item.o, item.h) or item.half and not matches(b, item.n, item.g) or not rowsAre(item.p, a, b) then
                    return stop(item.p .. ": the joined file does not hold every row")
                end
            end
            count, bytes = count + 1, bytes + size
            if count % 500 == 0 then EC.log("migration " .. count .. "/" .. #items) end
        end
    end
    if paused() then return false end       -- the owner may be changing the old files: copy them again
    local saved = type(root.meta) == "table" and tonumber(root.meta.epoch) ~= nil
    if not put(DONE, { EC.jsonEncode({ v = 1, state = "done", at = EC.now(), files = count, bytes = bytes, history = saved }) }) then return stop("cannot write " .. DONE) end
    mark = nil          -- read back as the next start would
    local now = F.state()
    if now == "old" then return stop((mark == "joining" and JOIN .. " or " .. HALVES or PLAN) .. " cannot be deleted") end
    if now ~= "ready" then return false end
    EC.log("migration done files=" .. count .. " joined=" .. joined .. " bytes=" .. bytes .. " ms=" .. (EC.now() - t0) .. " copy=" .. (EC.now() - t1)
        .. " resumed=" .. tostring(resumed))
    return true
end

-- Runs before anything of Economy reads or writes; true once DONE stands. `current(paths, epochs)`: do
-- these files belong to this world? Asked before the first write.
function F.migrate(root, current)
    local state = F.state()
    if state ~= "old" and state ~= "both" then return false end
    local t0 = EC.now()
    local function stop(text) EC.log("migration stopped: " .. text); return false end
    if state == "both" and not split(root, current, stop) then return false end
    if mark == "joining" then
        local items = listed(root, current, stop)
        if not items then return false end
        -- a DONE that was cut short goes before the files it would vouch for
        if not drop(DONE) then return stop("cannot start over: " .. DONE) end
        return carry(items, root, t0, state == "old", stop)
    end
    -- What an interrupted start left behind goes first: a half name list would find too few files.
    -- DONE before all of it, or a second interruption would leave it standing beside half a copy.
    local before = {}
    if mark == "copying" then
        before = F.read(PLAN, 1000000)
        if not before then return stop(PLAN .. " is unreadable") end
        if not drop(DONE) then return stop("cannot start over: " .. DONE) end
    end
    if before[#before] == "end" then
        for i = 1, #before - 1 do
            if paused() then return false end
            if at(OLD, before[i]) ~= true or not drop(before[i]) then return stop("cannot start over: " .. before[i]) end
        end
    end
    local paths, why = known(root, nil)
    if not paths then return stop(tostring(why)) end
    for i = #paths, 1, -1 do
        -- a file the host prepares, maybe before the first start on 42.23: that one stays
        if paths[i] == CAPS and at(NEW, CAPS) == true then table.remove(paths, i) end
    end
    for _, path in ipairs(paths) do
        if at(NEW, path) ~= false then return stop(path .. " is already in the new folder; move the new folder to a backup first") end
    end
    if not current(paths) then return false end
    paths[#paths + 1] = "end"
    if not put(PLAN, paths) then return stop("the plan cannot be written") end
    paths[#paths] = nil
    local resumed, items = mark == "copying", {}
    mark = "copying"
    for i, path in ipairs(paths) do items[i] = { p = path } end
    return carry(items, root, t0, resumed, stop)
end

-- Before an append: a file no list knew brings its old rows over first, or they would be hidden.
-- LATE names it while the copy runs, so a start after a crash takes the stump back (undoLate).
-- false: append nothing yet. The caller keeps its rows and asks again.
function F.adopt(path)
    if not moved then return true end
    local now, last = EC.now(), lateFailed[path]
    if stuck or last and now >= last and now - last < 5000 then return false end
    local new = sure(NEW, path)
    if new ~= false then return new == true end
    local old = sure(OLD, path)
    if old ~= true then return old == false end
    local stop, why = paused()
    if stop and not (why == "switch" and EC.Server.ownFolder()) then return false end
    lateFailed[path] = now
    if not put(LATE, { path, "end" }) then EC.log("cannot write " .. LATE); return false end
    local size, err, begun = copy(path, path, nil, nil)
    EC.log("late copy of " .. path .. ": " .. tostring(size or err))
    -- A stump hides old rows, and a note left standing would take back rows appended since: stop
    -- here and leave both to the next start.
    if begun and size == nil and sure(NEW, path) ~= false or not drop(LATE) then stuck = true end
    if size == nil or stuck then return false end
    lateFailed[path] = nil
    return true
end

-- The 42.22 tree must never hand out work again: true only for a file of the new root.
function F.here(path) return at(NEW, path) == true end

-- Can a listing of this folder name files of the 42.22 tree?
function F.mixed(dir) return at(OLD, dir) ~= false end

-- A Java read failure returns no values even inside a successful pcall. EOF returns one nil.
function F.line(...)
    if select("#", ...) ~= 1 then error("incomplete file read") end
    return (...)
end

-- A file missing from the new root is missing, now that the 42.22 one is done with: the engine would answer with that.
local function gone(path) return (moved or alone) and sure(NEW, path) == false end

function F.exists(path)
    if gone(path) then return false end
    local ok, exists = pcall(cacheFileExists, path)
    if ok then return exists end
end

local function readOnce(path, limit)
    local ok, reader = pcall(getFileReader, path, false)
    if not ok then return nil end
    if not reader then
        if F.exists(path) == false then return {} end
        return nil
    end
    local lines, long = {}, false
    local complete = pcall(function()
        while true do
            local line = F.line(reader:readLine())
            if line == nil then return end
            if #lines >= limit then long = true; error("file too long") end
            lines[#lines + 1] = line
        end
    end)
    if not pcall(function() reader:close() end) or not complete then return nil, long and "long" or nil end
    return lines
end

-- nil means unknown, or "long": more than `limit` rows. Only a confirmed missing file counts as an empty history.
function F.read(path, limit)
    if gone(path) then return {} end
    local lines, why = readOnce(path, limit)
    -- Where the engine fails to look up the new file it opens the 42.22 one of that name instead, and does
    -- not say so. Rows count once two reads in a row give the same ones.
    if at(OLD, path) == false then return lines, why end
    for _ = 1, 2 do
        local again, whyAgain = readOnce(path, limit)
        if lines and again and EC.StorageJoin.same(lines, again) then return lines end
        if why and why == whyAgain then return nil, why end
        lines, why = again, whyAgain
    end
end

local PENDING = ".pending.json"

function F.clear(path)
    return F.read(path .. PENDING, 0) ~= nil
end

local function sizeOnce(path)
    local input, all
    local ok, bytes = pcall(function()
        input = getFileInput(path)
        -- (a call on nil is an engine error in the console, inside a pcall as well)
        if not input then return F.exists(path) == false and 0 or nil end
        local n = input:available()
        all = n
        if n == 0 then return 0 end
        if n >= 2147483647 or input:skipBytes(n - 1) ~= n - 1 then return nil end
        local last = input:read()
        if last == 10 then return n end
        if last >= 0 then return false end
    end)
    if input then pcall(function() input:close() end) end
    if ok then return bytes, all end
end

-- A text reader loses the final line terminator. Only append in place after seeing the LF.
-- The size, 0 where there is no row; false and the size: the last row has no LF; nil: cannot be told. As in
-- F.read, two looks have to agree where the 42.22 folder has this name too.
function F.terminatedSize(path)
    local bytes, all = sizeOnce(path)
    if at(OLD, path) == false then return bytes, all end
    local again, allAgain = sizeOnce(path)
    if again == bytes and allAgain == all then return bytes, all end
end

-- What writeln adds to a file: Kahlua counts UTF-16 units, the file holds UTF-8, and "?" for half a pair.
function F.rowBytes(text)
    local bytes = #text + #lineSeparator()
    if utf8 or not string.find(text, "[^%c -~]") then return bytes end      -- (the offline Lua runtime counts bytes)
    local high = false
    for i = 1, #text do
        local c = string.byte(text, i)
        local low = c >= 56320 and c < 57344
        bytes = bytes + (c < 128 and 0 or c < 2048 and 1 or low and (high and 2 or 0) or c >= 55296 and c < 56320 and 0 or 2)
        high = c >= 55296 and c < 56320
    end
    return bytes
end

-- PrintWriter does not report all failures. Check the entire result, not just its last line.
function F.write(path, lines, ...)
    local prefix, inPlace = ...
    if not F.writable() then return false end
    local ok, writer = pcall(getFileWriter, path, true, inPlace == true)
    if not ok or not writer then return false, "open" end
    local wrote = pcall(function()
        if prefix and not inPlace then for _, line in ipairs(prefix) do writer:writeln(line) end end
        for _, line in ipairs(lines) do writer:writeln(line) end
    end)
    if not pcall(function() writer:close() end) or not wrote then return false end
    local n = prefix and #prefix or 0
    local actual = F.read(path, n + #lines)
    if not actual or #actual ~= n + #lines or F.exists(path) ~= true then return false end
    for i = 1, n do if actual[i] ~= prefix[i] then return false end end
    for i, line in ipairs(lines) do if actual[n + i] ~= line then return false end end
    return true
end

-- Only bounded snapshots and infrequent private journals use this, never the event stream.
-- Even one extra row can destroy a valid last record if the old file lacked its final LF.
function F.commit(path, lines, limit, ...)
    local append, expected = ...
    if not F.writable() or not F.clear(path) then return false end
    local old = F.read(path, limit)
    if not old or #lines + (append and #old or 0) > limit then return false end
    if type(expected) == "table" then
        if #old ~= #expected then return false end
        for i, line in ipairs(expected) do if old[i] ~= line then return false end end
    elseif expected and #old ~= expected then return false end
    local pending = path .. PENDING
    local bytes = append and #lines == 1 and #old > 0 and F.terminatedSize(path)
    local inPlace = bytes and bytes > 0
    if inPlace then
        -- The verified prefix stays on disk. A partial tail can be isolated at this byte offset.
        if not F.write(pending, { "previous-bytes=" .. tostring(bytes), lines[1] }) then return false end
    else
        table.insert(old, 1, "previous-lines=" .. tostring(#old))
        if not F.write(pending, old) then return false end
        table.remove(old, 1)
    end
    local wrote, why = F.write(path, lines, append and old or nil, inPlace)
    if not wrote then
        -- Even an unsuccessful open can have truncated the destination.
        if why == "open" then
            local current = F.read(path, #old)
            if current and #current == #old then
                for i, line in ipairs(old) do if current[i] ~= line then return false end end
                if not F.write(pending, {}) then EC.log("could not clear " .. pending) end
                return false
            end
        end
        EC.log("file write unconfirmed; check " .. pending .. " before resuming")
        return false
    end
    if F.write(pending, {}) then return true end
    EC.log("could not clear " .. pending)
    return false, "kept"        -- the file does hold the rows
end

return F
