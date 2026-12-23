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
-- {v=1,realm=,rows=the whole epochs.json,old=trace()}, then rows of {p=path} (from the old folder) or
-- {p=path,i=half,s=its bytes,n=its rows,o=old rows,c=their characters}, then "end"
local JOIN = NAME .. "/migration-merge.json"
local HALVES = NAME .. "/merge"
local MANY = 1000000
local mark                              -- none / copying / joining / done / bad, read once per process
local moved = false                     -- it said "done" and nothing spoke against it
local history = false                   -- and that a world with Economy's records in its save took part
local unlisted = false                  -- JOIN was not there when it was looked for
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

-- A late copy that was cut short is taken back; its rows are still whole in the old tree.
local function undoLate()
    local there = at(NEW, LATE)
    if there ~= true then return there == false end
    local rows = F.read(LATE, 2)
    -- without its "end" the note itself was cut short, before the copy began
    if not rows or rows[2] == "end" and (at(OLD, rows[1]) ~= true or not drop(rows[1])) then return false end
    return drop(LATE)
end

local function filesIn(dir, out)
    local list = getModStorage():list(dir)
    for i = 0, list:size() - 1 do out[#out + 1] = dir .. "/" .. list:get(i) end
    return out
end

-- The list of halves, then the halves, once they are not needed (or were never complete). Anything else in
-- that folder is not ours. False while the list stands; halves without one are only in a new try's way.
local function clean(all)
    if not drop(JOIN) then return false end
    for _, path in ipairs(filesIn(HALVES, {})) do
        if string.find(path, "/%d+%.json$") and at(NEW, path) ~= false and not drop(path) then return not all end
    end
    pcall(function() getModStorage():delete(HALVES) end)        -- the empty folder is in nobody's way
    return true
end

local function marker()
    if at(NEW, DONE) == true then
        local rows = F.read(DONE, 1)
        local row = rows and rows[1] and EC.jsonDecode(rows[1])
        -- The plan must go before Economy runs: beside a lost DONE it would have the copy made again.
        if type(row) == "table" and row.v == 1 and row.state == "done" and drop(PLAN) and undoLate() and clean(false) then
            history = row.history == true
            return "done"
        end
    end
    local plan, done = at(NEW, PLAN), at(NEW, DONE)
    if plan == true then return "copying" end   -- Economy never ran here, whatever DONE looks like
    local join = at(NEW, JOIN)
    unlisted = join == false
    if join ~= false then
        local rows = join and F.read(JOIN, MANY)
        if not rows then return "bad" end
        if rows[#rows] == "end" then return "joining" end       -- else it was cut short: as if never written
    end
    return plan == false and done == false and "none" or "bad"
end

-- An old companion keeps writing orders to the 42.22 tree and never reads the new one.
local function companion(root)
    for _, trace in ipairs({ "/durable.json", "/identity/whitelist.json", "/companion-state" }) do
        if at(root, NAME .. trace) ~= false then return true end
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
        if at(OLD, NAME .. name) ~= false then return false end
    end
    for _, path in ipairs(filesIn(NAME, {})) do if at(OLD, path) ~= false then return false end end
    return true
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
    if old == nil then return "unknown" end
    if moved then
        local there = at(NEW, DONE)
        if there == false then EC.log("migration.json is gone from the new folder") end
        return there and "ready" or there == nil and "unknown" or "files"
    end
    if alone and at(OLD, EPOCHS) == false and at(OLD, NAME .. "/durable.json") == false then return "ready" end
    mark = mark or marker()
    if mark == "bad" then
        EC.log("migration.json is damaged or cannot be cleaned up after")
        return "files"
    end
    -- An unfinished copy is only ever finished from its source.
    if old == false and (mark == "copying" or mark == "joining") then return "unfinished" end
    if old == true and companion(OLD) then return "companion" end
    if mark == "done" then moved = true; return "ready" end
    if old == false then return "ready" end
    local both = mark == "none" and at(NEW, EPOCHS) ~= false
    if both and hollow() then alone = true; return "ready" end
    -- Joining begins by clearing what is left of an earlier try; a list that only looks gone must not go with it.
    for _, path in ipairs(both and unlisted and filesIn(NAME, {}) or {}) do
        if path == JOIN and at(NEW, JOIN) ~= false then mark = nil; return "unknown" end
    end
    if companion(NEW) then return "companion" end
    return both and "both" or "old"
end

function F.ready()
    return F.state() == "ready"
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

-- Writes a file that is not in the new tree yet: the bytes of `source`, then those of `more` if given;
-- where rows follow, now or at the next append, each closed with a LF so that none runs into the next.
-- The inputs are opened first, while only the old file has this name.
local function copy(path, source, more)
    if at(NEW, path) ~= false then return nil, "the new folder has this name already, or cannot tell" end
    local inputs, sizes, open, output, check = {}, {}, {}, nil, nil
    local ok, size = pcall(function()
        for i, from in ipairs({ source, more }) do
            inputs[i] = getFileInput(from)
            sizes[i] = inputs[i]:available()
            open[i] = (more or EC.StorageJoin.appended(string.sub(path, #NAME + 2))) and sizes[i] > 0 and not F.terminatedSize(from)
        end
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
    if output and not pcall(function() output:close() end) and ok then ok, size = false, "close failed" end
    if ok then
        local read, got = pcall(function() check = getFileInput(path); return check:available() end)
        if check then pcall(function() check:close() end) end
        if read and got == size and at(NEW, path) == true then return size end
        size = "wrote " .. size .. " bytes, read back " .. tostring(got)
    end
    pcall(function() getModStorage():delete(path) end)     -- a stump would hide the old file
    return nil, size
end

-- Will the storage take this name? It has none for "a..b.png" or "con.png".
local function nameable(path)
    local ok, list = pcall(function() return getModStorage():list(path) end)
    return ok and list ~= nil
end

-- Every path once, or nil and why the tree cannot be carried over by name. list() names files only,
-- so account folders are looked up by every name the world and the identity journal still hold (or
-- `names`, collected by a caller that has read the journals itself).
local function known(root, names)
    local all, own = {}, names == nil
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
    for name in pairs(names) do
        local safe = EC.safeName(name)
        for _, dir in ipairs({ "/receipts/", "/market/", "/recovery/" }) do
            local was = string.match(safe, "^acct%.(.+)$")      -- 42.22 used the bare reserved name; 42.23 cannot open it
            if was and at(OLD, NAME .. dir .. was) ~= false then return nil, NAME .. dir .. was .. " is a name this game version cannot open; see the README" end
            filesIn(NAME .. dir .. safe, all)
        end
    end
    local out, seen = {}, {}
    for _, path in ipairs(all) do
        -- Economy writes nothing else, and one name the storage refuses (.bat, .lnk) would stop the copy
        local ours = string.match(path, "%.json$") or string.match(path, "%.txt$") or string.match(path, "%.png$")
        -- nor one it lists but will not open; the names of account folders were looked at above
        ours = ours and (string.find(path, "/.*/.*/") or nameable(path))
        if not ours then EC.log("migration leaves " .. path .. " in the old folder")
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
    return epochs and beat and days .. " " .. #epochs .. " " .. EC.StorageJoin.chars(epochs) .. " " .. table.concat(beat, " ")
end

-- Judges the two halves without a write, sets the new half of each file to join aside, then commits
-- the list of files to build. False leaves every file where it was; `stop` has said why.
local function split(root, current, fail)
    local function stop(text) clean(false); return fail(text) end
    if not clean(true) then return stop(HALVES .. " of an earlier start cannot be cleared") end
    local before = trace()
    local items, whole = EC.StorageJoin.plan(root, {
        older = older, read = function(path) return F.read(path, MANY) end,
        inOld = function(path) return sure(OLD, path) end, inNew = function(path) return sure(NEW, path) end,
        paths = function(names) return known(root, names) end,
    }, current)
    if not items then return whole and stop(whole) end
    local lines = { EC.jsonEncode({ v = 1, realm = root.meta.realmId, rows = whole, old = before }) }
    for i, item in ipairs(items) do
        if item.n then
            if paused() then return false end
            local half = HALVES .. "/" .. i .. ".json"
            local rows = F.read(item.p, MANY)
            local size, err = copy(half, item.p, nil)
            if not size or not rows or #rows ~= item.n or not rowsAre(half, rows, {}) then
                return stop(item.p .. " cannot be set aside: " .. tostring(err or "its rows do not read back"))
            end
            item.i, item.s = i, size
        elseif not item.w and at(NEW, item.p) ~= false then
            -- about to be made from the old file alone
            return stop(item.p .. " is in the new folder after all")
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
    if trace() ~= head.old then return stop("the old folder is not as it was when the joining began, 42.22 may have run since; put that folder back as it was") end
    for i = 1, #rows - 2 do
        local item = EC.jsonDecode(rows[i + 1])
        if type(item) ~= "table" or type(item.p) ~= "string" then return stop(JOIN .. " row " .. (i + 1) .. " is damaged") end
        if at(OLD, item.p) ~= true then return stop(item.p .. " is gone from the old folder") end
        if item.i then
            item.half = HALVES .. "/" .. string.format("%.0f", item.i) .. ".json"
            local half, size = F.read(item.half, MANY), nil
            pcall(function() local input = getFileInput(item.half); size = input:available(); input:close() end)
            if at(NEW, item.half) ~= true or not half or #half ~= item.n or size ~= item.s then return stop(item.half .. " is not whole") end
            local rest = older(item.p)
            if not rest or #rest ~= item.o or EC.StorageJoin.chars(rest) ~= item.c then
                return stop(item.p .. " of the old folder is not the file the joining began with; put that folder back as it was")
            end
        end
        items[i] = item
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
            local size, err = copy(item.p, item.p, item.half)
            if not size then return stop(item.p .. ": " .. tostring(err)) end
            if item.half then
                local a, b = older(item.p), F.read(item.half, MANY)
                if not a or not b or #a ~= item.o or #b ~= item.n or not rowsAre(item.p, a, b) then return stop(item.p .. ": the joined file does not hold every row") end
                joined = joined + 1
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
    local new = at(NEW, path)
    if new ~= false then return new == true end
    local old = at(OLD, path)
    if old ~= true then return old == false end
    if paused() then return false end
    lateFailed[path] = now
    if not put(LATE, { path, "end" }) then EC.log("cannot write " .. LATE); return false end
    local size, err = copy(path, path, nil)
    EC.log("late copy of " .. path .. ": " .. tostring(size or err))
    -- A stump hides old rows, and a note left standing would take back rows appended since: stop
    -- here and leave both to the next start.
    if size == nil and at(NEW, path) ~= false or not drop(LATE) then stuck = true end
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

-- After the move a file missing from the new root is missing: the engine would answer with the 42.22 one.
local function gone(path) return moved and at(NEW, path) == false end

function F.exists(path)
    if gone(path) then return false end
    local ok, exists = pcall(cacheFileExists, path)
    if ok then return exists end
end

-- nil means unknown; only a confirmed missing file counts as an empty history.
function F.read(path, limit)
    if gone(path) then return {} end
    local ok, reader = pcall(getFileReader, path, false)
    if not ok then return nil end
    if not reader then
        if F.exists(path) == false then return {} end
        return nil
    end
    local lines = {}
    local complete = pcall(function()
        while true do
            local line = F.line(reader:readLine())
            if line == nil then return end
            if #lines >= limit then error("file too long") end
            lines[#lines + 1] = line
        end
    end)
    if not pcall(function() reader:close() end) or not complete then return nil end
    return lines
end

local PENDING = ".pending.json"

function F.clear(path)
    return F.read(path .. PENDING, 0) ~= nil
end

-- A text reader loses the final line terminator. Only append in place after seeing the LF.
function F.terminatedSize(path)
    local input
    local ok, bytes = pcall(function()
        input = getFileInput(path)
        local n = input:available()
        if n > 0 and n < 2147483647 and input:skipBytes(n - 1) == n - 1 and input:read() == 10 then return n end
    end)
    if input then pcall(function() input:close() end) end
    if ok then return bytes end
end

-- PrintWriter does not report all failures. Check the entire result, not just its last line.
function F.write(path, lines, ...)
    local prefix, inPlace = ...
    if not F.ready() then return false end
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
    if not F.ready() or not F.clear(path) then return false end
    local old = F.read(path, limit)
    if not old or #lines + (append and #old or 0) > limit then return false end
    if type(expected) == "table" then
        if #old ~= #expected then return false end
        for i, line in ipairs(expected) do if old[i] ~= line then return false end end
    elseif expected and #old ~= expected then return false end
    local pending = path .. PENDING
    local bytes = append and #lines == 1 and #old > 0 and F.terminatedSize(path)
    if bytes then
        -- The verified prefix stays on disk. A partial tail can be isolated at this byte offset.
        if not F.write(pending, { "previous-bytes=" .. tostring(bytes), lines[1] }) then return false end
    else
        table.insert(old, 1, "previous-lines=" .. tostring(#old))
        if not F.write(pending, old) then return false end
        table.remove(old, 1)
    end
    local wrote, why = F.write(path, lines, append and old or nil, bytes ~= nil and bytes ~= false)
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
    return false
end

return F
