-- The first start on 42.23: two physical trees under the engine's own rules (a read falls back to the
-- 42.22 tree, a write goes to the new one, list() names the files of both and no folder).
-- Run by scripts/smoke_harness.lua, before test_storage.lua.
local H = ...
local check, files, storageFile = H.check, H.files, H.media .. "/server/MinidoracatEconomy/ECStorage.lua"
local EC = MinidoracatEconomy
local S, X = EC.Server, EC.Export
local base = getMyDocumentFolder()
local OLDP, NEWP = base .. "/Lua/", base .. "/mod_storage/minidoracateconomyfor42/"
local R = "MinidoracatEconomy/"
local old, broken, deny, switched = {}, nil, {}, false
local g = {}
local REPLACED = { "fileExists", "getFileReader", "getFileInput", "cacheFileExists", "listFilesInZomboidLuaDirectory",
    "getModStorage", "getFileOutput", "require" }
for _, name in ipairs(REPLACED) do g[name] = _G[name] end
local function has(tree, p)
    if tree[p] then return true end
    for k in pairs(tree) do if string.sub(k, 1, #p + 1) == p .. "/" then return true end end
    return false
end
function fileExists(p)
    if p == base .. "/MinidoracatEconomy.switch" then return switched end
    if string.sub(p, 1, #OLDP) == OLDP then return has(old, string.sub(p, #OLDP + 1)) end
    if string.sub(p, 1, #NEWP) == NEWP then return has(files, string.sub(p, #NEWP + 1)) end
    return false
end
g.there = fileExists
function cacheFileExists(p) return files[p] ~= nil or old[p] ~= nil end
local function size(f) local n = 0; for _, l in ipairs(f.lines) do n = n + #l + 1 end; return n end
function getFileReader(p, create)
    if deny[p] then error("I/O") end
    if files[p] or not old[p] then return g.getFileReader(p, create) end
    local i = 0
    return { readLine = function() i = i + 1; return old[p].lines[i] end, close = function() end }
end
function getFileInput(p)
    local f = files[p] or old[p]
    if not f then return nil end
    return { available = function() return size(f) end, close = function() end, skipBytes = function(_, n) return n end, read = function() return 10 end,
        transferTo = function(_, o)
            if broken == p then o.f.lines[1] = f.lines[1]; error("disk full") end
            for _, l in ipairs(f.lines) do o.f.lines[#o.f.lines + 1] = l end
            return size(f)
        end }
end
function getFileOutput(p) files[p] = { lines = {}, opens = 0 }; return { f = files[p], close = function() end } end
local function names(dir)
    local seen, out = {}, {}
    for _, t in ipairs({ files, old }) do for k in pairs(t) do
        local rest = string.sub(k, 1, #dir + 1) == dir .. "/" and string.sub(k, #dir + 2)
        if rest and not string.find(rest, "/", 1, true) and not seen[rest] then seen[rest] = true; out[#out + 1] = rest end
    end end
    table.sort(out)
    return { size = function() return #out end, get = function(_, i) return out[i + 1] end }
end
listFilesInZomboidLuaDirectory = names
function getModStorage()
    return { list = function(_, d) return names(d) end, delete = function(_, p) local was = files[p] ~= nil; files[p] = nil; return was end }
end
function require(name)          -- the UI framework's reader answers with the 42.22 file
    if name ~= "MinidoracatUI/IniFiles" then return g.require(name) end
    return { MISSING = {}, read = function(p) return old[p] and { (table.unpack or unpack)(old[p].lines) } end }
end
local said = {}
local log = EC.log
EC.log = function(t) said[#said + 1] = t; log(t) end
local function heard(pattern) for _, t in ipairs(said) do if string.find(t, pattern) then return true end end return false end
local root = ModData.getOrCreate(EC.MODDATA_KEY)
-- One server start: the module is loaded again, then the world comes up.
local function boot()
    said = {}
    assert(loadfile(storageFile))()
    S.AUTHORITY = true
    return S.initModData()
end
local function wipe(t) for k in pairs(t) do t[k] = nil end end
local function f(...) return { lines = { ... }, opens = 0 } end
local function row(e, n) return '{"epoch":"' .. e .. '","loadedSeq":1,"n":' .. n .. '}' end
local function world(epoch, ...)
    for k in pairs(root) do root[k] = nil end
    if epoch then root.meta = { epoch = epoch, seq = 7, schemaVersion = 1 } end
    root.wallets, root.firstSeen = {}, {}
    for _, n in ipairs({ ... }) do root.firstSeen[n] = 1 end
end
local function tree(...)
    wipe(files); wipe(old); wipe(deny); broken = nil
    old[S.EPOCHS_FILE] = f(row("1000", 1), row("2000", 2))
    old[R .. "events-20261101.json"] = f("a", "b")
    old[R .. "receipts/bob/202611.json"] = f("r1", "r2")
    old[R .. "backup.bat"] = f("x")
    for _, p in ipairs({ ... }) do old[R .. p] = f("o1", "o2") end
end
local MARK = R .. "migration.json"

tree("recovery/ledger/2000.json", "recovery/parts/2000.json", "market/Carl/202611.json", "receipts/ghost/202611.json"); world("2000", "bob", "ledger", "Carl")
check(boot() and #files[S.EPOCHS_FILE].lines == 3 and #old[S.EPOCHS_FILE].lines == 2 and files[R .. "receipts/bob/202611.json"].lines[2] == "r2"
    and files[R .. "market/Carl/202611.json"] and files[R .. "recovery/ledger/2000.json"] and files[R .. "recovery/parts/2000.json"]
    and string.find(files[MARK].lines[1], '"done"', 1, true)
    and not files[R .. "backup.bat"], "M: everything by name is carried over once, an account called ledger does not stop it, .bat stays")
local n = #files[S.EPOCHS_FILE].lines
root.meta = { epoch = EC.jsonDecode(files[S.EPOCHS_FILE].lines[n]).epoch, seq = 9, schemaVersion = 1 }
check(boot() and #files[S.EPOCHS_FILE].lines == n + 1 and not heard("migration done"), "M: the next start does not copy again")
check(not files[R .. "receipts/ghost/202611.json"], "M: a name nobody knew is not claimed")
local w = X.enqueue(R .. "receipts/ghost/202611.json", "new"); X.flushPath(R .. "receipts/ghost/202611.json")
check(#files[R .. "receipts/ghost/202611.json"].lines == 3 and files[R .. "receipts/ghost/202611.json"].lines[1] == "o1",
    "M: its first append brings the old rows over first")
old[R .. "inbox/dep-1.json"] = f("{}")
check(EC.Storage.state() == "ready" and not EC.Storage.here(R .. "inbox/dep-1.json"), "M: an order that comes back in the old tree is not one of ours")
check(not boot() and S.off == "companion", "M: and the next start says why it stays off")
old[R .. "inbox/dep-1.json"] = nil
check(boot() and EC.Storage.state() == "ready", "M: once it is gone Economy starts again")
files[MARK] = nil
check(EC.Storage.state() == "files" and heard("migration.json is gone"), "M: a marker that vanishes while running stops Economy")
check(not boot() and S.off == "both", "M: two trees without a marker stay apart")

for _, keepOld in ipairs({ true, false }) do
    tree(); world("2000", "bob"); boot()
    root.meta = { epoch = "3000", seq = 9, schemaVersion = 1 }      -- the world was saved after the move
    wipe(files)
    if not keepOld then wipe(old) end
    check(not boot() and S.off == "files" and not files[S.EPOCHS_FILE],
        "M: a lost new root never starts an empty or stale history, old tree " .. (keepOld and "kept" or "gone"))
end
tree(); world("3000", "bob"); wipe(old); files[S.EPOCHS_FILE] = f('{"epoch":"3000","loadedSeq":0}')
check(boot() and #files[S.EPOCHS_FILE].lines == 2, "M: an owner with no backup names the world's last start by hand and goes on")
tree(); world("2000", "bob"); files[R .. "migration-plan.json"] = f(S.EPOCHS_FILE, "end"); files[S.EPOCHS_FILE] = f(row("1000", 1)); wipe(old)
check(not boot() and S.off == "unfinished" and #files[S.EPOCHS_FILE].lines == 1, "M: a half copy without its source stays off")
tree(); files[R .. "migration-plan.json"] = f(S.EPOCHS_FILE, "end"); files[S.EPOCHS_FILE] = f(row("1000", 1)); world("2000", "bob")
check(boot() and #files[S.EPOCHS_FILE].lines == 3 and heard("resumed=true"), "M: a half copy is made again from the source")
tree("receipts/con/202611.json"); world("2000", "con")
check(not boot() and S.off == "migration" and not files[MARK] and heard("receipts/con is a name"), "M: a reserved account name stops before the first write")
tree("identity/bindings.json"); world("2000", "bob"); deny[R .. "identity/bindings.json"] = true
check(not boot() and S.off == "migration" and not files[MARK] and heard("unreadable"), "M: an unreadable name list is not an empty one")
tree(); world("2000", "bob"); broken = R .. "receipts/bob/202611.json"
check(not boot() and S.off == "migration" and not files[broken] and heard("disk full"), "M: a failed copy leaves no stump")
broken = nil
check(boot() and #files[R .. "receipts/bob/202611.json"].lines == 2, "M: and the next start finishes")
do      -- what a player's file still owes while its old rows cannot be brought over
    local late = R .. "receipts/late/202611.json"
    tree("receipts/late/202611.json"); world("2000", "bob"); boot(); broken = late
    X.enqueue(late, "new"); X.flushPath(late)
    check(not files[late] and select(2, X.fenceStatus(X.readFence({ late }))) == "read_failed",
        "M: a failed late copy hides nothing, and a statement read meanwhile is refused, not left waiting")
    broken = nil; H.setNow(H.now() + 5000); X.flush()
    check(files[late] and table.concat(files[late].lines, ",") == "o1,o2,new" and X.fenceStatus(X.readFence({ late })) == true,
        "M: the row that was waiting is written once the disk is back")
    local other = R .. "receipts/other/202611.json"
    tree("receipts/late/202611.json", "receipts/other/202611.json"); world("2000", "bob"); boot(); broken = late
    X.enqueue(late, "new"); X.enqueue(other, "new"); X.flush()
    check(not files[late] and files[other] and table.concat(files[other].lines, ",") == "o1,o2,new",
        "M: a late file that keeps failing does not hold up the next one")
    broken = nil
end
do      -- the pause marker appears between two files of one flush, for a single look
    local one, two, three = R .. "receipts/one/202611.json", R .. "receipts/two/202611.json", R .. "receipts/three/202611.json"
    local writer, there = getFileWriter, fileExists
    tree(); world("2000", "bob"); boot(); X.flush(); H.setOnline({})
    getFileWriter = function(p, c, a) local w = writer(p, c, a); if p == one then switched = true end; return w end
    fileExists = function(p) local now = there(p); if p == base .. "/MinidoracatEconomy.switch" then switched = false end return now end
    X.enqueue(one, "1"); X.enqueue(two, "2"); X.enqueue(three, "3"); X.flush()
    getFileWriter, fileExists = writer, there
    check(files[one] and files[two] and files[three] and not S.off, "M: a flush under way when the pause marker goes up is finished")
    tree(); world("2000", "bob"); boot(); X.flush()
    getFileWriter = function(p, c, a) local w = writer(p, c, a); if p == one then switched = nil end; return w end
    fileExists = function(p) if switched == nil and p == base .. "/MinidoracatEconomy.switch" then error("the disk does not answer") end return there(p) end
    X.enqueue(one, "1"); X.enqueue(two, "2"); X.enqueue(three, "3"); X.flush()
    getFileWriter, fileExists, switched = writer, there, false
    local stopped = files[one] and not files[two] and not files[three]
    X.flush()
    check(stopped and files[two] and files[two].lines[1] == "2" and files[three], "M: a flush that can no longer tell where it writes keeps the rows it had not written")
end
do      -- off for the pause marker with a row still waiting for a file no list knew
    local ghost = R .. "receipts/ghost/202611.json"
    tree(); old[ghost] = f("o1", "o2"); world("2000", "bob"); boot(); H.setOnline({}); X.flush()
    assert(not files[ghost])
    X.enqueue(ghost, "new"); switched = true; H.fire("OnTickEvenPaused"); switched = false
    check(S.off == "switch" and files[ghost] and table.concat(files[ghost].lines, ",") == "o1,o2,new" and not files[late],
        "M: what is written once the pause marker is up brings the old rows of its file over first as well")
end
tree("catalog.json"); world(nil)
check(not boot() and S.off == "fresh" and next(files) == nil, "M: a new world never takes over another world's history, and nothing is copied")
old[S.EPOCHS_FILE] = nil; old[R .. "receipts/bob/202611.json"] = nil
check(not boot() and S.off == "fresh" and next(files) == nil, "M: events alone are a history too")
wipe(old); old[R .. "catalog.json"] = f("{}"); old[R .. "icons/cat.png"] = f("png"); old[R .. "source-caps.json"] = f('{"dailyMintCap":{}}')
check(boot() and files[R .. "catalog.json"] and files[R .. "icons/cat.png"] and files[R .. "source-caps.json"] and #files[S.EPOCHS_FILE].lines == 1,
    "M: settings prepared by hand, with no history, do come along to a new world")
world(nil)
check(boot() and #files[S.EPOCHS_FILE].lines == 2, "M: nor is that world stopped when its first run ended before a save")
wipe(files); wipe(old); old[R .. "receipts/ghost/202611.json"] = f("o1"); world(nil)
check(not boot() and S.off == "fresh" and next(files) == nil, "M: an account file no list names is another world's history as well")
for _, keepOld in ipairs({ true, false }) do
    tree(); world("2000", "bob"); boot(); world(nil)
    if not keepOld then wipe(old) end
    local rows = #files[S.EPOCHS_FILE].lines
    check(not boot() and S.off == "fresh" and #files[S.EPOCHS_FILE].lines == rows,
        "M: nor does a new world take over a history that was already carried over, old tree " .. (keepOld and "kept" or "gone"))
end
-- a world that ran once and was saved: its only line says 0, and the power went before this start wrote its own
tree(); old[S.EPOCHS_FILE] = f('{"epoch":"2000","loadedSeq":0,"n":1}'); world("2000", "bob"); boot()
files[S.EPOCHS_FILE] = f(old[S.EPOCHS_FILE].lines[1]); wipe(old); world(nil)
check(not boot() and S.off == "fresh" and #files[S.EPOCHS_FILE].lines == 1, "M: nor one whose epochs.json does not show it was ever saved")
tree(); world("2000", "bob"); files[R .. "catalog.json"] = f("{}")
check(not boot() and S.off == "migration" and not files[MARK] and #files[R .. "catalog.json"].lines == 1 and heard("already in the new folder"),
    "M: a file already in the new folder is neither overwritten nor passed over")
tree(); world("5000", "bob"); check(not boot() and S.off == "files" and not files[MARK], "M: files of an earlier copy of this world are refused before the first write")
-- A trimmed epochs.json has forgotten its first starts: only a line that names this world vouches for it.
for _, case in ipairs({ { nil, false }, { "realm-9", false }, { "realm-1", true } }) do
    local mine = case[1] and ',"realm":"' .. case[1] .. '"' or ""
    tree(); old[S.EPOCHS_FILE] = f('{"epoch":"5000","loadedSeq":1,"n":31' .. mine .. "}"); world("2000", "bob"); root.meta.realmId = "realm-1"
    local up = boot()
    check((up ~= nil) == case[2] and (up or S.off == "files" and not files[MARK]),
        "M: a world older than a trimmed epochs.json, whose lines name " .. tostring(case[1]) .. (case[2] and ", goes on" or ", stays off"))
end
do
    local rows = files[S.EPOCHS_FILE].lines
    check(EC.jsonDecode(rows[#rows]).realm == "realm-1", "M: a start writes down whose it is")
end
-- the plan of an interrupted copy
local PLAN, delete = R .. "migration-plan.json", getModStorage
tree(); world("2000", "bob"); files[PLAN] = f(S.EPOCHS_FILE, "end"); files[S.EPOCHS_FILE] = f(row("1000", 1)); deny[PLAN] = true
check(not boot() and S.off == "migration" and heard("plan.json is unreadable") and #files[S.EPOCHS_FILE].lines == 1, "M: a plan that cannot be read stops the copy, and says which file")
tree(); world("2000", "bob")
getModStorage = function() local s = delete(); local del = s.delete; s.delete = function(self, p) return p ~= PLAN and del(self, p) end; return s end
check(not boot() and S.off == "migration" and files[MARK] and heard("plan.json cannot be deleted") and not heard("migration done"), "M: a finished copy whose plan cannot be cleared does not start")
broken = R .. "receipts/bob/202611.json"
local again = boot()
getModStorage, broken = delete, nil
check(not again and not files[MARK] and boot() and #files[R .. "receipts/bob/202611.json"].lines == 2,
    "M: when that copy is made again and cut short, the old marker does not pass for it")
do
    local there = fileExists
    tree(); world("2000", "bob")
    getModStorage = function() local s = delete(); s.delete = function() return false end; return s end
    fileExists = function(p) if p ~= NEWP .. PLAN or not files[MARK] then return there(p) end end
    local up = boot()
    getModStorage, fileExists = delete, there
    check(not up and S.off == "unknown" and not heard("migration done"), "M: a copy whose end cannot be confirmed is not announced as done")
end
-- one look at the disk that fails between the check and the copy
do
    local path, looks, there = NEWP .. R .. "receipts/bob/202611.json", 0, fileExists
    tree(); world("2000", "bob")
    fileExists = function(p) if p == path then looks = looks + 1; if looks == 2 then error("I/O") end end return there(p) end
    local up = boot()
    fileExists = there
    check(up and files[R .. "receipts/bob/202611.json"], "M: a file that could not be looked at is not taken for copied")
    local input = getFileInput
    tree(); world("2000", "bob")
    getFileInput = function(p) local i = input(p); if files[p] then i.available = function() return 1 end end return i end
    up = boot()
    getFileInput = input
    check(not up and S.off == "migration" and not files[MARK] and heard("read back 1") and not files[S.EPOCHS_FILE], "M: a copy that reads back short is removed and named")
end
do
    local output, there = getFileOutput, fileExists
    tree(); world("2000", "bob")
    getFileOutput = function(p) local o = output(p); o.close = function() error("disk full") end; return o end
    local up = boot()
    getFileOutput = output
    check(not up and S.off == "migration" and not files[MARK] and heard("close failed"), "M: a copy that cannot be closed is named as that")
    -- Java's own failure reaches Lua as no value at all, not as an error
    for _, silent in ipairs({ false, true }) do
        tree(); world("2000", "bob")
        fileExists = function(p) if p ~= base .. "/MinidoracatEconomy.switch" then return there(p) end if not silent then error("I/O") end end
        up = boot()
        fileExists = there
        check(not up and S.off == "unknown" and next(files) == nil, "M: a disk that cannot be asked for the pause marker is not reported as paused")
    end
    wipe(files); wipe(old); old[R .. "catalog.json"] = f("{}"); world(nil)
    fileExists = function(p) if p ~= OLDP .. R .. "receipts" then return there(p) end end
    up = boot()
    fileExists = there
    check(not up and S.off == "unknown" and next(files) == nil, "M: nor is one that cannot be asked for old records taken for another world's")
end
-- the pause marker appears while files are being copied: at the first of them, and at the last
do
    local output, total = getFileOutput, 0
    tree(); world("2000", "bob")
    getFileOutput = function(p) total = total + 1; return output(p) end
    assert(boot())
    for _, nth in ipairs({ 1, total }) do
        local n = 0
        tree(); world("2000", "bob")
        getFileOutput = function(p) n = n + 1; if n == nth then switched = true end return output(p) end
        local up = boot()
        getFileOutput = output
        check(not up and S.off == "switch" and files[PLAN] and not files[MARK], "M: a pause marker set at file " .. nth .. " stops the copy, and is the reason given")
        switched = false
        check(boot() and not files[PLAN] and heard("resumed=true"), "M: and the copy is made again once it is gone")
    end
    getFileOutput = output
end
-- the power goes at every single change of the disk; each time the next start ends in the same tree
local function snap(t) local o = {}; for k, v in pairs(t) do o[k] = { lines = {}, opens = 0 }; for i, l in ipairs(v.lines) do o[k].lines[i] = l end end return o end
local function text(t) local o = {}; for k, v in pairs(t) do if k ~= MARK then o[#o + 1] = k .. "=" .. table.concat(v.lines, ",") end end table.sort(o); return table.concat(o, ";") end
local function fresh()
    tree("identity/bindings.json", "receipts/only/202611.json", "recovery/ledger/2000.json"); world("2000", "bob")
    old[R .. "identity/bindings.json"] = f('{"k":"bind","name":"first"}', '{"k":"bind","name":"only"}')       -- a name only the last row knows
end
local shots, taking, writer, output, storage = {}, true, getFileWriter, getFileOutput, getModStorage
local function shot() if taking then shots[#shots + 1] = snap(files) end end
fresh(); local whole = snap(old)
local appends = 0
getFileWriter = function(p, c, a)
    if a or string.find(p, "pending", 1, true) then taking = false end      -- Economy itself writes now: the copy is over
    local w = writer(p, c, a); shot()
    local put = w.writeln
    w.writeln = function(self, l) put(self, l); shot() end
    return w
end
getFileOutput = function(p)
    local o = output(p); shot()
    local lines = o.f.lines
    return { f = { lines = setmetatable({}, { __newindex = function(_, i, l) lines[i] = l; shot() end, __len = function() return #lines end }) }, close = o.close }
end
getModStorage = function() local s = storage(); local del = s.delete; s.delete = function(self, p) local r = del(self, p); shot(); return r end; return s end
local fine = boot() and text(files)
getFileWriter, getFileOutput, getModStorage = writer, output, storage
local bad = 0
for i, disk in ipairs(shots) do
    fresh(); for k, v in pairs(disk) do files[k] = v end
    local up = boot()
    -- epochs.json gets one more row at every start; the time in it is the only difference
    local now = snap(files); now[S.EPOCHS_FILE].lines[3] = nil
    local want = snap(whole); want[R .. "backup.bat"] = nil
    for k in pairs(now) do if not want[k] and k ~= MARK and k ~= S.EPOCHS_FILE .. ".pending.json" then want[k] = f("unexpected") end end
    now[S.EPOCHS_FILE .. ".pending.json"], want[S.EPOCHS_FILE .. ".pending.json"] = nil, nil
    if not up or text(now) ~= text(want) then bad = bad + 1; io.write("crash point ", i, " ", tostring(S.off), " ", table.concat(said, " | "), "\n") end
end
io.write("  crash points tried: ", #shots, "\n")
check(fine and #shots > 20 and bad == 0, "M: a power cut at any change of the disk ends in the same tree at the next start")
-- another mod registers before the world is up
tree("catalog.json"); world("2000", "bob")
check(boot() and files[R .. "catalog.json"], "M: the catalogue came along")
files[R .. "catalog.json"] = nil
check(EC.Storage.exists(R .. "catalog.json") == false and #EC.Storage.read(R .. "catalog.json", 9) == 0,
    "M: a catalogue the owner deletes after the move does not come back from the old folder")
old[R .. "whitelist.json"] = f("{}")
check(EC.Shop.load() and EC.Codec.load() and #files[R .. "catalog.json"].lines > 0 and #files[R .. "whitelist.json"].lines > 0,
    "M: and the shop and the whitelist start over from their defaults")
tree(); world("2000", "bob"); broken = R .. "receipts/bob/202611.json"; boot(); broken, S.off = nil, nil     -- the world is not up
root.config = { sources = {} }        -- ECIntegration still holds the table of the start before; a real process has none yet
local handle, whyNot = EC.v1.registerSource({ modId = "EarlyMod", displayName = { EN = "e" }, currencies = { "survivor" }, reasonCodes = { "e" } })
check(S.modData() == nil and handle ~= nil and S.AUTHORITY, "M: a mod that registers early does not switch Economy off")

-- The power goes at every change of the disk while one late file is brought over: the start after it
-- ends with every old row once and then the new one.
local LATE, NOTE = R .. "receipts/late/202611.json", R .. "migration-late.json"
local function late()
    tree("receipts/late/202611.json"); world("2000", "bob")
    old[LATE] = f("o1", "o2", "o3")
    assert(boot())
    root.meta = { epoch = root.meta.epoch, seq = 9, schemaVersion = 1 }
end
local function rows() return files[LATE] and table.concat(files[LATE].lines, ",") end
late(); shots, taking = {}, true
getFileWriter = function(p, c, a)
    local w = writer(p, c, a); shot()
    local put = w.writeln
    w.writeln = function(self, l) put(self, l); shot() end
    return w
end
getFileOutput = function(p)
    local o = output(p); shot()
    local lines = o.f.lines
    return { f = { lines = setmetatable({}, { __newindex = function(_, i, l) lines[i] = l; shot() end, __len = function() return #lines end }) }, close = o.close }
end
getModStorage = function() local s = storage(); local del = s.delete; s.delete = function(self, p) local r = del(self, p); shot(); return r end; return s end
local adopted = EC.Storage.adopt(LATE) and rows() == "o1,o2,o3" and not files[NOTE]
getFileWriter, getFileOutput, getModStorage = writer, output, storage
bad = 0
for _, disk in ipairs(shots) do
    late(); wipe(files); for k, v in pairs(disk) do files[k] = v end
    files[S.EPOCHS_FILE] = f(row("1000", 1), row(root.meta.epoch, 2))
    local up = boot()
    X.enqueue(LATE, "new"); X.flushPath(LATE)
    if not up or rows() ~= "o1,o2,o3,new" or files[NOTE] then bad = bad + 1 end
end
check(adopted and #shots >= 7 and bad == 0, "M: a power cut while a late file is brought over loses and repeats no row")
for _, refuse in ipairs({ function() return false end, function() error("I/O") end }) do
late()
getModStorage = function() local s = storage(); s.delete = refuse; return s end
X.enqueue(LATE, "new"); X.flushPath(LATE)
local kept = not S.nextWork() and S.off == "unknown" and rows() == "o1,o2,o3"
getModStorage = storage
check(kept and boot() and not files[NOTE] and not files[LATE] and EC.Storage.adopt(LATE) and rows() == "o1,o2,o3",
    "M: a late copy whose note cannot be cleared stops Economy before anything is appended; the next start makes it again")
end
do      -- list() names the files of both trees: one left in the old inbox is no order, and keeps no outcome alive
    local INBOX = R .. "inbox/"
    tree(); world("2000", "bob"); assert(boot())
    old[INBOX .. "dep-1.json"], old[INBOX .. "dep-2.json"] = f("{}"), f("{}")
    local own = { exchange = { tombstones = { ["dep-1"] = { status = "deposited" }, ["dep-3"] = { status = "deposited" } }, count = 2 } }
    files[INBOX .. "dep-3.json"] = f("{}")
    local emit = S.Config.emitExchangeConfig
    S.Config.emitExchangeConfig = function() end
    S.Exchange.init(own); said = {}; S.Exchange.poll()
    S.Config.emitExchangeConfig = emit
    check(own.exchange.tombstones["dep-1"] == nil and own.exchange.tombstones["dep-3"] and own.exchange.count == 1 and not heard("dep%-"),
        "M: an order file left in the old tree is neither read nor taken for one that is still there")
    -- the retired service drops one in while the folder is being listed
    wipe(old)
    local list, process, asked = listFilesInZomboidLuaDirectory, S.Exchange.process, 0
    listFilesInZomboidLuaDirectory = function(dir) old[INBOX .. "dep-4.json"] = f("{}"); return list(dir) end
    S.Exchange.process = function(_, orderId) if orderId == "dep-4" then asked = asked + 1 end end
    S.Exchange.poll()
    fileExists = function(p) if p ~= OLDP .. R .. "inbox" then return g.there(p) end return false end       -- and is seen only after that
    S.Exchange.poll()
    listFilesInZomboidLuaDirectory, S.Exchange.process, fileExists = list, process, g.there
    check(asked == 0, "M: nor is one that shows up in the middle of a look at the inbox")
end

-- ===== while Economy is off =====
local ann, ben = H.fakePlayer("ann"), H.fakePlayer("ben")
ann.getOnlineID, ben.getOnlineID = function() return 1 end, function() return 2 end
local function told(player)
    local n, reason = 0, nil
    for _, c in ipairs(H.sent()) do
        if c.player ~= player or c.command ~= "identity.unverified" then return -1 end
        n, reason = n + 1, c.args.off
    end
    return n, reason
end
local function ask(command, who) H.fire("OnClientCommand", EC.COMMAND_MODULE, command, who, {}) end
tree(); world("5000", "bob"); boot(); H.clearSent()
ask("hello", ann); ask("shop.list", ann)
local n1, why1 = told(ann)
H.setNow(H.now() + 2000); ask("wallet.state", ann)
check(n1 == 1 and why1 == "files" and told(ann) == 2, "OFF: any request hears why Economy is off, at most every two seconds")
tree(); world("2000", "bob"); assert(boot()); H.clearSent(); H.setOnline({ ben })
switched = true
check(not S.nextWork() and S.off == "switch" and told(ben) == 1 and select(2, told(ben)) == "switch",
    "OFF: a pause marker in a running server is told to everyone online at once")
switched = false; H.setOnline({}); H.clearSent(); H.setNow(H.now() + 2000)
ask("hello", ann)
check(not S.storageActive() and select(2, told(ann)) == "switch", "OFF: it stays off until the restart, and says so")
H.setNow(H.now() + 2000); H.clearSent()
check(S.initModData() == nil and S.off == "switch", "OFF: a stop from before the world is up keeps its reason when the world comes up")
ask("hello", ann)
check(told(ann) == 1, "OFF: and the player still hears it")
-- the pages and the player need a reason for each of them
local OFF = "IGUI_MinidoracatEconomy_Off"
local text = H.dict("EN")
local all = text[OFF] ~= nil
for _, reason in ipairs({ "switch", "both", "companion", "fresh", "files", "unfinished", "migration", "unknown" }) do
    all = all and text[OFF .. "_" .. reason] ~= nil
end
check(all, "OFF: every reason the server can send has its own text")
do      -- off before the world is up: nothing of Economy loads, and the player still hears why
    local server, events, listeners = EC.Server, Events, {}
    Events = setmetatable({}, { __index = function(_, name) return { Add = function(fn) listeners[#listeners + 1] = { name, fn } end } end })
    EC.Server, switched = nil, true
    local early = assert(loadfile(H.media .. "/server/MinidoracatEconomy/ECServer.lua"))()
    EC.Server, Events, switched = server, events, false
    H.clearSent()
    local only = #listeners == 2 and listeners[1][1] == "OnTickEvenPaused" and listeners[2][1] == "OnClientCommand"
    if only then listeners[1][2](); listeners[2][2]("SomeOtherMod", "hello", ann, {}); listeners[2][2](EC.COMMAND_MODULE, "hello", ann, {}) end
    check(not early.AUTHORITY and early.dispatch == nil and only and told(ann) == 1 and select(2, told(ann)) == "switch",
        "OFF: a server that starts with the pause marker loads nothing but the answer and the look at claim marks")
end
do      -- the registry is part of the world, so a registered vanilla console stays protected
    tree(); world("5000", "bob"); boot()
    root.terminals = { t = { x = 7, y = 8, z = 0, kind = "atm" } }
    local name
    for sprite in pairs(EC.TERMINAL_SPRITES) do if not EC.isOwnTerminalSprite(sprite) then name = sprite end end
    local function object(x)
        return { getSprite = function() return { getName = function() return name end } end,
            getSquare = function() return { getX = function() return x end, getY = function() return 8 end, getZ = function() return 0 end } end }
    end
    check(S.off and EC.AtmProtection.blocked(ann, object(7)) and not EC.AtmProtection.blocked(ann, object(9)),
        "OFF: a registered console cannot be taken down, any other one can")
end

for _, name in ipairs(REPLACED) do _G[name] = g[name] end
EC.log = log
world("2"); wipe(files); H.clearSent(); S.off = nil; S.AUTHORITY = true
assert(loadfile(storageFile))()
